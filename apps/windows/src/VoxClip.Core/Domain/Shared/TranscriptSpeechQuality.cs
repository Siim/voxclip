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
        var speechSeconds = CoveredSeconds(speech);
        if (speechSeconds == 0) return false;
        var spokenWords = speech.Count(word => word.Kind == WordKind.Word);
        return spokenWords * 60 < MinimumWordsPerSpeechMinute * speechSeconds ||
               CoveredSeconds(speech.Where(word => word.IsUnclearSpeech)) > MaximumUnclearShare * speechSeconds;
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
