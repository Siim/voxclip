public enum TranscriptSpeechQuality {
    // Below 45 speech-time words per minute is sparse; above 35% unclear leaves too much context missing.
    private static let minimumWordsPerSpeechMinute = 45.0
    private static let maximumUnclearShare = 0.35

    public static func isThin(_ words: [TimedWord]) -> Bool {
        let speech = words.filter { $0.kind != .event && $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }
            .sorted { $0.start < $1.start }
        let speechSeconds = coveredSeconds(speech)
        guard speechSeconds > 0 else { return false }
        let spokenWords = speech.count { $0.kind == .word }
        return Double(spokenWords) * 60 < minimumWordsPerSpeechMinute * speechSeconds
            || coveredSeconds(speech.filter(\.isUnclearSpeech)) > maximumUnclearShare * speechSeconds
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
