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
        Project.Transcript is { } transcript
            ? TranscriptionSpot.Targets(transcript, ids).Where(spot => !Project.Edits.Corrections.ContainsKey(spot.Id)).ToArray() : [];

    internal async Task<int> TranscribeSpotsAsync(IReadOnlySet<string>? ids, bool paidApproved,
        Func<TranscriptionSpot, CancellationToken, Task<IReadOnlyList<TimedWord>>> recognize, CancellationToken ct)
    {
        if (isLeaving || IsReadOnly || PaidTranscriptionSpots && !paidApproved) return 0;
        var baseline = Project;
        var recovered = new Dictionary<string, IReadOnlyList<TimedWord>>(StringComparer.Ordinal);
        foreach (var spot in TranscriptionSpots(ids))
        {
            ct.ThrowIfCancellationRequested();
            if (isLeaving || !ReferenceEquals(Project, baseline)) return 0;
            recovered[spot.Id] = await recognize(spot, ct);
        }
        ct.ThrowIfCancellationRequested();
        if (isLeaving || !ReferenceEquals(Project, baseline) || recovered.Count == 0) return 0;
        if (!ApplyBatch([new EditOperation.MergeTranscribedSpots(recovered)], "Transcribe these spots again")) return 0;
        var remaining = TranscriptionSpots(ids).Select(spot => spot.Id).ToHashSet(StringComparer.Ordinal);
        return recovered.Keys.Count(id => !remaining.Contains(id));
    }
}
