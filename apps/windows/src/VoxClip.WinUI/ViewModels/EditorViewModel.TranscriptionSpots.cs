using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Speech;
using VoxClip.Core.Services.VoiceLab;

namespace VoxClip.App.ViewModels;

public sealed partial class EditorViewModel
{
    internal sealed record PaidSpotRetry(Project Baseline, IReadOnlySet<string> Ids, decimal Quote);
    private PaidSpotRetry? pendingPaidSpotRetry;

    public string? PaidSpotRetryMessage => pendingPaidSpotRetry is { } pending
        ? $"Only these unclear spots and a little surrounding audio are sent to ElevenLabs. Estimated cost: {TranscriptionSpotPriceLabel(pending.Quote, TranscriptEngine.Elevenlabs)}."
        : null;

    /// <summary>Shows the inline confirm in the editor notice. A plain flag, not a function binding on the message, which the
    /// WinUI XAML compiler turns into broken generated code.</summary>
    public bool HasPaidSpotRetry => pendingPaidSpotRetry is not null;

    internal bool OfferPaidSpotRetry(IReadOnlyList<TranscriptionSpot> spots)
    {
        if (Busy || isLeaving || IsReadOnly || spots.Count == 0 || EstimateTranscriptionSpots(spots, TranscriptEngine.Elevenlabs) is not { } quote)
            return false;
        SetPaidSpotRetry(new(Project, spots.Select(spot => spot.Id).ToHashSet(StringComparer.Ordinal), quote));
        return true;
    }

    internal void CancelPaidSpotRetry() => SetPaidSpotRetry(null);

    private void SetPaidSpotRetry(PaidSpotRetry? pending)
    {
        if (!SetProperty(ref pendingPaidSpotRetry, pending, nameof(PaidSpotRetryMessage))) return;
        OnPropertyChanged(nameof(HasPaidSpotRetry));
        OnPropertyChanged(nameof(HasEditorNotice));
    }

    internal PaidSpotRetry? ConfirmPaidSpotRetry()
    {
        var pending = pendingPaidSpotRetry;
        CancelPaidSpotRetry();
        if (pending is null || Busy || isLeaving || IsReadOnly) return null;
        if (ReferenceEquals(Project, pending.Baseline)) return pending;
        Notice = "The project changed. Request a new estimate before transcribing these spots.";
        return null;
    }

    internal const string AppleSpeechSpotsReason = "Apple Speech isn't available on Windows";
    internal bool SpotEngineUnavailable => Project.Transcript?.Engine.Id == TranscriptEngine.AppleSpeech;
    internal static bool SupportsSpotEngine(TranscriptEngine? engine) => engine is TranscriptEngine.Whispercpp or TranscriptEngine.Elevenlabs;

    internal string TranscriptionSpotPriceLabel(decimal? estimate, TranscriptEngine? choice = null) => (choice ?? Project.Transcript?.Engine.Id) switch
    {
        TranscriptEngine.Whispercpp => "Free on this PC",
        TranscriptEngine.Elevenlabs => estimate is { } amount ? VoiceLabCostPresentation.Format(amount) : "Price unavailable",
        _ => AppleSpeechSpotsReason,
    };

    internal decimal? EstimateTranscriptionSpots(IReadOnlyList<TranscriptionSpot> spots, TranscriptEngine? choice = null)
    {
        if ((choice ?? Project.Transcript?.Engine.Id) != TranscriptEngine.Elevenlabs) return null;
        try
        {
            return VoiceLabPricing.Estimate(VoiceLabPricedOperation.ElevenLabsSpeechToText, ElevenLabsScribe.ModelId,
                spots.Sum(spot => spot.End - spot.Start), 1, null, VoiceLabPrices.Load()).Usd;
        }
        catch (VoxClipException) { return null; }
    }

    internal string? TranscriptionSpotsAction(IReadOnlySet<string>? ids = null, TranscriptEngine? choice = null)
    {
        if (TranscriptionSpots(ids) is not { Count: > 0 } spots) return null;
        var title = choice switch
        {
            TranscriptEngine.Whispercpp => "Whisper",
            TranscriptEngine.Elevenlabs => "ElevenLabs",
            _ => "Transcribe these spots again",
        };
        return title + " · " + TranscriptionSpotPriceLabel(EstimateTranscriptionSpots(spots, choice), choice);
    }

    internal IReadOnlyList<TranscriptionSpot> TranscriptionSpots(IReadOnlySet<string>? ids = null) =>
        TranscriptionSpot.Targets(Project, ids);

    internal bool IsCurrentSpot(TranscriptionSpot spot) => TranscriptionSpots(new HashSet<string> { spot.Id }).Any(spot.MatchesMarker);

    internal async Task<int> TranscribeSpotsAsync(IReadOnlySet<string>? ids, bool paidApproved,
        Func<TranscriptionSpot, CancellationToken, Task<IReadOnlyList<TimedWord>>> recognize, CancellationToken ct, TranscriptEngine? choice = null)
    {
        var engine = choice ?? Project.Transcript?.Engine.Id;
        if (isLeaving || IsReadOnly || !SupportsSpotEngine(engine) || engine == TranscriptEngine.Elevenlabs && !paidApproved) return 0;
        var spots = TranscriptionSpots(ids);
        if (spots.Count == 0) return 0;
        var recovered = new Dictionary<string, IReadOnlyList<TimedWord>>(StringComparer.Ordinal);
        foreach (var spot in spots)
        {
            ct.ThrowIfCancellationRequested();
            if (isLeaving || IsReadOnly) return 0;
            if (!IsCurrentSpot(spot)) continue;
            recovered[spot.Id] = await recognize(spot, ct);
        }
        ct.ThrowIfCancellationRequested();
        if (isLeaving || IsReadOnly) return 0;
        var current = TranscriptionSpots(ids).ToDictionary(spot => spot.Id, StringComparer.Ordinal);
        var unchanged = spots.Where(spot => current.TryGetValue(spot.Id, out var latest) && spot.MatchesMarker(latest))
            .Select(spot => spot.Id).ToHashSet(StringComparer.Ordinal);
        var applicable = recovered.Where(pair => unchanged.Contains(pair.Key)).ToDictionary(StringComparer.Ordinal);
        var count = 0;
        if (ReplaceProject(TranscriptionSpot.Merge(Project, applicable), "Transcribe these spots again"))
        {
            var remaining = TranscriptionSpots(ids).Select(spot => spot.Id).ToHashSet(StringComparer.Ordinal);
            count = applicable.Keys.Count(id => !remaining.Contains(id));
        }
        var notices = new List<string>();
        if (count > 0) notices.Add($"Recovered words in {count} unclear {(count == 1 ? "spot" : "spots")}.");
        if (unchanged.Count < spots.Count) notices.Add("Some results weren’t applied because the transcript changed.");
        Notice = notices.Count > 0 ? string.Join(" ", notices) : recovered.Values.Any(words => words.Count > 0)
            ? "Recovered words couldn’t be applied to the unclear spots." : "No more words found.";
        return count;
    }
}
