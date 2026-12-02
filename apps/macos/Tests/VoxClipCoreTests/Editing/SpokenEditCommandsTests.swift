import Testing
@testable import VoxClipCore

@Suite struct SpokenEditCommandsTests {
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
