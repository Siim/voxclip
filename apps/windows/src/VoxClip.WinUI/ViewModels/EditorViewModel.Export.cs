using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

public sealed partial class EditorViewModel
{
    private const string KeepAllForExportUndoName = "Keep All";
    private (ProjectMedia Media, IReadOnlySet<MediaReference> Resolved)? pendingExportFootage;
    internal sealed record ExportBlocker(string Reason, string? Fix, string Rule, string? ClipId = null,
        string? MediaKey = null, IReadOnlyList<ExportAspect>? Aspects = null);

    internal string? PendingExportLine => project.AgentThread?.Turns.Count(turn => turn.IsPending) switch
    {
        null or 0 => null,
        1 => "Keeps the pending turn, then exports what you hear.",
        int count => $"Keeps the {count} pending turns, then exports what you hear.",
    };

    internal string? PendingExportPublishReason => PendingExportLine is null ? null : Chat?.PublishReason("export");

    internal string? PendingExportTitle(IReadOnlyList<ExportAspect> aspects) => PendingExportLine is null ? null :
        "Keep All and Export · " + string.Join(" + ", aspects.Select(aspect => aspect == ExportAspect.Source ? "Original" : ShapeName(aspect)));

    internal async Task<bool> TryStartVideoExportAsync(IReadOnlyList<ExportTarget> targets, IReadOnlyList<ExportAspect> aspects,
        Func<Task> start, CaptionStyleLibrary? styles = null, bool primaryMissing = false)
    {
        if (targets.Count == 0 || Busy || IsLeaving || IsReadOnly) return false;
        if (PendingExportLine is not null)
        {
            if (PendingExportPublishReason is not null || VideoExportBlockers(targets, aspects, styles, primaryMissing).Count != 0) return false;
            // Keeping the turns is a chat decision: the chat's passing line from before it goes (#114 I5). Running rows stay
            // whole (#112).
            var kept = AgentTurns.KeepAll(project, pinned: AgentChatPinnedTurns);
            bool Keep() => ReplaceProject(kept, KeepAllForExportUndoName, allowsUntranscribed: true);
            if (!(Chat is { } chat ? chat.Decide(Keep) : Keep())) return false;
        }
        await start();
        return true;
    }

    internal IReadOnlyList<ExportBlocker> VideoExportBlockers(IReadOnlyList<ExportTarget> targets, IReadOnlyList<ExportAspect> aspects,
        CaptionStyleLibrary? styles = null, bool primaryMissing = false)
    {
        if (PendingExportLine is null) return [];
        // Keeping the pending turns is the chat's decision, so it waits while a turn can publish (#138).
        if (Chat?.PublishReason("export") is { } publishReason)
            return [new ExportBlocker(publishReason, null, "chat_running")];
        var clock = ProjectClock.Build(project);
        var words = clock.Words.ToDictionary(word => word.Id);
        var sources = new[] { project.Media.Source }.Concat(project.Media.AdditionalSources ?? []);
        var result = new List<ExportBlocker>();
        HashSet<string>? fullTakeRecordings = null;
        if (TimelineCheck.PendingConflict(project) is { } conflict)
            result.Add(new($"{conflict.Text} Close Export. Undo the later edit, then export again.", null, conflict.Rule));
        foreach (var target in targets)
        {
            var clipId = (target as ExportTarget.Clip)?.Id;
            var clip = project.Edits.Clips.FirstOrDefault(clip => clip.Id == clipId);
            IReadOnlyList<ClipPart> parts = clip is null ? [] : clip.Parts ?? [new(clip.Id, clip.StartWordId, clip.EndWordId)];
            var footageBySource = (project.Media.Footage ?? []).Where(item => item.ClipId == clipId).ToLookup(item => item.Footage.SourceKey);
            var missingKeys = new HashSet<string>();
            foreach (var source in sources)
            {
                var key = source.ContentKey;
                var region = clock.Regions.FirstOrDefault(region => region.Key == key);
                var recordingMissing = (source == project.Media.Source && primaryMissing) ||
                    (recordingMedia?.TryGetValue(source, out var resolution) == true && resolution is { Path: null, Changed: false });
                var footage = footageBySource[source.FootageKey];
                var footageMissing = footage.Any() && (pendingExportFootage is not { } checkedFootage ||
                    checkedFootage.Media != project.Media || !checkedFootage.Resolved.Contains(source));
                var affected = parts.Select((part, index) => (part, Index: index + 1)).Where(entry =>
                    (recordingMissing && (clock.RegionOf(entry.part.StartWordId)?.Key == key || clock.RegionOf(entry.part.EndWordId)?.Key == key)) ||
                    (footageMissing && words.TryGetValue(entry.part.StartWordId, out var start) && words.TryGetValue(entry.part.EndWordId, out var end) &&
                     footage.Any(item => item.Start < end.End && item.End > start.Start))).Select(entry => entry.Index).ToArray();
                var usesMissingRecording = recordingMissing && (clipId is null
                    ? (fullTakeRecordings ??= FullTakeRecordingKeys(clock)).Contains(key) : affected.Length > 0);
                if (!usesMissingRecording && !footageMissing) continue;
                missingKeys.Add(key);
                var name = region?.Label ?? ProjectClock.Label(source);
                var numbers = affected.Length == 0 ? Enumerable.Range(1, Math.Max(1, parts.Count)).ToArray() : affected;
                var whereUsed = numbers.Length == 1 ? $"part {numbers[0]}" : $"parts {string.Join(", ", numbers.SkipLast(1))} and {numbers[^1]}";
                var blocker = new ExportBlocker($"{name} is missing. Locate it to export {whereUsed}. Your edits are all here.", $"Locate {name}…", "locate", MediaKey: key);
                if (!result.Contains(blocker)) result.Add(blocker);
            }
            if (clipId is null) continue;
            var captions = ClipCaptionStyles.Settings(project, clipId);
            var lines = TimelineCheck.Run(project, clipId, new(aspects.Select(ShapeName).ToArray(), frame => styles?.Resolve(captions, frame), missingKeys));
            foreach (var line in lines.Where(line => line.Severity == "blocker"))
            {
                if (line.Rule == "pending_conflict") continue;
                if (missingKeys.Count > 0 && line.Rule is "missing_recording" or "missing_footage") continue;
                var shapes = aspects.Where(aspect => line.Text.Contains($"into the {ShapeName(aspect)} ", StringComparison.Ordinal)).ToArray();
                result.Add(new(line.Text, line.Fix, line.Rule, clipId, Aspects: shapes));
            }
        }
        return result;
    }

    private HashSet<string> FullTakeRecordingKeys(ProjectClock clock)
    {
        try
        {
            var plan = ExportRenderInput.Plan(ExportRenderInput.Media(project), state is { } edit ? edit with { ActiveClipId = null } : null);
            return plan.Kept.Select(span => clock.RegionAt(span.StartSample)?.Key).OfType<string>().ToHashSet(StringComparer.Ordinal);
        }
        catch (VoxClipException) { return clock.Regions.Select(region => region.Key).ToHashSet(StringComparer.Ordinal); }
    }

    internal bool FixVideoExportBlocker(ExportBlocker blocker)
    {
        if (Busy || PendingExportLine is null || PendingExportPublishReason is not null || blocker.Fix is null) return false;
        if (blocker.Rule == "caption_band" && blocker.Aspects is { Count: > 0 } shapes)
        {
            var captions = project.Captions;
            foreach (var aspect in shapes)
                captions = CaptionFineTune.Position(project with { Captions = captions, Export = project.Export with { Aspect = aspect } }, 1);
            return ReplaceProject(project with { Captions = captions }, blocker.Fix);
        }
        if (blocker.Rule != "title_band") return false;
        var ids = ClipEffects.Rendered(project, blocker.ClipId).Where(effect => effect.Kind == "title").Select(effect => effect.Id).ToHashSet();
        var edits = project.ClipEffects.Where(effect => ids.Contains(effect.GetProperty("id").GetString()!)).Select(effect =>
        {
            var next = JsonNode.Parse(effect.GetRawText())!.AsObject();
            next["position"] = "center";
            return JsonSerializer.SerializeToElement(next);
        }).ToArray();
        return ReplaceProject(ClipEffects.Adding(edits, project), blocker.Fix);
    }
}
