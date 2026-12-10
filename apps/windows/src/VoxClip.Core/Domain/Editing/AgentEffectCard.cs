#pragma warning disable CS1591
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Domain.Editing;

public enum AgentEffectCardState { Preview, Kept, Undone, Changed, Removed }

public sealed record AgentEffectCard(string TurnId, string ChangeId, string Path, ClipEffect? Effect, MotionCue? Motion, AgentEffectCardState State)
{
    public sealed record LookDetail(string Id, int Amount, string ClipId, IReadOnlyList<TimeRange> Spans, IReadOnlyList<string> Paths);
    public LookDetail? CatalogueLook { get; private init; }
    public string? ClipId => Effect?.ClipId ?? Motion?.ClipID ?? CatalogueLook?.ClipId;
    public double Start => Effect?.Start ?? Motion?.SourceStart ?? CatalogueLook?.Spans.FirstOrDefault().Start ?? 0;
    public double End => Effect?.End ?? Motion?.SourceEnd ?? CatalogueLook?.Spans.LastOrDefault().End ?? 0;
    internal IReadOnlyList<string> PatchPaths => CatalogueLook?.Paths ?? [Path];
    public string? ActionReason => State switch
    {
        AgentEffectCardState.Changed => "This effect changed outside the chat.",
        AgentEffectCardState.Removed => "This effect was removed outside the chat.",
        AgentEffectCardState.Undone => "This effect was undone.",
        _ => null
    };
    public string Title => CatalogueLook is not null ? "Look" : Effect?.Kind switch
    {
        "blur" => "Blur", "pixelate" => "Pixelate", "title" or "lowerThird" => "Overlay text",
        "sticker" => "Emoji", "sound" => "Sound effect", "colourLook" => "Look", "motionTemplate" => "Motion template", _ => "Zoom"
    };

    public static AgentEffectCard[] ForTurn(AgentTurn turn, Project project) => turn.Changes
        .SelectMany(change => change.Patch.Select(patch => FromPatch(turn, change, patch, project)).OfType<AgentEffectCard>()
            .Concat(CatalogueCards(turn, change, project))).ToArray();

    public static AgentEffectCard? Actionable(Project project, AgentEffectCard card) =>
        project.AgentThread?.Turns.FirstOrDefault(turn => turn.Id == card.TurnId) is { } turn
            ? ForTurn(turn, project).FirstOrDefault(live => live.Path == card.Path && live.ActionReason is null)
            : null;

    private static AgentEffectCard? FromPatch(AgentTurn turn, AgentChange change, AgentPatch patch, Project project)
    {
        if (patch.BeforeMissing != true || AgentPatchPath.Tokens(patch.Path) is not
            [{ Member: false } root, { Member: true } member]) return null;
        var wire = root.Name == "clipEffects" ? project.ClipEffects.FirstOrDefault(item => item.GetProperty("id").GetString() == member.Name) : default;
        var motion = root.Name == "motionCues" ? project.MotionCues.FirstOrDefault(item => item.Id == member.Name) : null;
        var current = motion is null ? wire : JsonSerializer.SerializeToElement(motion, ProjectJsonContext.Default.MotionCue);
        var state = current.ValueKind == JsonValueKind.Undefined
            ? change.State == AgentChangeState.Undone ? AgentEffectCardState.Undone : AgentEffectCardState.Removed
            : change.State == AgentChangeState.Undone || !JsonElement.DeepEquals(current, patch.After) ? AgentEffectCardState.Changed
            : turn.WasKept == true || turn.State == AgentTurnState.Kept || turn.IsIndividuallyKept(patch) ? AgentEffectCardState.Kept
            : AgentEffectCardState.Preview;
        ClipEffect? effect = null;
        try
        {
            if (root.Name == "clipEffects") effect = ClipEffect.Parse(state == AgentEffectCardState.Changed || wire.ValueKind == JsonValueKind.Undefined ? patch.After : wire);
            if (root.Name == "motionCues") motion = state == AgentEffectCardState.Changed || motion is null ? patch.After.Deserialize(ProjectJsonContext.Default.MotionCue) : motion;
        }
        catch (Exception exception) when (exception is JsonException or KeyNotFoundException or InvalidOperationException) { return null; }
        if (motion is null && effect?.Kind is not ("blur" or "pixelate" or "title" or "lowerThird" or "sticker" or "sound" or "colourLook" or "motionTemplate")) return null;
        return new(turn.Id, change.Id, patch.Path, effect, motion, state);
    }

    private static IEnumerable<AgentEffectCard> CatalogueCards(AgentTurn turn, AgentChange change, Project project)
    {
        var groups = change.Patch.Select(patch => (ClipId: CatalogueLookClip(patch), Patch: patch))
            .Where(item => item.ClipId is not null).GroupBy(item => item.ClipId!, item => item.Patch)
            .OrderBy(group => group.Key, StringComparer.Ordinal).ToArray();
        if (groups.Length == 0) yield break;
        var live = new JsonObject { ["clipControls"] = new JsonArray(project.ClipControls
            .Select(control => JsonSerializer.SerializeToNode(control, ProjectJsonContext.Default.ProjectClipControls)).ToArray()) };
        foreach (var group in groups)
        {
            var patches = group.ToArray();
            var clip = project.Edits.Clips.FirstOrDefault(item => item.Id == group.Key);
            var before = (JsonObject)live.DeepClone();
            var matches = Apply(before, patches.Reverse(), reverse: true);
            var state = change.State == AgentChangeState.Undone ? AgentEffectCardState.Undone
                : clip is null ? AgentEffectCardState.Removed : !matches ? AgentEffectCardState.Changed
                : turn.WasKept == true || turn.State == AgentTurnState.Kept || patches.All(turn.IsIndividuallyKept)
                    ? AgentEffectCardState.Kept : AgentEffectCardState.Preview;
            var shown = (JsonObject)live.DeepClone();
            if (!matches) Apply(shown, patches, reverse: false, force: true);
            var wire = shown["clipControls"]?.AsArray().FirstOrDefault(item => item?["clipId"]?.GetValue<string>() == group.Key);
            var (id, amount) = CatalogueValues(wire);
            var spans = clip is null ? [] : StoryClips.Times(clip, ProjectClock.Build(project).Words);
            yield return new(turn.Id, change.Id, patches[0].Path, null, null, state)
            {
                CatalogueLook = new(id, amount, group.Key, spans, patches.Select(patch => patch.Path).ToArray())
            };
        }
    }

    internal static string? CatalogueLookClip(AgentPatch patch)
    {
        if (AgentPatchPath.Tokens(patch.Path) is not [{ Name: "clipControls", Member: false }, { Member: true } clip, .. var fields]) return null;
        if (fields.Length == 0)
            return CatalogueValues(Parse(patch.Before)) != CatalogueValues(Parse(patch.After)) ? clip.Name : null;
        return fields[0].Name is "look" or "colorAdjustments" or "colorGrade" &&
            (fields.Length < 2 || fields[1].Name != "fix") ? clip.Name : null;
    }

    private static JsonNode? Parse(JsonElement element) => element.ValueKind == JsonValueKind.Object ? JsonNode.Parse(element.GetRawText()) : null;

    private static (string Id, int Amount) CatalogueValues(JsonNode? wire) =>
        (wire?["colorGrade"]?["preset"]?.GetValue<string>() ?? wire?["look"]?.GetValue<string>() ?? "original",
            wire?["colorGrade"]?["amount"]?.GetValue<int>() ?? 100);

    private static bool Apply(JsonObject wire, IEnumerable<AgentPatch> patches, bool reverse, bool force = false)
    {
        try
        {
            foreach (var patch in patches) AgentPatchPath.Apply(patch, wire, reverse, force);
            return true;
        }
        catch (AgentTurnException) { return false; }
    }
}
