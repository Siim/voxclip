using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Services.LLM;

internal static class AgentAimContext
{
    internal static RenderTimeline? Timeline(ClipProject project, string? clipId) => AgentAim.Timeline(project, clipId);

    internal static JsonObject Build(AgentAim aim, ClipProject project)
    {
        var result = new JsonObject { ["kind"] = aim.Kind.ToString().ToLowerInvariant() };
        if (aim.ClipId is { } clipId) result["clipId"] = clipId;
        if (aim.Kind is AgentAimKind.Moment or AgentAimKind.Mark && aim.Seconds is { } seconds)
            result["seconds"] = Math.Clamp(seconds, 0, Timeline(project, aim.ClipId)?.Duration ?? 0);
        if (aim.Kind == AgentAimKind.Mark && aim.Shape is { } shape && shape.Region() is { } region)
        {
            result["shape"] = JsonSerializer.SerializeToNode(shape, AgentChatJsonContext.Default.FrameMark);
            result["region"] = new JsonObject { ["x"] = region.X, ["y"] = region.Y, ["width"] = region.Width, ["height"] = region.Height };
        }
        if (aim.Kind is AgentAimKind.Range or AgentAimKind.Words)
        {
            var clock = ProjectClock.Build(project);
            result["words"] = new JsonArray();
            if (aim.Kind == AgentAimKind.Range && aim.Start is { } start && aim.End is { } end && Timeline(project, aim.ClipId) is { } timeline)
            {
                start = Math.Clamp(start, 0, timeline.Duration);
                end = Math.Clamp(end, start, timeline.Duration);
                result["start"] = start;
                result["end"] = end;
                if (end > start) result["words"] = new JsonArray(clock.Words.Where(word =>
                    timeline.MapEndTime(word.End) > start && timeline.MapTime(word.Start) < end &&
                    timeline.MapEndTime(word.End) > timeline.MapTime(word.Start)).Select(word => (JsonNode)new JsonObject
                    {
                        ["id"] = word.Id, ["text"] = project.Edits.Corrections.GetValueOrDefault(word.Id, word.Text),
                        ["start"] = Math.Max(start, timeline.MapTime(word.Start)), ["end"] = Math.Min(end, timeline.MapEndTime(word.End))
                    }).ToArray());
            }
            if (aim.Kind == AgentAimKind.Words && aim.RecordingKey is { } key && aim.WordIds is { } ids)
            {
                var selected = ids.ToHashSet(StringComparer.Ordinal);
                result["recordingKey"] = key;
                result["words"] = new JsonArray(clock.Words.Where(word => selected.Contains(word.Id) && clock.RegionOf(word.Id)?.Key == key)
                    .Select(word => (JsonNode)new JsonObject
                    {
                        ["id"] = word.Id, ["text"] = project.Edits.Corrections.GetValueOrDefault(word.Id, word.Text),
                        ["start"] = word.Start, ["end"] = word.End
                    }).ToArray());
            }
        }
        if (aim.Kind == AgentAimKind.Change)
        {
            result["turnId"] = aim.TurnId;
            result["changeId"] = aim.ChangeId;
            var change = project.AgentThread?.Turns.FirstOrDefault(turn => turn.Id == aim.TurnId)?.Changes
                .FirstOrDefault(change => change.Id == aim.ChangeId);
            if (change is not null)
            {
                result["changes"] = new JsonArray(change.Patch.Select(edit => (JsonNode)new JsonObject
                {
                    ["path"] = edit.Path, ["before"] = JsonNode.Parse(edit.Before.GetRawText()), ["after"] = JsonNode.Parse(edit.After.GetRawText())
                }).ToArray());
                if (change.Alternates is { Count: > 1 } alternates)
                {
                    result["alternates"] = new JsonArray(alternates.Select(alt => (JsonNode)new JsonObject
                    {
                        ["id"] = alt.Id, ["label"] = alt.Label
                    }).ToArray());
                    if (change.ChosenAlternate is { } chosen) result["chosenAlternate"] = chosen;
                }
            }
        }
        return result;
    }
}
