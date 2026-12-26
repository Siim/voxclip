import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// Which version a look shows (scene plan, package 2, review cause 2): read_frames with a proposal accepts only a handle this
/// run was given by propose_timeline or a revision, one for each change it returned, and checks it against the live state
/// before anything is drawn. Kept or waiting is fine; undone, replaced or changed since is refused with the reason.
@Suite(.offlineFixtures) @MainActor struct AgentChatLookHandleTests {
    static let clip = "clip-2f1c"

    /// What the host was given to draw.
    final class Drawn: Sendable {
        let projects = Mutex<[Project]>([])
        let clips = Mutex<[String]>([])
        var draw: HarnessFinishedDraw {
            { [self] project, clip, times in
                projects.withLock { $0.append(project) }
                clips.withLock { $0.append(clip) }
                return times.map { .init(renderedSeconds: $0.seconds, jpeg: "AA==") }
            }
        }
    }

    static func project() throws -> Project {
        try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
    }

    static func title(_ text: String, _ start: Int, _ end: Int) -> JSONValue {
        .object(["kind": .string("motionTitle"), "startWord": .number(Double(start)), "endWord": .number(Double(end)),
                 "text": .string(text), "reason": .string("Name it.")])
    }

    static func timeline(_ effects: [JSONValue], clip: String = clip, edits: [JSONValue] = []) -> JSONValue {
        var fields: [String: JSONValue] = ["clipId": .string(clip), "reason": .string("On screen.")]
        if !effects.isEmpty { fields["effects"] = .array(effects) }
        if !edits.isEmpty { fields["edits"] = .array(edits) }
        return .object(fields)
    }

    static func look(_ proposal: String, clip: String? = nil) -> AgentChatReply.Call {
        var args: [String: JSONValue] = ["times": .array([.number(6.5)]), "picture": .string("finished"), "proposal": .string(proposal)]
        if let clip { args["clipId"] = .string(clip) }
        return .init(tool: "read_frames", args: .object(args))
    }

    /// A tool result's refusal text, or nil when it answered.
    static func refusal(_ result: JSONValue?) -> String? {
        guard result?[ai: "ok"].aiBool == false else { return nil }
        let output = result?[ai: "result"]
        return output?[ai: "refusal"].aiString ?? output?.aiString
    }

    /// The refusal a throwing call gave, or nil when it answered.
    static func reason(_ body: () throws -> Any) -> String? {
        do { _ = try body(); return nil } catch { return (error as? LocalizedError)?.errorDescription ?? "\(error)" }
    }

    static func session(_ project: Project, _ drawn: Drawn) throws -> (AgentChatSession, AgentChatSession.Run) {
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: []), model: "fixture", finishedFrames: drawn.draw)
        let run = AgentChatSession.Run(turn: AgentTurn(id: "t1", createdAt: Date(), request: .init(text: "Name the point"),
                                                       connector: "fixture", model: "fixture"))
        return (session, run)
    }

    /// Proposes `args` and gives back the ids of the changes the result returned.
    static func propose(_ args: JSONValue, _ session: AgentChatSession, _ run: inout AgentChatSession.Run) async throws -> [String] {
        _ = try await session.perform(.init(tool: "propose_timeline", args: args), run: &run, expectedProposalInputs: session.project)
        let result = try #require(run.results.last)
        try #require(result[ai: "ok"].aiBool == true, "\(result)")
        return result[ai: "result"][ai: "changes"].aiArray.compactMap { $0[ai: "id"].aiString }
    }

    static func lookResult(_ id: String, clip: String? = nil, _ session: AgentChatSession, _ run: inout AgentChatSession.Run) async throws -> JSONValue {
        _ = try await session.perform(look(id, clip: clip), run: &run, expectedProposalInputs: session.project)
        return try #require(run.results.last)
    }

    /// A later change to an item the first one added replaces it, even when its path only goes deeper into that item: the
    /// look at the first is refused and names the later one, which can be looked at.
    @Test func aTrimOfATitleReplacesTheChangeThatAddedIt() async throws {
        let drawn = Drawn()
        var (session, run) = try Self.session(try Self.project(), drawn)
        let added = try await Self.propose(Self.timeline([Self.title("The main point", 9, 12)]), session, &run)
        let first = try #require(added.first)
        let effect = try #require(session.project.clipEffects.first { $0.text == "The main point" })
        let trimmed = try await Self.propose(Self.timeline([], edits: [.object([
            "op": .string("trim"), "item": .string("effect:\(effect.id)"), "edge": .string("end"), "toWord": .number(10)])]), session, &run)
        let second = try #require(trimmed.first)
        try #require(run.turn.changes.last?.patch.allSatisfy { $0.path.hasPrefix("/clipEffects[id=\(effect.id)]/") } == true,
                     "\(run.turn.changes.last?.patch.map(\.path) ?? [])")
        let looked = try await Self.lookResult(first, session, &run)
        #expect(Self.refusal(looked) == "Change \(first) was replaced by \(second) in this turn. Look at \(second) instead.")
        #expect(drawn.projects.withLock { $0.isEmpty })
        let latest = try await Self.lookResult(second, session, &run)
        #expect(latest[ai: "ok"].aiBool == true, "\(latest)")
    }

    /// Two cuts of different words write the same path but never the same words: neither replaces the other. A later
    /// change of the same words does.
    @Test func cutsOfDifferentWordsDontReplaceEachOther() throws {
        func cut(_ before: [String], _ after: [String]) -> AgentPatch {
            .init(path: "/edits/cutWordIds", before: .array(before.map(JSONValue.string)), after: .array(after.map(JSONValue.string)))
        }
        var turn = AgentTurn(id: "t1", createdAt: Date(), request: .init(text: "Cut"), connector: "fixture", model: "fixture")
        turn.changes = [
            AgentChange(id: "t1-c1", label: "Cut one", undoName: "Agent edit", patch: [cut([], ["w1"])]),
            AgentChange(id: "t1-c2", label: "Cut two", undoName: "Agent edit", patch: [cut(["w1"], ["w1", "w5"])]),
        ]
        turn.changes[0].clipId = Self.clip
        turn.changes[1].clipId = Self.clip
        var looks: [String: AgentChatSession.LookHandle] = [:]
        for change in turn.changes {
            looks[change.id] = .init(id: change.id, clipID: Self.clip, turnID: turn.id, patch: change.patch, version: change.version)
        }
        // The project holds what the changes wrote: the fixture's own cut of w9 and the turn's cuts.
        var project = try Self.project()
        project.edits.cutWordIds = ["w9", "w1", "w5"]
        project.agentThread = AgentThread(id: "agent-\(project.id)", turns: [turn])
        #expect(try AgentChatSession.lookable("t1-c1", clipID: nil, looks: looks, turn: turn, project: project).id == "t1-c1")
        turn.changes.append(AgentChange(id: "t1-c3", label: "Keep one", undoName: "Agent edit", patch: [cut(["w1", "w5"], ["w5"])]))
        project.edits.cutWordIds = ["w9", "w5"]
        project.agentThread?.turns = [turn]
        looks["t1-c3"] = .init(id: "t1-c3", clipID: Self.clip, turnID: turn.id, patch: turn.changes[2].patch, version: nil)
        #expect(Self.reason { try AgentChatSession.lookable("t1-c1", clipID: nil, looks: looks, turn: turn, project: project) }
                == "Change t1-c1 was replaced by t1-c3 in this turn. Look at t1-c3 instead.")
        #expect(try AgentChatSession.lookable("t1-c2", clipID: nil, looks: looks, turn: turn, project: project).id == "t1-c2")
    }

    /// A clip id that comes along must be the clip the change is on; another clip is never drawn under its id.
    @Test func aChangeLookedAtOnAnotherClipIsRefused() async throws {
        let drawn = Drawn()
        var (session, run) = try Self.session(try Self.project(), drawn)
        let id = try #require(try await Self.propose(Self.timeline([Self.title("The main point", 9, 12)]), session, &run).first)
        let looked = try await Self.lookResult(id, clip: "clip-9a0b", session, &run)
        #expect(Self.refusal(looked) == "Change \(id) is on clip \(Self.clip), not clip-9a0b. Leave clipId out to look at its clip.")
        #expect(drawn.projects.withLock { $0.isEmpty })
        let named = try await Self.lookResult(id, clip: Self.clip, session, &run)
        #expect(named[ai: "ok"].aiBool == true, "\(named)")
        #expect(drawn.clips.withLock { $0 } == [Self.clip])
    }

    /// The editor's Undo (⌘Z) of the proposal while the run goes on brings back the project without the change: the look is
    /// refused, never drawn as if the change were there.
    @Test func aChangeTheEditorUndidIsRefused() async throws {
        let drawn = Drawn()
        var (session, run) = try Self.session(try Self.project(), drawn)
        _ = try await session.perform(.init(tool: "read_clips", args: .object([:])), run: &run, expectedProposalInputs: session.project)
        let before = session.project
        try #require(before.agentThread?.turns.contains { $0.id == run.turn.id } == true)
        let id = try #require(try await Self.propose(Self.timeline([Self.title("The main point", 9, 12)]), session, &run).first)
        session.updateProject(before)
        let looked = try await Self.lookResult(id, session, &run)
        #expect(Self.refusal(looked) == "Change \(id) was undone, so the picture can't show it.")
        #expect(drawn.projects.withLock { $0.isEmpty })
    }

    /// However often the look at an undone change is asked for, it is refused (review 2 of the finished picture, finding
    /// F): the state comes from the saved row and the project, and a refused look writes nothing into the row.
    @Test func aChangeTheEditorUndidIsRefusedEveryTime() async throws {
        let drawn = Drawn()
        var (session, run) = try Self.session(try Self.project(), drawn)
        _ = try await session.perform(.init(tool: "read_clips", args: .object([:])), run: &run, expectedProposalInputs: session.project)
        let before = session.project
        let id = try #require(try await Self.propose(Self.timeline([Self.title("The main point", 9, 12)]), session, &run).first)
        session.updateProject(before)
        for _ in 0..<3 {
            let looked = try await Self.lookResult(id, session, &run)
            #expect(Self.refusal(looked) == "Change \(id) was undone, so the picture can't show it.")
            #expect(session.project.agentThread?.turns.first { $0.id == run.turn.id }?.changes == [])
            #expect(session.project.clipEffects == before.clipEffects)
        }
        #expect(drawn.projects.withLock { $0.isEmpty })
    }

    /// A hand edit of a field the change wrote, a trim or a deletion of its title, counts as changed: the look is refused.
    @Test(arguments: ["trim", "delete"]) func aTitleChangedByHandIsRefused(_ edit: String) async throws {
        let drawn = Drawn()
        var (session, run) = try Self.session(try Self.project(), drawn)
        let id = try #require(try await Self.propose(Self.timeline([Self.title("The main point", 9, 12)]), session, &run).first)
        var edited = session.project
        let index = try #require(edited.clipEffects.firstIndex { $0.text == "The main point" })
        if edit == "trim" {
            edited.clipEffects[index].end -= (edited.clipEffects[index].end - edited.clipEffects[index].start) / 2
        } else {
            edited.clipEffects.remove(at: index)
        }
        session.updateProject(edited)
        let looked = try await Self.lookResult(id, session, &run)
        #expect(Self.refusal(looked) == "Change \(id) changed after propose_timeline returned it. Look without proposal at the clip as it is now.")
        #expect(drawn.projects.withLock { $0.isEmpty })
    }

    /// A revision of a whole turn across two clips is one row without a clip (review 2 of the finished picture, finding
    /// G): it hands out one handle per clip it touched, each bound to its clip, so a third clip that covers the same time
    /// is never drawn under its id.
    @Test func aRevisionOnTwoClipsHandsOutAHandlePerClip() async throws {
        func step(_ say: String, _ calls: [JSONValue], done: Bool = false) -> JSONValue {
            .object(["say": .string(say), "calls": .array(calls), "done": .bool(done)])
        }
        let other = "clip-9a0b", third = "clip-2f1c-again"
        var project = try Self.project()
        var copy = try #require(project.edits.clips.first { $0.id == Self.clip })
        copy.id = third
        copy.selected = false
        project.edits.clips.append(copy)
        let twoClips: (String, String) -> JSONValue = { first, second in
            .object(["timelines": .array([Self.timeline([Self.title(first, 9, 11)]), Self.timeline([Self.title(second, 18, 20)], clip: other)])])
        }
        let drawn = Drawn()
        let connector = ScriptedConnector(replies: [
            step("Working on it.", [.object(["tool": .string("propose_timeline"), "args": twoClips("The main point", "What comes next")])]),
            step("Done.", [], done: true),
        ])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector,
                                           model: "fixture", finishedFrames: drawn.draw)
        await session.send(.init(text: "Name both clips."))
        let original = try #require(session.project.agentThread?.turns.last)
        try #require(original.isPending && original.changes.count == 2, "\(original.state) \(original.changes.map(\.id))")
        var run = AgentChatSession.Run(turn: AgentTurn(id: "t9", createdAt: Date(), request: .init(text: "Shorter words."),
                                                       connector: "fixture", model: "fixture"))
        guard case .object(var args) = twoClips("The point", "Next") else { return }
        args["revises"] = .string(original.id)
        _ = try await session.perform(.init(tool: "propose_timeline", args: .object(args)), run: &run, expectedProposalInputs: session.project)
        let result = try #require(run.results.last)
        try #require(result[ai: "ok"].aiBool == true, "\(result)")
        let rows = try #require(session.project.agentThread?.turns.first { $0.id == original.id }?.changes)
        try #require(rows.count == 1 && rows[0].clipId == nil, "\(rows.map { ($0.id, $0.clipId) })")
        let handles = result[ai: "result"][ai: "changes"].aiArray.compactMap { $0[ai: "id"].aiString }
        #expect(handles == ["\(rows[0].id)@\(Self.clip)", "\(rows[0].id)@\(other)"])
        for (handle, clip) in zip(handles, [Self.clip, other]) {
            // A moment half a second into the clip, on the project clock.
            let time = try RenderCallerInputs.timeline(project: session.project, clipID: clip).sourceTime(0.5)
            _ = try await session.perform(.init(tool: "read_frames", args: .object([
                "times": .array([.number(time)]), "picture": .string("finished"), "proposal": .string(handle)])),
                run: &run, expectedProposalInputs: session.project)
            let looked = try #require(run.results.last)
            #expect(looked[ai: "ok"].aiBool == true, "\(looked)")
            #expect(looked[ai: "result"][ai: "clipId"] == .string(clip))
            let elsewhere = try await Self.lookResult(handle, clip: third, session, &run)
            #expect(Self.refusal(elsewhere) == "Change \(handle) is on clip \(clip), not \(third). Leave clipId out to look at its clip.")
        }
        let bare = try await Self.lookResult(rows[0].id, clip: third, session, &run)
        #expect(Self.refusal(bare) != nil)
        #expect(drawn.clips.withLock { $0 } == [Self.clip, other])
    }

    /// Two timelines for one clip are two changes: each is its own handle, both on that clip.
    @Test func twoTimelinesForOneClipAreTwoHandles() async throws {
        let drawn = Drawn()
        var (session, run) = try Self.session(try Self.project(), drawn)
        let ids = try await Self.propose(.object(["timelines": .array([
            Self.timeline([Self.title("The main point", 9, 11)]), Self.timeline([Self.title("What comes next", 13, 16)])])]), session, &run)
        try #require(ids.count == 2, "\(ids)")
        for id in ids {
            let looked = try await Self.lookResult(id, session, &run)
            #expect(looked[ai: "ok"].aiBool == true, "\(looked)")
            #expect(looked[ai: "result"][ai: "clipId"] == .string(Self.clip))
        }
        #expect(drawn.clips.withLock { $0 } == [Self.clip, Self.clip])
    }

    /// A change handed out before a later step changed it (another version chosen, revised) is refused as changed. The
    /// saved row is the one that counts, never the run's own copy.
    @Test func aChangeThatChangedSinceItWasHandedOutIsRefused() async throws {
        let drawn = Drawn()
        var (session, run) = try Self.session(try Self.project(), drawn)
        let id = try #require(try await Self.propose(Self.timeline([Self.title("The main point", 9, 12)]), session, &run).first)
        var changed = session.project
        let turn = try #require(changed.agentThread?.turns.firstIndex { $0.id == run.turn.id })
        changed.agentThread?.turns[turn].changes[0].version = 2
        session.updateProject(changed)
        let looked = try await Self.lookResult(id, session, &run)
        #expect(Self.refusal(looked) == "Change \(id) changed after propose_timeline returned it. Look without proposal at the clip as it is now.")
        #expect(drawn.projects.withLock { $0.isEmpty })
    }

    /// A Revise of an earlier turn's title hands out that row: the run that revised it may look at it, and the picture holds
    /// the revised title.
    @Test func aRevisedTitleFromAnEarlierTurnCanBeLookedAt() async throws {
        func step(_ say: String, _ calls: [JSONValue], done: Bool = false) -> JSONValue {
            .object(["say": .string(say), "calls": .array(calls), "done": .bool(done)])
        }
        func call(_ tool: String, _ args: JSONValue) -> JSONValue { .object(["tool": .string(tool), "args": args]) }
        let drawn = Drawn()
        let connector = ScriptedConnector(replies: [
            step("Working on it.", [call("propose_timeline", Self.timeline([Self.title("The main point", 9, 12)]))]),
            step("Done.", [], done: true),
        ])
        await connector.setImageSupport(true)
        let session = try AgentChatSession(project: try Self.project(), shared: SharedResources.locate(), connector: connector,
                                           model: "fixture", finishedFrames: drawn.draw)
        session.context = .init(clipID: Self.clip)
        await session.send(.init(text: "Name the point."))
        let original = try #require(session.project.agentThread?.turns.last)
        let row = try #require(original.changes.first)
        for reply in [
            step("Revising.", [call("propose_timeline", Self.timeline([Self.title("The point", 9, 12)]))]),
            step("Looking.", [call("read_frames", .object([
                "times": .array([.number(6.5)]), "picture": .string("finished"), "proposal": .string(row.id)]))]),
            step("Done.", [], done: true),
        ] { await connector.append(reply) }
        await session.send(.init(text: "Shorter words.", aim: .change(original.id, change: row.id)))
        let steps = session.project.agentThread?.turns.last?.steps ?? []
        let look = try #require(steps.last { $0.tool == "read_frames" }, "\(steps.map { "\($0.tool) \($0.ok) \($0.digest)" })")
        #expect(look.ok, "\(look.digest)")
        let picture = try #require(drawn.projects.withLock { $0.last })
        #expect(picture.clipEffects.contains { $0.clipId == Self.clip && $0.text == "The point" })
        #expect(!picture.clipEffects.contains { $0.text == "The main point" })
    }
}
