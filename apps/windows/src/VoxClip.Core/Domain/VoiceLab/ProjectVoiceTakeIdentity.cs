using System.Text.Json;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;

namespace VoxClip.Core.Domain.VoiceLab;

/// <summary>What a Rewrite reads and what its paid voice work is made from (voice-lab.md "What counts as an edit"), twin of the
/// Mac <c>Project.rewriteInputs</c> and <c>Project.voiceTakeIdentity</c> and replayed from
/// shared/fixtures/voice-lab/voice-take-identity-cases.json. <see cref="RewriteInputs"/> keeps the transcript, the media apart from
/// its relative path, the pause settings and the Voice Lab segments, and scopes the clip, cuts, cut edges, pauses and corrections: a
/// selection reads its enclosing clip's placement context and both edge pauses. <see cref="Of"/> adds back the clean-audio choice,
/// which changes the source a take is fitted to. Save metadata (modified time, writer, relative path, title), the active tab,
/// music, captions, the clip style, motion cues, clip controls and effects, export, share, the AI results, the agent thread, the
/// Voice Lab asset and voice catalogs and VoxClip's own speaking-rate samples are in neither: takes never read them, and an agent
/// turn's changes count by what they change. The chosen voice and model are
/// checked beside the identity, by the caller.</summary>
public static class ProjectVoiceTakeIdentity
{
    private static readonly JsonElement EmptyObject = JsonDocument.Parse("{}").RootElement.Clone();

    /// <summary>The scope's inputs as a text proposal reads them; <paramref name="enclosingClipId"/> is a selection's clip.</summary>
    public static Project RewriteInputs(Project project, RewriteScope scope, string? enclosingClipId)
    {
        IReadOnlyList<TimedWord> words = project.Transcript?.Words ?? [];
        var positions = new Dictionary<string, int>(StringComparer.Ordinal);
        for (var index = 0; index < words.Count; index++) positions.TryAdd(words[index].Id, index);
        var clipId = scope.ClipId ?? enclosingClipId;
        var clip = clipId is null ? null : project.Edits.Clips.FirstOrDefault(range => range.Id == clipId);
        (int Lower, int Upper)? bounds = clip is not null && positions.TryGetValue(clip.StartWordId, out var start) &&
            positions.TryGetValue(clip.EndWordId, out var end) && start <= end ? (start, end) : null;
        int lower, upper;
        var edges = false;
        if (scope.ClipId is not null) (lower, upper) = bounds ?? (0, 0);
        else if (scope.First is int first && scope.Last is int last)
        {
            (lower, upper) = bounds is { } clipBounds ? (Math.Min(first, clipBounds.Lower), Math.Max(last, clipBounds.Upper)) : (first, last);
            edges = true;
        }
        else (lower, upper) = (0, Math.Max(0, words.Count - 1));
        var threshold = project.Edits.PauseThresholdSeconds;
        IReadOnlyList<Pause> pauses = double.IsFinite(threshold) && threshold > 0 ? EditingAlgorithms.DetectPauses(words, threshold) : [];
        var pausePositions = new Dictionary<string, int>(StringComparer.Ordinal);
        foreach (var pause in pauses) pausePositions.TryAdd(pause.Id, pause.AfterIndex);
        var pauseLower = edges ? Math.Max(0, lower - 1) : lower;
        var pauseUpper = edges ? upper : upper - 1;
        bool InScope(string id) => !positions.TryGetValue(id, out var at) || at >= lower && at <= upper;
        var corrections = new SortedDictionary<string, string>(StringComparer.Ordinal);
        foreach (var (id, text) in project.Edits.Corrections) if (InScope(id)) corrections[id] = text;
        // A cut edge (editing §5.10) sits between word i−1 and word i, so it counts when either is in scope.
        var cutEdges = new SortedDictionary<string, double>(StringComparer.Ordinal);
        foreach (var (id, edge) in project.Edits.CutEdges ?? new Dictionary<string, double>())
            if (!positions.TryGetValue(id, out var at) || at >= lower && at <= upper || at - 1 >= lower && at - 1 <= upper) cutEdges[id] = edge;
        return project with
        {
            SchemaVersion = 1,
            ModifiedAt = DateTimeOffset.MinValue,
            SavedBy = new("", "0.0.0", ""),
            Media = project.Media with { Source = project.Media.Source with { RelativePath = null } },
            Title = null,
            Extensions = null,
            ContextDemo = null,
            AgentThread = null,
            ClipStyle = null,
            StyleKit = null,
            MotionCues = [],
            Music = [],
            ClipEffects = [],
            ClipControls = [],
            CaptionTranslations = [],
            Edits = project.Edits with
            {
                ActiveClipId = null,
                Clips = clip is null ? [] : [new ClipRange(clip.Id, clip.StartWordId, clip.EndWordId, null, ClipOrigin.Manual, null, null, true)],
                CutWordIds = project.Edits.CutWordIds.Where(InScope).ToArray(),
                CutPauseIds = project.Edits.CutPauseIds.Where(id => !pausePositions.TryGetValue(id, out var at) || at >= pauseLower && at <= pauseUpper).ToArray(),
                Corrections = corrections,
                CutEdges = cutEdges.Count > 0 ? cutEdges : null,
            },
            Captions = new("", EmptyObject, null, new Dictionary<string, CaptionPosition>()),
            Export = new(ExportAspect.Source, ExportQuality.Standard, false, null),
            Share = new(new Dictionary<string, string>()),
            Ai = new([]),
            VoiceLab = project.VoiceLab with { Assets = null, SpeakingRateSamples = null, CleanAudio = null, Voices = null, VideoAssets = null },
        };
    }

    /// <summary>The projection used by checkpoints that stored the raw times of active cut edges.</summary>
    public static Project Of(Project project, RewriteScope scope, string? enclosingClipId)
    {
        var inputs = VoiceInputs(project, RewriteInputs(project, scope, enclosingClipId));
        var active = new SortedDictionary<string, double>(StringComparer.Ordinal);
        VoiceCutEdgePlan(project, inputs.Edits.CutEdges, scope, enclosingClipId, active);
        return inputs with { Edits = inputs.Edits with { CutEdges = active.Count > 0 ? active : null } };
    }

    private static Project VoiceInputs(Project project, Project inputs) => inputs with
    {
        VoiceLab = inputs.VoiceLab with { CleanAudio = project.VoiceLab.CleanAudio ?? new(VoiceLabCleanAudioMode.Off, null, null) },
    };

    private static MediaInterval[]? VoiceCutEdgePlan(Project project, IReadOnlyDictionary<string, double>? edges,
        RewriteScope scope, string? enclosingClipId, SortedDictionary<string, double>? rawActive = null)
    {
        if (edges is not { Count: > 0 }) return null;
        try
        {
            if (EditingEngine.FromProject(project) is not { } state) return null;
            var clipId = scope.ClipId ?? (scope.First is not null ? enclosingClipId : null);
            if (clipId is not null && !state.Clips.Any(clip => clip.Id == clipId)) return null;
            state = state with { ActiveClipId = clipId };
            var words = state.Transcript.Words;
            var duration = project.Media.Source.DurationSeconds;
            var rate = (double)(state.ProjectClock?.SampleRate ?? project.Media.Source.Audio?.SampleRate ?? 48000);
            var candidates = Enumerable.Range(1, Math.Max(0, words.Count - 1)).Where(index => edges.ContainsKey(words[index].Id) &&
                state.CutWordIds.Contains(words[index].Id) != state.CutWordIds.Contains(words[index - 1].Id)).ToArray();
            if (candidates.Length == 0) return null;

            IEnumerable<MediaInterval> Cuts(EditState snapshot)
            {
                var plan = EditingEngine.BuildPlan(snapshot, duration, rate);
                if (clipId is not null || scope.First is not int first || scope.Last is not int last) return plan.Cuts;
                if (first < 0 || last < first || last >= words.Count) return [];
                long Boundary(int index) => index == 0 ? 0 : index == words.Count ? plan.TotalSamples
                    : (long)EditingMath.Round((words[index - 1].End + words[index].Start) / 2 * plan.SampleRate);
                var lower = Boundary(first);
                var upper = Boundary(last + 1);
                return plan.Cuts.Select(cut => new MediaInterval(Math.Max(lower, cut.StartSample), Math.Min(upper, cut.EndSample)))
                    .Where(cut => cut.StartSample < cut.EndSample);
            }

            var baseline = Cuts(state).ToArray();
            var without = new Dictionary<string, double>(state.CutEdges, StringComparer.Ordinal);
            foreach (var index in candidates)
            {
                var id = words[index].Id;
                if (!without.Remove(id, out var edge)) continue;
                var active = !baseline.SequenceEqual(Cuts(state with { CutEdges = without }));
                without.Add(id, edge);
                if (!active) continue;
                if (rawActive is null) return baseline;
                rawActive.Add(id, edges[id]);
            }
            return null;
        }
        catch (Exception error) when (error is VoxClipException or ArgumentException) { return null; }
    }

    /// <summary>A normalized project's comparable form: two are the same inputs exactly when their keys are equal.</summary>
    public static string Key(Project normalized) => JsonSerializer.Serialize(normalized, ProjectJsonContext.Default.Project);

    /// <summary>What paid voice work uses: wording inputs, the clean-audio choice and the boundaries affected by cut edges.</summary>
    public static string IdentityKey(Project project, RewriteScope scope, string? enclosingClipId)
    {
        var inputs = VoiceInputs(project, RewriteInputs(project, scope, enclosingClipId));
        var plan = VoiceCutEdgePlan(project, inputs.Edits.CutEdges, scope, enclosingClipId);
        var key = Key(inputs with { Edits = inputs.Edits with { CutEdges = null } });
        return plan is null ? key : key + "\ncut-edge-plan/1\n" +
            string.Join(',', plan.Select(cut => FormattableString.Invariant($"{cut.StartSample}:{cut.EndSample}")));
    }
    /// <summary>The comparable form of <see cref="RewriteInputs"/>.</summary>
    public static string RewriteInputsKey(Project project, RewriteScope scope, string? enclosingClipId) => Key(RewriteInputs(project, scope, enclosingClipId));
}
