import Testing
@testable import VoxClipCore

@Suite struct SpokenEditCommandsTests {
    private struct Vector: Decodable {
        struct Word: Decodable { let id: String; let text: String; let start: Double? }
        let name: String
        let words: [Word]
        let alreadyCut: Set<String>?
        let commandCount: Int
        let cutWordIds: Set<String>
    }

    @Test func sharedVectors() throws {
        let vectors = try FixtureLoader.decode([Vector].self, at: "fixtures/spoken-commands/vectors.json")
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let words = vector.words.enumerated().map { index, word in
                let start = word.start ?? Double(index)
                return TimedWord(id: word.id, text: word.text, start: start, end: start + 1)
            }
            let proposal = SpokenEditCommands.propose(words: words, alreadyCut: vector.alreadyCut ?? [])
            #expect(proposal.commandCount == vector.commandCount, "\(vector.name)")
            #expect(proposal.cutWordIds == vector.cutWordIds, "\(vector.name)")
        }
    }

    @Test func restartCutsOnlyTheImmediateAttempt() {
        let words = timedWords("Welcome back. Bright lanterns sputtered. CUT, THIS! Bright lanterns glowed.")
        let proposal = SpokenEditCommands.propose(words: words)
        #expect(proposal.commandCount == 1)
        #expect(proposal.cutWordIds == ["2", "3", "4", "5", "6"])
    }

    @Test func repeatedFunctionWordsDoNotMakeARestart() {
        let words = timedWords("We can paint. Scratch that. We can sail.")
        #expect(SpokenEditCommands.propose(words: words).cutWordIds == ["3", "4"])
    }

    @Test func ignoresAlreadyCutWordsInCommandsAndRestartMatching() {
        let words = timedWords("Bright lanterns sputtered. Cut this. Bright lanterns glowed. Start again.")
        let proposal = SpokenEditCommands.propose(words: words, alreadyCut: ["5", "9"])
        #expect(proposal.commandCount == 1)
        #expect(proposal.cutWordIds == ["3", "4"])
    }

    private func timedWords(_ text: String) -> [TimedWord] {
        text.split(separator: " ").enumerated().map { index, word in
            TimedWord(id: String(index), text: String(word), start: Double(index), end: Double(index + 1))
        }
    }
}
