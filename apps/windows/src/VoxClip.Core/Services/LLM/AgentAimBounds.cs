using System.Text.Json;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.Project;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Services.LLM;

internal static class AgentAimBounds
{
    internal static void Require(AgentAim? aim, ClipProject project, JsonElement arguments, string? revision)
    {
        if (aim?.Kind is not (AgentAimKind.Range or AgentAimKind.Words)) return;
        var proposals = arguments.TryGetProperty("timelines", out var series) ? series.EnumerateArray().ToArray() : [arguments];
        var clock = ProjectClock.Build(project);
        var words = clock.Words;
        var selected = aim.WordIds?.ToHashSet(StringComparer.Ordinal);
        var caption = "these words";
        foreach (var proposal in proposals)
        {
            var target = proposal.TryGetProperty("clipId", out var id) && id.ValueKind == JsonValueKind.String ? id.GetString() : null;
            var timeline = AgentAimContext.Timeline(project, aim.Kind == AgentAimKind.Range ? aim.ClipId : target);
            var allowed = new HashSet<int>();
            if (aim.Kind == AgentAimKind.Range && aim.Start is { } start && aim.End is { } end)
            {
                var lower = Math.Clamp(start, 0, timeline?.Duration ?? 0);
                var upper = Math.Clamp(end, lower, timeline?.Duration ?? 0);
                caption = AgentAim.Span(lower, upper);
                if (timeline is not null && aim.Normalized(timeline.Duration, project.Media.Source.Video?.FrameRate ?? 30, timeline.SampleRate) is not null)
                    for (var index = 0; index < words.Count; index++)
                    {
                        var word = words[index];
                        var first = timeline.MapTime(word.Start);
                        var last = timeline.MapEndTime(word.End);
                        if (last > first && first >= lower && last <= upper) allowed.Add(index);
                    }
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
            if (revision is not null || timeline is null || target is null || (aim.ClipId is not null && target != aim.ClipId) ||
                allowed.Count == 0 || !proposal.EnumerateObject().All(field => Fits(field, allowed)))
                throw new HarnessException($"Outside what the creator pointed at ({caption}). Change only inside it, or ask.");
        }
    }

    private static bool Fits(JsonProperty property, HashSet<int> allowed)
    {
        if (property.Name is "clipId" or "reason") return true;
        if (property.Name is not ("cuts" or "pauseCuts" or "corrections" or "rewrites" or "effects") ||
            property.Value.ValueKind != JsonValueKind.Array) return false;
        foreach (var entry in property.Value.EnumerateArray())
        {
            var start = Index(entry, property.Name switch { "corrections" => "word", "pauseCuts" => "afterWord", _ => "startWord" });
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
