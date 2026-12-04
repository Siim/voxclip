public enum TranscriptSpeechQuality {
    // Below 45 speech-time words per minute is sparse; above 35% unclear leaves too much context missing.
    private static let minimumWordsPerSpeechMinute = 45.0
    private static let maximumUnclearShare = 0.35

    public static func isThin(_ words: [TimedWord]) -> Bool {
        let speech = words.filter { $0.kind != .event && $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }
            .sorted { $0.start < $1.start }
        let spokenWords = speech.filter { $0.kind == .word }
        guard let earliestWordEnd = spokenWords.min(by: { $0.end < $1.end })?.end,
              let latestWordStart = spokenWords.last?.start else { return !speech.isEmpty }
        let countedSpeech = speech.filter { !$0.isUnclearSpeech || ($0.start >= earliestWordEnd && $0.end <= latestWordStart) }
        let speechSeconds = coveredSeconds(countedSpeech)
        return Double(spokenWords.count) * 60 < minimumWordsPerSpeechMinute * speechSeconds
            || coveredSeconds(countedSpeech.filter(\.isUnclearSpeech)) > maximumUnclearShare * speechSeconds
    }

    private static func coveredSeconds(_ words: [TimedWord]) -> Double {
        var covered = 0.0, lastEnd = -Double.infinity
        for word in words {
            covered += max(0, word.end - max(lastEnd, word.start))
            lastEnd = max(lastEnd, word.end)
        }
        return covered
    }
}
