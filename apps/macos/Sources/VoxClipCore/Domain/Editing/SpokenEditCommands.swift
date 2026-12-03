import Foundation

public enum SpokenEditCommands {
    public struct Proposal: Equatable, Sendable {
        public let commandCount: Int
        public let cutWordIds: Set<String>

        public init(commandCount: Int, cutWordIds: Set<String>) {
            self.commandCount = commandCount
            self.cutWordIds = cutWordIds
        }
    }

    public static func propose(words: [TimedWord], alreadyCut: Set<String> = []) -> Proposal {
        let visible = words.filter { $0.kind == .word && !alreadyCut.contains($0.id) }
        func utteranceBoundary(before index: Int) -> Bool {
            index == 0 || index == visible.count || endsSentence(visible[index - 1].text) ||
                visible[index].start - visible[index - 1].end >= 1
        }
        let tokensByWord = visible.map { wordTokens(in: $0.text) }
        let tokens: [Token] = tokensByWord.enumerated().flatMap { (wordIndex: Int, parts: [String]) -> [Token] in
            parts.indices.map { Token(text: parts[$0], wordIndex: wordIndex, first: $0 == 0, last: $0 == parts.count - 1) }
        }
        var commands: [Range<Int>] = []
        var cursor = 0
        while cursor < tokens.count {
            if tokens[cursor].first, let phrase = phrases.first(where: { phrase in
                let end = cursor + phrase.count
                return end <= tokens.count && tokens[end - 1].last &&
                    tokens[cursor..<end].map(\.text).elementsEqual(phrase) &&
                    !((tokens[cursor].wordIndex + 1)..<(tokens[end - 1].wordIndex + 1))
                        .contains(where: { utteranceBoundary(before: $0) })
            }) {
                commands.append(tokens[cursor].wordIndex..<(tokens[cursor + phrase.count - 1].wordIndex + 1))
                cursor += phrase.count
            } else {
                cursor += 1
            }
        }

        var cuts: Set<String> = []
        var commandCount = 0
        var previousEnd = 0
        for (index, command) in commands.enumerated() {
            // A sentence end, a dash or a long pause marks the left edge. A short pause counts only when the
            // next sentence repeats the attempt.
            let markedLeft = utteranceBoundary(before: command.lowerBound) ||
                endsSentence(visible[command.lowerBound - 1].text, orMarkedBreak: true)
            guard markedLeft || visible[command.lowerBound].start - visible[command.lowerBound - 1].end >= shortPause
            else { continue }
            let nextStart = index + 1 < commands.count ? commands[index + 1].lowerBound : visible.count
            let restartFirst = (command.upperBound..<nextStart).first(where: { !tokensByWord[$0].isEmpty }) ?? nextStart
            let hasRightBoundary = (command.upperBound...restartFirst).contains { utteranceBoundary(before: $0) }

            var matchingAttempt: Range<Int>?
            if let attemptLast = (previousEnd..<command.lowerBound).last(where: { !tokensByWord[$0].isEmpty }),
               restartFirst < nextStart {
                let attemptStart = (previousEnd..<attemptLast).last(where: { endsSentence(visible[$0].text) })
                    .map { $0 + 1 } ?? previousEnd
                let restartEnd = (restartFirst..<nextStart).first(where: { endsSentence(visible[$0].text) })
                    .map { $0 + 1 } ?? nextStart
                let attempt = attemptStart..<command.lowerBound
                let repeated = contentWords(visible[attempt]).intersection(contentWords(visible[restartFirst..<restartEnd]))
                if repeated.count >= 2 { matchingAttempt = attempt }
            }
            // A bare "uuesti" also begins ordinary clauses, so it needs a boundary after it as well.
            let bareUuesti = command.count == 1 && tokensByWord[command.lowerBound] == ["uuesti"]
            guard markedLeft || matchingAttempt != nil,
                  hasRightBoundary || (matchingAttempt != nil && !bareUuesti) else { continue }
            commandCount += 1
            previousEnd = command.upperBound
            cuts.formUnion(visible[command].map(\.id))
            if let matchingAttempt { cuts.formUnion(visible[matchingAttempt].map(\.id)) }
        }
        return Proposal(commandCount: commandCount, cutWordIds: cuts)
    }

    private struct Token {
        let text: String
        let wordIndex: Int
        let first: Bool
        let last: Bool
    }

    private static let shortPause = 0.3

    private static let phrases = [
        ["cut", "this", "again"], ["cut", "this"], ["cut", "that"], ["scratch", "that"],
        ["let", "me", "redo", "that"], ["start", "again"], ["lõika", "see", "välja"], ["uuesti"]
    ]

    private static func endsSentence(_ text: String, orMarkedBreak: Bool = false) -> Bool {
        guard let last = text.reversed().first(where: { !"\"'”’»)]}".contains($0) && !$0.isWhitespace }) else { return false }
        return TranscriptParagraphs.endsSentence(String(last)) || (orMarkedBreak && last == "—")
    }

    private static func wordTokens(in text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static func contentWords(_ words: ArraySlice<TimedWord>) -> Set<String> {
        Set(words.flatMap { word in
            let text = word.text
            guard text.contains("'") || text.contains("’") else { return wordTokens(in: text) }
            return wordTokens(in: text.lowercased().replacingOccurrences(
                of: #"\b[a-z]+n['’]t\b|(?<=\p{L})['’](?:re|ve|ll|[dms])\b"#, with: "", options: .regularExpression))
        }.filter { $0.count > 1 && $0.contains(where: \.isLetter) && !functionWords.contains($0) })
    }

    private static let functionWords: Set<String> = Set("""
        about after again all also am an and any are as at back be because been before being but by can could did do does
        doing down each for from get got had has have he her here him his how if in into is it its just let like may me
        might more most much must my no not now of off on one only or other our out over really said same she should so
        some than that the their them then there these they thing things this those through to too up us very was we
        well were what when where which who will with would yeah yes you your
        aga alla ega ei ehk enne et ja juba kas ka kes küll kui kuid ma me meid meil meie mind minu mis mu mul nad nagu
        need nii ning nüüd oli olemas oleks olen olid olla olnud oma on peale pärast praegu saab sa saad said saab seda
        see seal seda selle sest siin siis sina sind sinu sul ta teda teile te teie tema too või väga veel välja ära üle
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
