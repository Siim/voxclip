using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Project;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Services.LLM;

internal static class AgentAimBounds
{
    internal sealed record Range(HashSet<string> WordIds, Dictionary<string, (double Start, double End)> Pauses, string Caption, JsonNode Context);

    internal static Range? ResolveRange(AgentAim? aim, ClipProject project)
    {
        if (aim?.Kind != AgentAimKind.Range || aim.Start is not { } start || aim.End is not { } end) return null;
        var timeline = AgentAimContext.Timeline(project, aim.ClipId);
        var lower = Math.Clamp(start, 0, timeline?.Duration ?? 0);
        var upper = Math.Clamp(end, lower, timeline?.Duration ?? 0);
        var wordIds = new HashSet<string>(StringComparer.Ordinal);
        var pauses = new Dictionary<string, (double, double)>(StringComparer.Ordinal);
        if (timeline is not null && aim.Normalized(timeline.Duration, project.Media.Source.Video?.FrameRate ?? 30, timeline.SampleRate) is not null)
        {
            bool Contains(double startTime, double endTime)
            {
                var first = timeline.MapTime(startTime);
                var last = timeline.MapEndTime(endTime);
                return last > first && first >= lower && last <= upper;
            }
            var clock = ProjectClock.Build(project);
            foreach (var word in clock.Words)
                if (Contains(word.Start, word.End)) wordIds.Add(word.Id);
            foreach (var pause in clock.Pauses(project.Edits.PauseThresholdSeconds))
                if (Contains(pause.Start, pause.End)) pauses[pause.Id] = (pause.Start, pause.End);
        }
        return new(wordIds, pauses, AgentAim.Span(lower, upper), AgentAimContext.Build(aim, project));
    }

    internal const string ChangeRefusal = "Outside what the creator pointed at (this change). Change only inside it, or ask.";

    internal static void Require(AgentAim? aim, Range? range, ClipProject project, JsonElement arguments, string? revision, bool appliesStyleKit)
    {
        if (aim?.Kind == AgentAimKind.Change)
        {
            var change = project.AgentThread?.Turns.FirstOrDefault(turn => turn.Id == aim.TurnId)?.Changes.FirstOrDefault(row => row.Id == aim.ChangeId);
            var clipIds = (change?.Patch ?? []).Select(patch => AgentPatchPath.Tokens(patch.Path)).Select(tokens => tokens switch
            {
                [{ Name: "edits" }, { Name: "clips" }, { Member: true } clip, ..] => clip.Name,
                [{ Name: "clipControls" }, { Member: true } clip, ..] => clip.Name,
                _ => null,
            }).OfType<string>().Distinct(StringComparer.Ordinal).ToArray();
            var target = change?.ClipId ?? (clipIds.Length == 1 ? clipIds[0] : project.Edits.Clips.Count == 1 ? project.Edits.Clips[0].Id : null);
            var timelines = arguments.TryGetProperty("timelines", out var batch) ? batch.EnumerateArray().ToArray() : [arguments];
            if (appliesStyleKit || target is null || timelines.Length != 1 || !timelines[0].TryGetProperty("clipId", out var id) ||
                id.ValueKind != JsonValueKind.String || id.GetString() != target) throw new HarnessException(ChangeRefusal);
            return;
        }
        if (aim?.Kind is not (AgentAimKind.Range or AgentAimKind.Words)) return;
        var proposals = arguments.TryGetProperty("timelines", out var series) ? series.EnumerateArray().ToArray() : [arguments];
        var clock = ProjectClock.Build(project);
        var words = clock.Words;
        var selected = aim.WordIds?.ToHashSet(StringComparer.Ordinal);
        var allowedPauses = range is null ? null : clock.Pauses(project.Edits.PauseThresholdSeconds)
            .Where(pause => range.Pauses.TryGetValue(pause.Id, out var span) && span == (pause.Start, pause.End))
            .ToDictionary(pause => pause.AfterIndex);
        foreach (var proposal in proposals)
        {
            var target = proposal.TryGetProperty("clipId", out var id) && id.ValueKind == JsonValueKind.String ? id.GetString() : null;
            var timeline = AgentAimContext.Timeline(project, aim.Kind == AgentAimKind.Range ? aim.ClipId : target);
            var allowed = new HashSet<int>();
            var caption = range?.Caption ?? "these words";
            if (range is not null && timeline is not null)
                for (var index = 0; index < words.Count; index++)
                {
                    var word = words[index];
                    if (range.WordIds.Contains(word.Id) && timeline.MapEndTime(word.End) > timeline.MapTime(word.Start)) allowed.Add(index);
                }
            if (aim.Kind == AgentAimKind.Words && selected is not null && timeline is not null)
            {
                for (var index = 0; index < words.Count; index++)
                {
                    var word = words[index];
                    if (selected.Contains(word.Id) && clock.RegionOf(word.Id)?.Key == aim.RecordingKey &&
                        timeline.MapEndTime(word.End) > timeline.MapTime(word.Start)) allowed.Add(index);
                }
                if (allowed.Count > 0) caption = AgentAim.Span(timeline.MapTime(words[allowed.Min()].Start), timeline.MapEndTime(words[allowed.Max()].End));
            }
            if (appliesStyleKit || revision is not null || timeline is null || target is null || (aim.ClipId is not null && target != aim.ClipId) ||
                (allowed.Count == 0 && allowedPauses is not { Count: > 0 }) || !proposal.EnumerateObject().All(field => Fits(field, allowed, allowedPauses)))
                throw new HarnessException($"Outside what the creator pointed at ({caption}). Change only inside it, or ask.");
            if (allowedPauses is not null && proposal.TryGetProperty("pauseCuts", out var cuts) && cuts.GetArrayLength() > 0)
            {
                var targetTimeline = aim.ClipId is null ? AgentAimContext.Timeline(project, target) : null;
                foreach (var cut in cuts.EnumerateArray())
                {
                    if (Index(cut, "afterWord") is not { } after || !allowedPauses.TryGetValue(after, out var pause) ||
                        (allowed.Contains(after) && allowed.Contains(after + 1))) continue;
                    if (Shortened(pause, timeline) || (targetTimeline is not null && Shortened(pause, targetTimeline)))
                        throw new HarnessException("This pause is already tightened. Point at the words around it, or ask.");
                }
            }
        }
    }

    private static bool Shortened(Pause pause, RenderTimeline timeline)
    {
        var visible = timeline.MapEndTime(pause.End) - timeline.MapTime(pause.Start);
        return visible + 1 / timeline.SampleRate < pause.End - pause.Start;
    }

    private static bool Fits(JsonProperty property, HashSet<int> allowed, Dictionary<int, Pause>? allowedPauses)
    {
        if (property.Name is "clipId" or "reason") return true;
        if (property.Name is not ("cuts" or "pauseCuts" or "corrections" or "rewrites" or "effects") ||
            property.Value.ValueKind != JsonValueKind.Array) return false;
        foreach (var entry in property.Value.EnumerateArray())
        {
            var start = Index(entry, property.Name switch { "corrections" => "word", "pauseCuts" => "afterWord", _ => "startWord" });
            if (property.Name == "pauseCuts" && allowedPauses is not null)
            {
                if (start is not { } after || !allowedPauses.ContainsKey(after)) return false;
                continue;
            }
            var end = property.Name switch
            {
                "corrections" => start,
                "pauseCuts" => start is >= 0 and < int.MaxValue ? start + 1 : null,
                _ => Index(entry, "endWord")
            };
            if (start is not { } first || end is not { } last || first < 0 || last < first || (long)last - first + 1 > allowed.Count ||
                !Enumerable.Range(first, last - first + 1).All(allowed.Contains)) return false;
        }
        return true;
    }

    private static int? Index(JsonElement entry, string field) => entry.ValueKind == JsonValueKind.Object &&
        entry.TryGetProperty(field, out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetInt32(out var index) ? index : null;
}
