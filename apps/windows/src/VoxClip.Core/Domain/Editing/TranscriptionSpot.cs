using VoxClip.Core.Domain.Shared;
using TranscriptModel = VoxClip.Core.Domain.Transcript.Transcript;

namespace VoxClip.Core.Domain.Editing;

/// <summary>A padded source-time range for re-transcribing an unclear marker.</summary>
/// <param name="Id">The marker's word ID.</param>
/// <param name="Start">The padded start in seconds.</param>
/// <param name="End">The padded end in seconds.</param>
public sealed record TranscriptionSpot(string Id, double Start, double End)
{
    /// <summary>The recording containing the source-time range, when targeting a project.</summary>
    public string? SourceKey { get; init; }
    private (double Start, double End, string? Previous, string? Next) Marker { get; init; }
    private bool IsCut { get; init; }
    private double? CutEdge { get; init; }

    /// <summary>Determine whether a result still belongs to the same unclear stretch, surrounding words, and marker edits.</summary>
    public bool MatchesMarker(TranscriptionSpot other) => Id == other.Id && SourceKey == other.SourceKey && Marker == other.Marker
        && IsCut == other.IsCut && CutEdge == other.CutEdge;

    /// <summary>Find the unclear markers eligible for a targeted transcription request.</summary>
    public static IReadOnlyList<TranscriptionSpot> Targets(TranscriptModel transcript, IReadOnlySet<string>? ids = null) =>
        Targets(transcript, ids, null, "").ToArray();

    /// <summary>Find target ranges in their own recordings, identified by their project word IDs.</summary>
    public static IReadOnlyList<TranscriptionSpot> Targets(Project project, IReadOnlySet<string>? ids = null)
    {
        if (project.Transcript is not { } primary) return [];
        var cutWords = project.Edits.CutWordIds.ToHashSet(StringComparer.Ordinal);
        return Targets(primary, ids, project.Media.Source.ContentKey, "")
            .Concat((project.Media.SpokenSources ?? []).SelectMany(source => Targets(source.Transcript, ids, source.SourceKey, source.WordIdPrefix)))
            .Where(spot => !project.Edits.Corrections.ContainsKey(spot.Id))
            .Select(spot => spot with
            {
                IsCut = cutWords.Contains(spot.Id),
                CutEdge = project.Edits.CutEdges is { } edges && edges.TryGetValue(spot.Id, out var edge) ? edge : null,
            }).ToArray();
    }

    private static IEnumerable<TranscriptionSpot> Targets(TranscriptModel transcript, IReadOnlySet<string>? ids, string? sourceKey, string prefix) =>
        transcript.Words.Select((word, index) => (word, index))
            .Where(entry => entry.word.IsUnclearSpeech && (ids?.Contains(prefix + entry.word.Id) ?? true))
            .Select(entry => new TranscriptionSpot(prefix + entry.word.Id, Math.Max(0, entry.word.Start - 0.15), Math.Min(transcript.DurationSeconds, entry.word.End + 0.15))
            {
                SourceKey = sourceKey,
                Marker = (entry.word.Start, entry.word.End, entry.index > 0 ? transcript.Words[entry.index - 1].Id : null,
                    entry.index + 1 < transcript.Words.Count ? transcript.Words[entry.index + 1].Id : null),
            }).Where(spot => spot.End > spot.Start);

    internal static EditState Merge(EditState state, IReadOnlyDictionary<string, IReadOnlyList<TimedWord>> recovered)
    {
        var merge = new WordMerge(state, recovered);
        var words = merge.ReplaceWords(state.Transcript.Words, "");
        if (!merge.HasChanges) return state;
        var pauses = EditingAlgorithms.DetectPauses(words, state.PauseThresholdSeconds).Where(pause =>
        {
            if (state.ProjectClock is not { } clock) return true;
            return clock.RegionOf(merge.OriginalId(words[pause.AfterIndex].Id)) == clock.RegionOf(merge.OriginalId(words[pause.AfterIndex + 1].Id));
        }).ToArray();
        return merge.RemapEdits(state) with { Transcript = state.Transcript with { Words = words }, Pauses = pauses };
    }

    /// <summary>Merge source-local words and update the project-wide edit anchors in one snapshot.</summary>
    public static Project Merge(Project project, IReadOnlyDictionary<string, IReadOnlyList<TimedWord>> recovered)
    {
        if (recovered.Count == 0 || project.Transcript is not { } primary || EditingEngine.FromProject(project) is not { } state) return project;
        var merge = new WordMerge(state, recovered);
        var next = project with
        {
            Transcript = primary with { Words = merge.ReplaceWords(primary.Words, "") },
            Media = project.Media with { SpokenSources = project.Media.SpokenSources?.Select(source => source with
                { Transcript = source.Transcript with { Words = merge.ReplaceWords(source.Transcript.Words, source.WordIdPrefix) } }).ToArray() },
        };
        if (!merge.HasChanges) return project;
        var clock = ProjectClock.Build(next);
        return EditingEngine.ApplyToProject(next, merge.RemapEdits(state) with
        {
            Transcript = clock.Transcript!, ProjectClock = clock, Pauses = clock.Pauses(state.PauseThresholdSeconds),
        });
    }

    private sealed class WordMerge(EditState state, IReadOnlyDictionary<string, IReadOnlyList<TimedWord>> recovered)
    {
        private readonly HashSet<string> usedIds = state.Transcript.Words.Select(word => word.Id).ToHashSet(StringComparer.Ordinal);
        private readonly Dictionary<string, string> endIds = new(StringComparer.Ordinal);
        private readonly Dictionary<string, string> markerByWord = new(StringComparer.Ordinal);
        public bool HasChanges => endIds.Count > 0;
        public string OriginalId(string id) => markerByWord.GetValueOrDefault(id, id);

        public IReadOnlyList<TimedWord> ReplaceWords(IReadOnlyList<TimedWord> original, string prefix)
        {
            var words = new List<TimedWord>();
            var markers = original.Where(word => word.IsUnclearSpeech && !state.Corrections.ContainsKey(prefix + word.Id) && recovered.ContainsKey(prefix + word.Id)).ToArray();
            if (markers.Length == 0) return original;
            var owned = new Dictionary<string, List<TimedWord>>(StringComparer.Ordinal);
            foreach (var marker in markers)
            {
                foreach (var word in recovered[prefix + marker.Id])
                {
                    if (word.Kind != WordKind.Word || string.IsNullOrWhiteSpace(word.Text) || !double.IsFinite(word.Start) ||
                        !double.IsFinite(word.End) || word.Start >= word.End) continue;
                    var midpoint = word.Start / 2 + word.End / 2;
                    if (markers.FirstOrDefault(candidate => candidate.Start <= midpoint && midpoint < candidate.End) is not { } owner) continue;
                    if (!owned.TryGetValue(owner.Id, out var candidates)) owned.Add(owner.Id, candidates = []);
                    candidates.Add(word with { Start = Math.Max(word.Start, owner.Start), End = Math.Min(word.End, owner.End) });
                }
            }
            var recovering = markers.Where(marker => owned.ContainsKey(marker.Id)).ToArray();
            var nextMarkers = recovering.Zip(recovering.Skip(1)).ToDictionary(pair => pair.First.Id, pair => pair.Second, StringComparer.Ordinal);
            foreach (var marker in original)
            {
                if (!owned.TryGetValue(marker.Id, out var candidates))
                {
                    words.Add(marker);
                    continue;
                }
                var accepted = new List<TimedWord>();
                var nextMarker = nextMarkers.GetValueOrDefault(marker.Id);
                var cut = state.CutWordIds.Contains(prefix + marker.Id);
                var lastEnd = marker.Start;
                var suffix = 2;
                foreach (var word in candidates.OrderBy(word => word.Start))
                {
                    if (word.Start < lastEnd || word.Start >= word.End) continue;
                    lastEnd = word.End;
                    if (accepted.Count != 0 && nextMarker is not null && word.Start >= nextMarker.Start && word.End <= nextMarker.End)
                    {
                        owned[nextMarker.Id].Add(word);
                        continue;
                    }
                    var id = marker.Id;
                    if (accepted.Count != 0)
                    {
                        if (cut) accepted[^1] = accepted[^1] with { End = word.Start };
                        do
                        {
                            var ending = $"-spot-{suffix++}";
                            id = marker.Id[..Math.Min(marker.Id.Length, 64 - prefix.Length - ending.Length)] + ending;
                        } while (!usedIds.Add(prefix + id));
                        markerByWord.Add(prefix + id, prefix + marker.Id);
                    }
                    accepted.Add(word with { Id = id });
                }
                if (accepted.Count == 0)
                {
                    words.Add(marker);
                    continue;
                }
                accepted[0] = accepted[0] with { Start = marker.Start };
                accepted[^1] = accepted[^1] with { End = marker.End };
                endIds[prefix + marker.Id] = prefix + accepted[^1].Id;
                words.AddRange(accepted);
            }
            return words.OrderBy(word => word.Start).ToArray();
        }

        public EditState RemapEdits(EditState before)
        {
            var cut = before.CutWordIds.ToHashSet(StringComparer.Ordinal);
            foreach (var (word, marker) in markerByWord)
                if (before.CutWordIds.Contains(marker)) cut.Add(word);
            string RemapPause(string id)
            {
                const string prefix = "pause-after-";
                return id.StartsWith(prefix, StringComparison.Ordinal) && endIds.TryGetValue(id[prefix.Length..], out var end)
                    ? EditingAlgorithms.PauseId(end) : id;
            }
            var clips = before.Clips.Select(clip => clip with
            {
                EndWordId = endIds.GetValueOrDefault(clip.EndWordId, clip.EndWordId),
                Parts = clip.Parts?.Select(part => part with { EndWordId = endIds.GetValueOrDefault(part.EndWordId, part.EndWordId) }).ToArray(),
                PacingPauseCuts = clip.PacingPauseCuts?.ToDictionary(pair => RemapPause(pair.Key), pair => pair.Value, StringComparer.Ordinal),
            }).ToArray();
            return before with { CutWordIds = cut, Clips = clips,
                CutPauseIds = before.CutPauseIds.Select(RemapPause).ToHashSet(StringComparer.Ordinal),
                KeptPauseIds = before.KeptPauseIds.Select(RemapPause).ToHashSet(StringComparer.Ordinal) };
        }
    }
}
