import Foundation
import Testing
@testable import VoxClipCore

/// A chat change and its Undo still work when the project holds something that points at its words or at a later
/// recording: a caption translation, a word-based bleep, a bleep on a word of a second recording, a motion cue in a
/// second recording. Their patch documents keep the transcript and spoken recordings these are checked against
/// (review 2b, B3); other projects keep the fast path (AgentTurnsHandEditCostTests).
@Suite(.offlineFixtures)
struct AgentTurnsWordReferenceTests {
    private static let at = Date(timeIntervalSince1970: 1_795_790_000)

    private static func basis(_ kind: String) throws -> Project {
        var project: Project
        switch kind {
        case "translation":
            project = try ProjectJSON.decode(FixtureLoader.data("fixtures/clip-controls/clip-controls-project.voxclip"))
            project.captionTranslations = [CaptionTranslation(id: "tr-1", clipId: nil, startWordId: "w2", endWordId: "w5", language: "es", text: "cuatro mil")]
        case "bleep":
            project = try ProjectJSON.decode(FixtureLoader.data("fixtures/clip-effects/effects-project.voxclip"))
            #expect(project.clipEffects.contains { $0.kind == .bleep && $0.wordIds?.isEmpty == false })
        case "second-recording bleep":
            project = try ProjectJSON.decode(FixtureLoader.data("fixtures/recordings/two-recordings.voxclip"))
            project.clipEffects = [ClipEffect(id: "fx-bleep-r2", clipId: nil, kind: .bleep, start: 4, end: 4.1, wordIds: ["r2.w1"])]
        default:
            project = try ProjectJSON.decode(FixtureLoader.data("fixtures/recordings/two-recordings.voxclip"))
            #expect(project.media.source.durationSeconds < 4.8 && project.media.clockDurationSeconds >= 4.8, "the cue sits in the second recording")
            project.motionCues = [MotionCue(id: "cue-r2", clipID: "clip-main", sourceStart: 4.2, sourceEnd: 4.8,
                                            keyframes: [MotionKeyframe(progress: 0), MotionKeyframe(progress: 1, scale: 1.2)])]
        }
        project.agentThread = AgentThread(id: "th-test")
        return try ProjectJSON.decode(ProjectJSON.encode(project))
    }

    private static func styled(_ styleId: String, _ project: Project) -> Project {
        var project = project
        project.captions.styleId = styleId
        return project
    }

    @Test(arguments: ["translation", "bleep", "second-recording bleep", "second-recording motion cue"])
    func aWatchedStyleChangeAndItsUndoWork(_ kind: String) throws {
        let basis = try Self.basis(kind)
        let first = Self.styled("off", basis)
        let change = try #require(try AgentTurns.change(from: basis, to: first, id: "style", label: "Style", undoName: "Style"), "\(kind)")
        let recorded = try AgentTurns.record(AgentTurn(id: "t1", createdAt: Self.at, request: .init(text: "Edit this"), connector: "claude-code",
                                                       model: "default", summary: "Changed the edit", state: .running, changes: [change]),
                                             in: first, threadId: "th-test")
        let hand = try AgentTurns.logHandEdit(from: recorded, to: Self.styled("vox-bold", recorded), undoName: "Hand style",
                                              target: "Captions", at: Self.at)
        #expect(hand.agentThread?.turns.last?.events.map(\.undoName) == ["Hand style"], "\(kind): the hand edit is in the history")
        let plan = try AgentTurns.planUndo(hand, turnId: "t1", changeId: "style")
        #expect(plan.requiresConfirmation, "\(kind): the hand edit over the watched style asks first")
        let undone = try AgentTurns.undo(hand, plan: plan, confirmed: true)
        #expect(undone.captions.styleId == basis.captions.styleId, "\(kind)")
        #expect(undone.transcript == basis.transcript && undone.media.spokenSources == basis.media.spokenSources, "\(kind)")
        #expect(undone.captionTranslations == basis.captionTranslations && undone.clipEffects == basis.clipEffects
                && undone.motionCues == basis.motionCues, "\(kind)")
        _ = try ProjectJSON.decode(ProjectJSON.encode(undone))
    }
}
