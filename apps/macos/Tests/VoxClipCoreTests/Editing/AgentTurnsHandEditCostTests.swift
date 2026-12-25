#if DEBUG // `ProjectJSONCounters.measure` is DEBUG only.
import Foundation
import Testing
@testable import VoxClipCore

/// A hand edit logged into the chat history measures the thread once, not once per turn, and its patch documents leave
/// the transcript out; with nothing applied to watch and no pending clip, it diffs nothing (speed audit F1). What it logs
/// and refuses stays the same; the shared undo cases and the rest of AgentTurnsTests cover that.
@Suite(.offlineFixtures)
struct AgentTurnsHandEditCostTests {
    private static let at = Date(timeIntervalSince1970: 1_795_790_000)

    private static func base() throws -> Project {
        var project = try ProjectJSON.decode(FixtureLoader.data("fixtures/projects/clip-from-long-take.voxclip"))
        project.agentThread = AgentThread(id: "th-test")
        return try ProjectJSON.decode(ProjectJSON.encode(project))
    }

    private static func styled(_ styleId: String, _ project: Project) -> Project {
        var project = project
        project.captions.styleId = styleId
        return project
    }

    /// `count` finished replies with nothing changed, after `project`'s turns.
    private static func withFailedReplies(_ count: Int, in project: Project) throws -> Project {
        var project = project
        for index in 0..<count {
            let turn = AgentTurn(id: "f\(index)", createdAt: at, request: .init(text: "Try \(index)"), connector: "claude-code",
                                 model: "default", state: .failed)
            project = try AgentTurns.record(turn, in: project, threadId: "th-test")
        }
        return project
    }

    @Test func aHandEditMeasuresTheThreadOnceAndLeavesTheTranscriptOut() throws {
        let basis = try Self.base()
        let words = try #require(basis.transcript?.words.count)
        try #require(words > 10)
        let first = Self.styled("off", basis)
        let change = try #require(try AgentTurns.change(from: basis, to: first, id: "first", label: "Style", undoName: "Style"))
        var project = try AgentTurns.record(AgentTurn(id: "t1", createdAt: Self.at, request: .init(text: "Edit this"), connector: "claude-code",
                                                      model: "default", summary: "Changed the edit", state: .running, changes: [change]),
                                            in: first, threadId: "th-test")
        project = try Self.withFailedReplies(20, in: project)
        let turns = try #require(project.agentThread?.turns.count)
        let edited = Self.styled("vox-bold", project)

        let (hand, counts) = try ProjectJSONCounters.measure {
            try AgentTurns.logHandEdit(from: project, to: edited, undoName: "Hand style", target: "Captions", at: Self.at)
        }
        // On the latest history row, as every hand edit.
        #expect(hand.agentThread?.turns.last?.events.map(\.undoName) == ["Hand style"])
        #expect(hand.captions.styleId == "vox-bold")
        #expect(counts.threadSizes == 1, "measured a thread of \(turns) turns \(counts.threadSizes) times")
        #expect(counts.patchDocuments == 2)
        #expect(counts.patchDocumentWords == 0, "patch documents encoded \(counts.patchDocumentWords) words of \(words)")
    }

    @Test func aHandEditWithNothingToWatchDiffsNothing() throws {
        // A reply that changed nothing: no applied change to watch, nothing pending.
        let project = try Self.withFailedReplies(3, in: Self.base())
        var edited = project
        let word = try #require(project.transcript?.words.first { $0.kind == .word })
        edited.edits.cutWordIds.append(word.id)

        let (logged, counts) = try ProjectJSONCounters.measure {
            try AgentTurns.logHandEdit(from: project, to: edited, undoName: "Cut", target: "Full take", at: Self.at, openClipID: "clip-1")
        }
        #expect(logged == edited, "nothing to log")
        #expect(counts.patchDocuments == 0 && counts.threadSizes == 0, "\(counts)")
        // A hand edit across projects is still refused.
        var other = edited
        other.id = "another-project"
        #expect(throws: AgentTurns.Refusal.wrongProject) {
            try AgentTurns.logHandEdit(from: project, to: other, undoName: "Cut", target: "Full take", at: Self.at)
        }
    }
}
#endif
