namespace VoxClip.Core.Domain.Shared;

/// <summary>Speech coverage for a single transcript.</summary>
public static class TranscriptSpeechQuality
{
    // Below 45 speech-time words per minute is sparse; above 35% unclear leaves too much context missing.
    private const double MinimumWordsPerSpeechMinute = 45;
    private const double MaximumUnclearShare = 0.35;

    /// <summary>Whether the transcript is too thin for clip finding.</summary>
    public static bool IsThin(IReadOnlyList<TimedWord> words)
    {
        var speech = words.Where(word => word.Kind != WordKind.Event && double.IsFinite(word.Start) && double.IsFinite(word.End) && word.End > word.Start)
            .OrderBy(word => word.Start).ToArray();
        var spokenWords = speech.Where(word => word.Kind == WordKind.Word).ToArray();
        if (spokenWords.Length == 0) return speech.Length > 0;
        var earliestWordEnd = spokenWords.Min(word => word.End);
        var latestWordStart = spokenWords[^1].Start;
        var countedSpeech = speech.Where(word => !word.IsUnclearSpeech || (word.Start >= earliestWordEnd && word.End <= latestWordStart)).ToArray();
        var speechSeconds = CoveredSeconds(countedSpeech);
        return spokenWords.Length * 60 < MinimumWordsPerSpeechMinute * speechSeconds ||
               CoveredSeconds(countedSpeech.Where(word => word.IsUnclearSpeech)) > MaximumUnclearShare * speechSeconds;
    }

    private static double CoveredSeconds(IEnumerable<TimedWord> words)
    {
        var covered = 0.0;
        var lastEnd = double.NegativeInfinity;
        foreach (var word in words)
        {
            covered += Math.Max(0, word.End - Math.Max(lastEnd, word.Start));
            lastEnd = Math.Max(lastEnd, word.End);
        }
        return covered;
    }
}
