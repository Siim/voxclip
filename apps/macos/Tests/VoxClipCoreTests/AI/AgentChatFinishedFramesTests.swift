import Foundation
import Synchronization
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// The chat looks at the finished picture (scene plan, package 2): the frames go to the next request as labelled images,
/// and looking writes nothing, adds no change or undo step and buys nothing.
@Suite(.offlineFixtures) struct AgentChatFinishedFramesTests {
    private func reply(_ say: String, done: Bool = true, calls: [JSONValue] = []) -> JSONValue {
        .object(["say": .string(say), "calls": .array(calls), "done": .bool(done)])
    }

    @Test @MainActor func theChatSeesLabelledFinishedFramesAndLookingChangesNothing() async throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/five-questions.voxclip"))
        let look: JSONValue = .object(["tool": .string("read_frames"), "args": .object([
            "times": .array([.number(8), .number(9)]), "picture": .string("finished"), "clipId": .string("fq-clip-1")])])
        let connector = ScriptedConnector(replies: [reply("Looking at the clip.", done: false, calls: [look]), reply("It looks right.")])
        await connector.setImageSupport(true)
        let drawn = Mutex<[[Double]]>([])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture",
            finishedFrames: { _, _, times in
                drawn.withLock { $0.append(times.map(\.seconds)) }
                return times.map { .init(renderedSeconds: $0.seconds, jpeg: Data([255, 216, 255, 217]).base64EncodedString()) }
            })
        var saved = 0
        session.saveProposal = { _ in saved += 1; return nil }
        await session.send(.init(text: "Does the clip look right?"))
        let requests = await connector.requests
        try #require(requests.count == 2, "Chat stopped at \(session.status)")
        #expect(drawn.withLock { $0.count } == 1)
        let labels = requests[1].images.map(\.label)
        let times = try #require(drawn.withLock { $0.first })
        #expect(labels == times.map { "Finished frame of the clip at \(HarnessFinishedPicture.seconds($0)) seconds" })
        #expect(requests[1].images.allSatisfy { $0.data == Data([255, 216, 255, 217]) })
        let turn = try #require(session.project.agentThread?.turns.last)
        #expect(turn.changes.isEmpty)
        #expect(turn.offers.isEmpty)
        #expect(saved == 0)
        #expect(session.project.edits == project.edits)
        #expect(session.project.clipEffects == project.clipEffects)
        #expect(session.project.clipControls == project.clipControls)
        #expect(session.project.music == project.music)
    }

    // MARK: A proposal before anyone keeps it

    /// What the host was given to draw.
    private final class Drawn: Sendable {
        let projects = Mutex<[Project]>([])
        var draw: HarnessFinishedDraw {
            { [self] project, _, times in
                projects.withLock { $0.append(project) }
                return times.map { .init(renderedSeconds: $0.seconds, jpeg: "AA==") }
            }
        }
    }

    private static let title: JSONValue = .object([
        "clipId": .string("clip-2f1c"), "reason": .string("Name the point."),
        "effects": .array([.object(["kind": .string("motionTitle"), "startWord": .number(9), "endWord": .number(12),
                                    "text": .string("The main point"), "reason": .string("Name the point.")])])
    ])

    private static func look(_ proposal: String?, clip: String? = nil) -> AgentChatReply.Call {
        var args: [String: JSONValue] = ["times": .array([.number(6.5)]), "picture": .string("finished")]
        if let proposal { args["proposal"] = .string(proposal) }
        if let clip { args["clipId"] = .string(clip) }
        return .init(tool: "read_frames", args: .object(args))
    }

    /// A tool result's refusal text, or nil when it answered.
    private static func refusal(_ result: JSONValue?) -> String? {
        guard result?[ai: "ok"].aiBool == false else { return nil }
        let output = result?[ai: "result"]
        return output?[ai: "refusal"].aiString ?? output?.aiString
    }

    @Test @MainActor func aProposalThisTurnStagedIsDrawnBeforeAnyoneKeepsItAndUnboughtThingsAreSaid() async throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let drawn = Drawn()
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: []), model: "fixture", finishedFrames: drawn.draw)
        var run = AgentChatSession.Run(turn: AgentTurn(id: "t1", createdAt: Date(), request: .init(text: "Name the point"),
                                                       connector: "fixture", model: "fixture"))
        guard case .object(var withMusic) = Self.title else { return }
        withMusic["generateMusic"] = .string("A restrained piano bed")
        _ = try await session.perform(.init(tool: "propose_timeline", args: .object(withMusic)), run: &run, expectedProposalInputs: session.project)
        let proposed = try #require(run.results.last)
        try #require(proposed[ai: "ok"].aiBool == true, "\(proposed)")
        let changeID = try #require(proposed[ai: "result"][ai: "changes"].aiArray.first?[ai: "id"].aiString)
        let kept = session.project
        _ = try await session.perform(Self.look(changeID), run: &run, expectedProposalInputs: session.project)
        let looked = try #require(run.results.last)
        #expect(looked[ai: "ok"].aiBool == true, "\(looked)")
        // Drawn with the proposed title, on the clip the change names; nothing saved, no new change or offer.
        let drawnProject = try #require(drawn.projects.withLock { $0.last })
        #expect(drawnProject.clipEffects.contains { $0.clipId == "clip-2f1c" && $0.text == "The main point" })
        #expect(looked[ai: "result"][ai: "clipId"] == .string("clip-2f1c"))
        #expect(looked[ai: "result"][ai: "proposal"] == .string(changeID))
        #expect(looked[ai: "result"][ai: "notInPicture"] == .string("Not in the picture: the generated music, which isn't bought yet."))
        // Only the turn's own step log grew: every edit, effect, control, music and the change rows are as they were.
        var after = session.project, before = kept
        after.agentThread = nil; before.agentThread = nil
        #expect(after == before)
        #expect(session.project.agentThread?.turns.last?.changes == kept.agentThread?.turns.last?.changes)
        #expect(run.turn.changes.count == 1 && run.turn.offers.count == 1)
        #expect(run.turn.offers.allSatisfy { $0.state == .offered })
    }

    @Test @MainActor func aProposalThatIsUndoneReplacedUnknownOrAnotherTurnsIsRefused() async throws {
        let project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        let drawn = Drawn()
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(),
            connector: ScriptedConnector(replies: []), model: "fixture", finishedFrames: drawn.draw)
        var run = AgentChatSession.Run(turn: AgentTurn(id: "t1", createdAt: Date(), request: .init(text: "Name the point"),
                                                       connector: "fixture", model: "fixture"))
        _ = try await session.perform(.init(tool: "propose_timeline", args: Self.title), run: &run, expectedProposalInputs: session.project)
        let change = try #require(run.turn.changes.first)

        _ = try await session.perform(Self.look("t1-c9", clip: "clip-2f1c"), run: &run, expectedProposalInputs: session.project)
        #expect(Self.refusal(run.results.last) == "There is no change t1-c9 in this turn. Use an id from propose_timeline's changes.")

        // The saved row counts, never the run's own copy (review 2 of the finished picture, finding F).
        func saved(_ edit: (inout AgentTurn) -> Void) throws {
            var edited = session.project
            let index = try #require(edited.agentThread?.turns.firstIndex { $0.id == "t1" })
            edit(&edited.agentThread!.turns[index])
            session.updateProject(edited)
        }
        try saved { $0.changes[0].state = .undone }
        _ = try await session.perform(Self.look(change.id), run: &run, expectedProposalInputs: session.project)
        #expect(Self.refusal(run.results.last) == "Change \(change.id) was undone, so the picture can't show it.")

        try saved { turn in
            turn.changes[0].state = .applied
            var later = turn.changes[0]
            later.id = "t1-c2"
            turn.changes.append(later)
        }
        _ = try await session.perform(Self.look(change.id), run: &run, expectedProposalInputs: session.project)
        #expect(Self.refusal(run.results.last) == "Change \(change.id) was replaced by t1-c2 in this turn. Look at t1-c2 instead.")

        // Each call saved turn t1 in the thread; a later turn can't show that turn's change as the present state.
        #expect(session.project.agentThread?.turns.contains { $0.id == "t1" } == true)
        var other = AgentChatSession.Run(turn: AgentTurn(id: "t2", createdAt: Date(), request: .init(text: "Look again"),
                                                         connector: "fixture", model: "fixture"))
        _ = try await session.perform(Self.look(change.id, clip: "clip-2f1c"), run: &other, expectedProposalInputs: session.project)
        #expect(Self.refusal(other.results.last)
                == "Change \(change.id) belongs to another turn. Look at a change from this turn, or without proposal at the clip as it is now.")
        #expect(drawn.projects.withLock { $0.isEmpty })
    }
}
