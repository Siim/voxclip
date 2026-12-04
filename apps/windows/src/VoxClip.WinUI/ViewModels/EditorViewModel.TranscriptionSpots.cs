using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Speech;
using VoxClip.Core.Services.VoiceLab;

namespace VoxClip.App.ViewModels;

public sealed partial class EditorViewModel
{
    internal bool PaidTranscriptionSpots => Project.Transcript?.Engine.Id == TranscriptEngine.Elevenlabs;

    internal string TranscriptionSpotPriceLabel(decimal? estimate) => !PaidTranscriptionSpots ? "Free on this PC" :
        estimate is { } amount ? VoiceLabCostPresentation.Format(amount) : "Price unavailable";

    internal decimal? EstimateTranscriptionSpots(IReadOnlyList<TranscriptionSpot> spots)
    {
        if (!PaidTranscriptionSpots) return null;
        try
        {
            return VoiceLabPricing.Estimate(VoiceLabPricedOperation.ElevenLabsSpeechToText, ElevenLabsScribe.ModelId,
                spots.Sum(spot => spot.End - spot.Start), 1, null, VoiceLabPrices.Load()).Usd;
        }
        catch (VoxClipException) { return null; }
    }

    internal string? TranscriptionSpotsAction(IReadOnlySet<string>? ids = null) => TranscriptionSpots(ids) is { Count: > 0 } spots
        ? "Transcribe these spots again · " + TranscriptionSpotPriceLabel(EstimateTranscriptionSpots(spots)) : null;

    internal IReadOnlyList<TranscriptionSpot> TranscriptionSpots(IReadOnlySet<string>? ids = null) =>
        TranscriptionSpot.Targets(Project, ids);

    internal bool IsCurrentSpot(TranscriptionSpot spot) => TranscriptionSpots(new HashSet<string> { spot.Id }).Any(spot.MatchesMarker);

    internal async Task<int> TranscribeSpotsAsync(IReadOnlySet<string>? ids, bool paidApproved,
        Func<TranscriptionSpot, CancellationToken, Task<IReadOnlyList<TimedWord>>> recognize, CancellationToken ct)
    {
        if (isLeaving || IsReadOnly || PaidTranscriptionSpots && !paidApproved) return 0;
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
