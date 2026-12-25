import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClipCore

/// A proposal never lands on an effect by its position (scene plan, package 2, look and fix). Planned effect and punch-in ids
/// count from 0 in every proposal, so a later proposal must never take an id the project already uses for another item; a fix
/// that proposes this turn's text again replaces it, and nothing kept or made by the creator is touched.
@Suite(.offlineFixtures) @MainActor struct AgentChatProposalIDsTests {
    static let clip = "clip-2f1c"
    static let bottom: JSONValue = .object(["x": .number(0.3), "y": .number(0.8), "width": .number(0.4), "height": .number(0.1)])

    static func project() throws -> Project {
        try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
    }

    static func effect(_ kind: String, _ start: Int, _ end: Int, text: String? = nil, region: JSONValue? = nil,
                       scale: Double? = nil) -> JSONValue {
        var fields: [String: JSONValue] = ["kind": .string(kind), "startWord": .number(Double(start)), "endWord": .number(Double(end)),
                                           "reason": .string("Name it.")]
        fields["text"] = text.map(JSONValue.string)
        fields["region"] = region
        fields["scale"] = scale.map(JSONValue.number)
        return .object(fields)
    }

    static func propose(_ effects: [JSONValue], edits: [JSONValue] = []) -> JSONValue {
        var args: [String: JSONValue] = ["clipId": .string(clip), "reason": .string("On screen."), "effects": .array(effects)]
        if !edits.isEmpty { args["edits"] = .array(edits) }
        return .object(["tool": .string("propose_timeline"), "args": .object(args)])
    }

    static func step(_ say: String, _ calls: [JSONValue], done: Bool = false) -> JSONValue {
        .object(["say": .string(say), "calls": .array(calls), "done": .bool(done)])
    }

    /// One turn of scripted proposals on `project`, then an answer; every proposal must apply.
    static func run(_ project: Project, _ proposals: [JSONValue]) async throws -> AgentChatSession {
        let connector = ScriptedConnector(replies: proposals.map { step("Working on it.", [$0]) } + [step("Done.", [], done: true)])
        let session = try AgentChatSession(project: project, shared: SharedResources.locate(), connector: connector, model: "fixture")
        session.context = .init(clipID: clip)
        await session.send(.init(text: "Put the words on screen."))
        let steps = (session.project.agentThread?.turns.last?.steps ?? []).map { "\($0.tool) \($0.ok): \($0.digest.prefix(300))" }
        try #require(await connector.requests.count == proposals.count + 1, "stopped at \(session.status) after \(steps)")
        try #require(session.project.agentThread?.turns.last?.steps.allSatisfy(\.ok) == true, "\(steps)")
        return session
    }

    static func texts(_ project: Project, _ kind: ClipEffect.Kind = .title) -> [String] {
        project.clipEffects.filter { $0.clipId == clip && $0.kind == kind }.sorted { $0.start < $1.start }.compactMap(\.text)
    }

    static func title(_ text: String, in project: Project) -> ClipEffect? {
        project.clipEffects.first { $0.clipId == clip && $0.kind == .title && $0.text == text }
    }

    /// Titles A and B, then a fix that proposes only one of them in a new place: the clip has the moved one and the other,
    /// never two of one and never one lost, and the fix's change touches only the title it moved.
    @Test(arguments: ["The main point", "What comes next"])
    func aFixOfOneTitleReplacesThatTitleAndKeepsTheOther(_ moved: String) async throws {
        let words = ["The main point": (9, 11), "What comes next": (13, 16)]
        let session = try await Self.run(try Self.project(), [
            Self.propose([Self.effect("motionTitle", 9, 11, text: "The main point"), Self.effect("motionTitle", 13, 16, text: "What comes next")]),
            Self.propose([Self.effect("motionTitle", words[moved]!.0, words[moved]!.1, text: moved, region: Self.bottom)]),
        ])
        #expect(Self.texts(session.project) == ["The main point", "What comes next"])
        let fixed = try #require(Self.title(moved, in: session.project))
        #expect(fixed.rect.map(FrameMark.titlePosition) == .bottom)
        let other = try #require(Self.title(moved == "The main point" ? "What comes next" : "The main point", in: session.project))
        #expect(other.rect == nil && other.position == .top)
        let changes = try #require(session.project.agentThread?.turns.last?.changes)
        #expect(changes.count == 2)
        let paths = changes.last?.patch.map(\.path) ?? []
        #expect(!paths.isEmpty && paths.allSatisfy { $0.hasPrefix("/clipEffects[id=\(fixed.id)]") }, "\(paths)")
    }

    /// A fix that deletes the old title and adds another keeps the new one, whatever its words.
    @Test(arguments: ["Main point", "The main point"])
    func aFixThatDeletesTheOldTitleAndAddsANewOneKeepsTheNewOne(_ text: String) async throws {
        let first = try await Self.run(try Self.project(), [
            Self.propose([Self.effect("motionTitle", 9, 11, text: "The main point"), Self.effect("motionTitle", 13, 16, text: "What comes next")]),
        ])
        let old = try #require(Self.title("The main point", in: first.project))
        let session = try await Self.run(try Self.project(), [
            Self.propose([Self.effect("motionTitle", 9, 11, text: "The main point"), Self.effect("motionTitle", 13, 16, text: "What comes next")]),
            Self.propose([Self.effect("motionTitle", 9, 11, text: text, region: Self.bottom)],
                         edits: [.object(["op": .string("delete"), "item": .string("effect:\(old.id)")])]),
        ])
        #expect(Self.texts(session.project).sorted() == [text, "What comes next"].sorted())
        #expect(Self.title(text, in: session.project)?.rect.map(FrameMark.titlePosition) == .bottom)
    }

    /// A title the creator kept earlier, under the id a new proposal's first effect is planned with, is never overwritten:
    /// the new lower third is added beside it.
    @Test func anEarlierTitleIsNeverOverwrittenByANewEffectsNumber() async throws {
        var project = try Self.project()
        let kept = ClipEffect(id: "\(Self.clip)-plan-fx-0", clipId: Self.clip, kind: .title, start: 5.9, end: 6.9, text: "Kept title",
                              position: .top)
        project = try ClipEffects.adding([kept], to: project)
        let session = try await Self.run(project, [Self.propose([Self.effect("lowerThird", 13, 16, text: "Ada Example")])])
        #expect(session.project.clipEffects.first { $0.id == kept.id } == kept)
        #expect(Self.texts(session.project, .lowerThird) == ["Ada Example"])
        #expect(Self.texts(session.project) == ["Kept title"])
    }

    /// A punch-in kept earlier under the planned id doesn't make a punch-in at another time look like an overlap.
    @Test func aPunchInAtAnotherTimeIsNotRefusedForAnEarlierOnesNumber() async throws {
        var project = try Self.project()
        let earlier = MotionCue(id: "\(Self.clip)-plan-fx-0", clipID: Self.clip, sourceStart: 5.9, sourceEnd: 6.5,
                                keyframes: [.init(progress: 0, scale: 1.1), .init(progress: 1, scale: 1.1)])
        project = try #require(ClipAutopilotMapping.addingMotionCue(earlier, to: project))
        let session = try await Self.run(project, [Self.propose([Self.effect("punchIn", 14, 15, scale: 1.1)])])
        let cues = session.project.motionCues.filter { $0.clipID == Self.clip }
        #expect(cues.count == 2)
        #expect(cues.contains(earlier))
    }

    /// Undo of each change brings back what was there before it: the fix first, then the titles; or the titles first, which
    /// asks to take the fix with them.
    @Test func undoOfEachChangeBringsBackWhatWasThereBeforeIt() async throws {
        let original = try Self.project()
        let session = try await Self.run(original, [
            Self.propose([Self.effect("motionTitle", 9, 11, text: "The main point"), Self.effect("motionTitle", 13, 16, text: "What comes next")]),
            Self.propose([Self.effect("motionTitle", 13, 16, text: "What comes next", region: Self.bottom)]),
        ])
        let project = session.project
        let turn = try #require(project.agentThread?.turns.last)
        let (titles, fix) = (turn.changes[0].id, turn.changes[1].id)
        // The fix, then the titles.
        let withoutFix = try AgentTurns.undo(project, plan: AgentTurns.planUndo(project, turnId: turn.id, changeId: fix))
        #expect(Self.texts(withoutFix) == ["The main point", "What comes next"])
        #expect(withoutFix.clipEffects.allSatisfy { $0.rect == nil })
        let plan = try AgentTurns.planUndo(withoutFix, turnId: turn.id, changeId: titles)
        let bare = try AgentTurns.undo(withoutFix, plan: plan, confirmed: plan.requiresConfirmation)
        #expect(bare.clipEffects == original.clipEffects)
        // The titles first: the fix depends on them and goes too, once confirmed.
        let both = try AgentTurns.planUndo(project, turnId: turn.id, changeId: titles)
        #expect(both.dependants.compactMap(\.changeId) == [fix])
        #expect(try AgentTurns.undo(project, plan: both, confirmed: true).clipEffects == original.clipEffects)
    }

    /// The command line's proposal (no chat turn) adds its title beside an earlier one with the planned id, never over it.
    @Test func aCommandLineProposalNeverOverwritesAnEarlierEffect() throws {
        var project = try Self.project()
        let kept = ClipEffect(id: "\(Self.clip)-plan-fx-0", clipId: Self.clip, kind: .title, start: 5.9, end: 6.9, text: "Kept title",
                              position: .top)
        project = try ClipEffects.adding([kept], to: project)
        guard case .object(let call) = Self.propose([Self.effect("motionTitle", 13, 16, text: "What comes next")]),
              let arguments = call["args"] else { return }
        let proposal = try HarnessProposal(timelines: [HarnessTimeline.read(arguments)], project: project)
        let reviewed = try proposal.review(project, shared: SharedResources.locate()).project
        #expect(reviewed.clipEffects.first { $0.id == kept.id } == kept)
        #expect(Self.texts(reviewed) == ["Kept title", "What comes next"])
    }
}
