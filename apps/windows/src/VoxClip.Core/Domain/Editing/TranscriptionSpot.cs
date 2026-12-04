using VoxClip.Core.Domain.Shared;
using TranscriptModel = VoxClip.Core.Domain.Transcript.Transcript;

namespace VoxClip.Core.Domain.Editing;

/// <summary>A padded source-time range for re-transcribing an unclear marker.</summary>
/// <param name="Id">The marker's word ID.</param>
/// <param name="Start">The padded start in seconds.</param>
/// <param name="End">The padded end in seconds.</param>
public sealed record TranscriptionSpot(string Id, double Start, double End)
{
    /// <summary>Find the unclear markers eligible for a targeted transcription request.</summary>
    public static IReadOnlyList<TranscriptionSpot> Targets(TranscriptModel transcript, IReadOnlySet<string>? ids = null) =>
        transcript.Words.Where(word => word.IsUnclearSpeech && (ids?.Contains(word.Id) ?? true))
            .Select(word => new TranscriptionSpot(word.Id, Math.Max(0, word.Start - 0.15), Math.Min(transcript.DurationSeconds, word.End + 0.15)))
            .Where(spot => spot.End > spot.Start).ToArray();

    internal static EditState Merge(EditState state, IReadOnlyDictionary<string, IReadOnlyList<TimedWord>> recovered)
    {
        var usedIds = state.Transcript.Words.Select(word => word.Id).ToHashSet(StringComparer.Ordinal);
        var cut = state.CutWordIds.ToHashSet(StringComparer.Ordinal);
        var endIds = new Dictionary<string, string>(StringComparer.Ordinal);
        var markerByWord = new Dictionary<string, string>(StringComparer.Ordinal);
        var words = new List<TimedWord>();
        var markers = state.Transcript.Words.Where(word => word.IsUnclearSpeech && !state.Corrections.ContainsKey(word.Id) && recovered.ContainsKey(word.Id)).ToArray();
        var owned = new Dictionary<string, List<TimedWord>>(StringComparer.Ordinal);
        foreach (var marker in markers)
        {
            foreach (var word in recovered[marker.Id])
            {
                if (word.Kind != WordKind.Word || string.IsNullOrWhiteSpace(word.Text) || !double.IsFinite(word.Start) ||
                    !double.IsFinite(word.End) || word.Start >= word.End) continue;
                var midpoint = word.Start / 2 + word.End / 2;
                if (markers.FirstOrDefault(candidate => candidate.Start <= midpoint && midpoint < candidate.End) is not { } owner) continue;
                if (!owned.TryGetValue(owner.Id, out var candidates)) owned.Add(owner.Id, candidates = []);
                candidates.Add(word with { Start = Math.Max(word.Start, owner.Start), End = Math.Min(word.End, owner.End) });
            }
        }
        foreach (var marker in state.Transcript.Words)
        {
            if (!owned.TryGetValue(marker.Id, out var candidates))
            {
                words.Add(marker);
                continue;
            }
            var accepted = new List<TimedWord>();
            var lastEnd = marker.Start;
            var suffix = 2;
            foreach (var word in candidates.OrderBy(word => word.Start))
            {
                if (word.Start < lastEnd || word.Start >= word.End) continue;
                lastEnd = word.End;
                var id = marker.Id;
                if (accepted.Count != 0)
                {
                    do
                    {
                        var ending = $"-spot-{suffix++}";
                        id = marker.Id[..Math.Min(marker.Id.Length, 64 - ending.Length)] + ending;
                    } while (!usedIds.Add(id));
                    markerByWord.Add(id, marker.Id);
                }
                if (state.CutWordIds.Contains(marker.Id)) cut.Add(id);
                accepted.Add(word with { Id = id });
            }
            if (accepted.Count == 0)
            {
                words.Add(marker);
                continue;
            }
            accepted[0] = accepted[0] with { Start = marker.Start };
            accepted[^1] = accepted[^1] with { End = marker.End };
            endIds[marker.Id] = accepted[^1].Id;
            words.AddRange(accepted);
        }
        if (endIds.Count == 0) return state;
        string RemapPause(string id)
        {
            const string prefix = "pause-after-";
            return id.StartsWith(prefix, StringComparison.Ordinal) && endIds.TryGetValue(id[prefix.Length..], out var end)
                ? EditingAlgorithms.PauseId(end) : id;
        }
        var clips = state.Clips.Select(clip => clip with
        {
            EndWordId = endIds.GetValueOrDefault(clip.EndWordId, clip.EndWordId),
            Parts = clip.Parts?.Select(part => part with { EndWordId = endIds.GetValueOrDefault(part.EndWordId, part.EndWordId) }).ToArray(),
            PacingPauseCuts = clip.PacingPauseCuts?.ToDictionary(pair => RemapPause(pair.Key), pair => pair.Value, StringComparer.Ordinal),
        }).ToArray();
        var pauses = EditingAlgorithms.DetectPauses(words, state.PauseThresholdSeconds).Where(pause =>
        {
            if (state.ProjectClock is not { } clock) return true;
            var before = words[pause.AfterIndex].Id;
            var after = words[pause.AfterIndex + 1].Id;
            return clock.RegionOf(markerByWord.GetValueOrDefault(before, before)) == clock.RegionOf(markerByWord.GetValueOrDefault(after, after));
        }).ToArray();
        return state with { Transcript = state.Transcript with { Words = words }, CutWordIds = cut, Clips = clips, Pauses = pauses,
            CutPauseIds = state.CutPauseIds.Select(RemapPause).ToHashSet(StringComparer.Ordinal),
            KeptPauseIds = state.KeptPauseIds.Select(RemapPause).ToHashSet(StringComparer.Ordinal) };
    }
}
