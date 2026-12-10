using System.Text.Json;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;

namespace VoxClip.App.ViewModels;

internal sealed record AgentProposalChange(AgentTurn Turn, AgentChange Change)
{
    internal string Agent => Turn.Connector is "codex" or "openai" ? "Codex" : "Claude";
    internal bool Undone => Change.State == AgentChangeState.Undone;
    internal string Hint => $"{Change.Label}, {(Undone ? "undone" : "pending")}, from {Agent}";
    private (Project Proposed, Project? Earlier) Placements(Project current)
    {
        var removed = Change.Patch.Any(patch => patch.AfterMissing == true && patch.Path.EndsWith(']') ||
            patch.Before.ValueKind == JsonValueKind.Array && (patch.Path.EndsWith("/parts", StringComparison.Ordinal) || patch.Path.EndsWith("/segments", StringComparison.Ordinal)));
        try
        {
            if (Undone) return (AgentTurns.Redo(current, Turn.Id, Change.Id), removed ? current : null);
            if (removed) return (current, AgentTurns.Undo(current, AgentTurns.PlanUndo(current, Turn.Id, Change.Id), confirmed: true));
        }
        catch (AgentTurnException) { }
        return (current, null);
    }

    private static string Escape(string id) => id.Replace("~", "~0").Replace("/", "~1").Replace("[", "~2").Replace("]", "~3");
    private static string Member(string path, string id) => $"{path}[id={Escape(id)}]";
    private IEnumerable<string> ChangedIds(string path)
    {
        static IEnumerable<string> Ids(JsonElement value) => value.ValueKind == JsonValueKind.Array ? value.EnumerateArray().Select(id => id.GetString()!) : [];
        foreach (var patch in Change.Patch.Where(patch => patch.Path == path))
        {
            var changed = Ids(patch.Before).ToHashSet(); changed.SymmetricExceptWith(Ids(patch.After));
            foreach (var id in changed) yield return id;
        }
    }

    private IEnumerable<string> ChangedWords()
    {
        const string corrections = "/edits/corrections/";
        return ChangedIds("/edits/cutWordIds").Concat(Change.Patch.Where(patch => patch.Path.StartsWith(corrections, StringComparison.Ordinal))
            .Select(patch => patch.Path[corrections.Length..].Replace("~3", "]").Replace("~2", "[").Replace("~1", "/").Replace("~0", "~")));
    }

    internal IEnumerable<double> SpeechSources(EditState? state)
    {
        if (state is null) return [];
        var words = ChangedWords().ToHashSet();
        var pauses = ChangedIds("/edits/cutPauseIds").ToHashSet();
        return state.Transcript.Words.Where(word => words.Contains(word.Id)).Select(word => word.Start)
            .Concat(state.Pauses.Where(pause => pauses.Contains(pause.Id)).Select(pause => pause.Start));
    }

    internal double? FirstSpeechSource(EditState? state) => SpeechSources(state).Select(source => (double?)source).Min();

    internal double CutSeconds(EditState? state)
    {
        if (state is null) return 0;
        var cuts = ChangedIds("/edits/cutWordIds").ToHashSet(StringComparer.Ordinal);
        return state.Transcript.Words.Where(word => cuts.Contains(word.Id)).Sum(word => word.End - word.Start);
    }
    private static bool Within(string path, string root) => path == root || path.StartsWith(root + "/", StringComparison.Ordinal) || path.StartsWith(root + "[", StringComparison.Ordinal);
    private bool Touches(string path, string? id = null) => Change.Patch.Any(patch => patch.Path == path || Within(patch.Path, id is null ? path : Member(path, id)));
    private bool Part(string clip, string part)
    {
        var root = Member("/edits/clips", clip);
        return Change.Patch.Any(patch => patch.Path == "/edits/clips" || patch.Path == root || patch.Path == root + "/parts/@order") || Touches(root + "/parts", part);
    }

    private bool Control(string clip, string key)
    {
        static JsonElement? Field(JsonElement value, string key) => value.ValueKind == JsonValueKind.Object && value.TryGetProperty(key, out var field) ? field : null;
        var root = Member("/clipControls", clip);
        return Change.Patch.Any(patch => Within(patch.Path, root + "/" + key) || patch.Path == root &&
            (Field(patch.Before, key), Field(patch.After, key)) switch { (null, null) => false, ({ } old, { } next) => !JsonElement.DeepEquals(old, next), _ => true });
    }

    private bool Look(string clip) => Control(clip, "look") || Control(clip, "colorGrade") || Control(clip, "colorAdjustments");
    internal string? Scope(Project display) => display.Edits.Clips.FirstOrDefault(clip => Touches("/edits/clips", clip.Id) || Look(clip.Id) || Control(clip.Id, "captions") ||
        display.Music.Any(track => track.ClipId == clip.Id && Touches("/music", track.Id)) ||
        display.MotionCues.Any(cue => cue.ClipID == clip.Id && Touches("/motionCues", cue.Id)) ||
        ClipEffects.Rendered(display, clip.Id).Any(effect => Touches("/clipEffects", effect.Id)))?.Id;

    private bool Matches(Project display, string? scope, TimelineItemId item) => item.Type switch
    {
        TimelineItemType.Clip => Touches("/edits/clips", item.Value),
        TimelineItemType.Part => scope is not null && Part(scope, item.Value),
        TimelineItemType.Effect => Touches("/clipEffects", item.Value),
        TimelineItemType.Motion => Touches("/motionCues", item.Value),
        TimelineItemType.Voice => Touches("/voiceLab/segments", item.Value),
        TimelineItemType.Footage => Touches("/media/footage", item.Value),
        TimelineItemType.Music => display.Music.FirstOrDefault(track => track.ClipId == scope) is { } track && Music(track.Id, item.Value),
        _ => false,
    };

    private bool Music(string track, string segment)
    {
        var path = Member("/music", track) + "/segments";
        return Change.Patch.All(patch => patch.Path.StartsWith(path + "[", StringComparison.Ordinal) || patch.Path == path + "/@order")
            ? Touches(path, segment) : Touches("/music", track);
    }

    internal (string? Scope, ProposalGhost? Ghost) Focus(Project current)
    {
        var (proposed, earlier) = Placements(current);
        var target = Scope(proposed) ?? (earlier is null ? null : Scope(earlier));
        var scope = current.Edits.Clips.Any(clip => clip.Id == target) ? target : target is null ? current.Edits.ActiveClipId : null;
        ProposalGhost? At(string? id)
        {
            var plan = RenderCallerInputs.PlacementPlan(current, id);
            var layout = TimelineItems.Layout(current, plan, id, TimelineAxis.Edited);
            return ProjectGhosts(current, proposed, earlier, id, TimelineAxis.Edited, plan, layout).FirstOrDefault();
        }
        var ghost = At(scope);
        if (scope is not null && (ghost is null || ghost is { Historical: true, Item.Type: TimelineItemType.Part }) && At(null) is { } full) return (null, full);
        return (scope, ghost);
    }

    internal IEnumerable<ProposalGhost> Ghosts(Project current, string? scope, TimelineAxis axis, EditPlan plan, TimelineItemLayout layout)
    {
        var (proposed, earlier) = Placements(current);
        return ProjectGhosts(current, proposed, earlier, scope, axis, plan, layout);
    }

    private IEnumerable<ProposalGhost> ProjectGhosts(Project current, Project proposed, Project? earlier, string? scope, TimelineAxis axis, EditPlan plan, TimelineItemLayout layout)
    {
        IEnumerable<ProposalGhost> For(Project display, Project? afterRemoval = null)
        {
            if (ReferenceEquals(current, display)) return Marks(display, scope, axis, plan, layout, afterRemoval);
            if (scope is not null && !display.Edits.Clips.Any(clip => clip.Id == scope)) return [];
            var previousPlan = RenderCallerInputs.PlacementPlan(display, scope);
            return Marks(display, scope, axis, previousPlan, TimelineItems.Layout(display, previousPlan, scope, axis), afterRemoval);
        }
        var proposedMarks = For(proposed);
        if (earlier is null) return proposedMarks;
        var live = proposedMarks.ToArray();
        var keys = live.Select(mark => (mark.Lane, mark.Item)).ToHashSet();
        return For(earlier, proposed).Where(mark => !keys.Contains((mark.Lane, mark.Item))).Select(mark => mark with { Historical = true }).Concat(live);
    }

    private IEnumerable<ProposalGhost> Marks(Project display, string? scope, TimelineAxis axis, EditPlan plan, TimelineItemLayout layout, Project? afterRemoval)
    {
        bool BecameContiguousClip(string? clipId, ClipPart? part) => part is not null &&
            afterRemoval?.Edits.Clips.FirstOrDefault(clip => clip.Id == clipId) is { Parts: null } survivor &&
            survivor.StartWordId == part.StartWordId && survivor.EndWordId == part.EndWordId;
        var oldParts = afterRemoval is null ? null : display.Edits.Clips.FirstOrDefault(clip => clip.Id == scope)?.Parts;
        foreach (var item in layout.Items.Where(item => Matches(display, scope, item.Id)))
        {
            if (item.Id.Type == TimelineItemType.Part && BecameContiguousClip(scope, oldParts?.FirstOrDefault(part => part.Id == item.Id.Value))) continue;
            foreach (var range in item.AxisIntervals)
                yield return new(this, item.Lane, item.Row, range, item.SourceAnchor, item.Id);
        }

        if (scope is null && (Touches("/edits/clips") || Touches("/clipControls")))
        {
            var words = ProjectClock.Build(display).Words.ToDictionary(word => word.Id);
            var mapping = new VoxClip.Core.Domain.VoiceLab.RenderTimeline.Legacy(plan);
            foreach (var clip in display.Edits.Clips)
                foreach (var part in clip.PlayParts)
                {
                    if (!words.TryGetValue(part.StartWordId, out var first) || !words.TryGetValue(part.EndWordId, out var last)) continue;
                    var span = axis == TimelineAxis.Source ? new TimeRange(first.Start, last.End) : new(mapping.MapTime(first.Start), mapping.MapEndTime(last.End));
                    if (Touches("/edits/clips", clip.Id) && (clip.Parts is null || Part(clip.Id, part.Id) && !BecameContiguousClip(clip.Id, part))) yield return new(this, TimelineLane.V1, 0, span, first.Start,
                        clip.Parts is null ? new(TimelineItemType.Clip, clip.Id) : new(TimelineItemType.Part, part.Id));
                    if (Look(clip.Id)) yield return new(this, TimelineLane.FX, 0, span, first.Start);
                }
        }
        var captions = Touches("/captions") || Touches("/captionTranslations") || scope is not null && Control(scope, "captions");
        if (!captions && (scope is null || !Look(scope))) yield break;
        var full = new TimeRange(0, plan.Duration);
        var source = new TimeRange(plan.SourceTime(0), plan.SourceTime(plan.Duration));
        var ranges = axis == TimelineAxis.Edited ? new[] { full } : scope is null ? [source] : layout.Items
            .Where(item => item.Lane == TimelineLane.V1).SelectMany(item => item.AxisIntervals).ToArray();
        foreach (var range in ranges)
        {
            var anchor = axis == TimelineAxis.Edited ? plan.SourceTime(range.Start) : range.Start;
            if (captions) yield return new(this, TimelineLane.CC, 0, range, anchor);
            if (scope is not null && Look(scope)) yield return new(this, TimelineLane.FX, 0, range, anchor);
        }
    }

    internal static IReadOnlyDictionary<string, ProposalWord> Words(Project project)
    {
        var marks = new Dictionary<string, ProposalWord>();
        var changes = Pending(project).Reverse().Where(entry => !entry.Undone).ToArray();
        if (changes.Length == 0) return marks;
        var words = ProjectClock.Build(project).Words;
        var indices = words.Select((word, index) => (word.Id, index)).ToDictionary(pair => pair.Id, pair => pair.index);
        foreach (var entry in changes)
        {
            void Mark(string id, int? part = null)
            {
                if (!marks.TryGetValue(id, out var mark)) marks[id] = mark = new(entry.Agent, []);
                if (part is { } number && !mark.Parts.Contains(number)) mark.Parts.Add(number);
            }
            void Span(string first, string last)
            {
                if (indices.TryGetValue(first, out var start) && indices.TryGetValue(last, out var end))
                    for (int index = start; index <= end; index++) Mark(words[index].Id);
            }
            foreach (var id in entry.ChangedWords()) Mark(id);
            foreach (var clip in project.Edits.Clips.Where(clip => entry.Touches("/edits/clips", clip.Id)))
                foreach (var (part, position) in (clip.Parts ?? []).Select((part, index) => (part, index + 1)).Where(pair => entry.Part(clip.Id, pair.part.Id)))
                {
                    Span(part.StartWordId, part.EndWordId);
                    if (project.Edits.ActiveClipId is null || project.Edits.ActiveClipId == clip.Id) Mark(part.StartWordId, position);
                }
            foreach (var segment in project.VoiceLab.Segments.Where(segment => segment.Enabled && entry.Touches("/voiceLab/segments", segment.Id)))
                Span(segment.Replace.FirstWordId, segment.Replace.LastWordId);
        }
        return marks;
    }

    internal static IEnumerable<AgentProposalChange> Pending(Project project) => (project.AgentThread?.Turns ?? [])
        .Where(turn => turn.IsPending).SelectMany(turn => turn.Changes.Where(change => !turn.IsIndividuallyKept(change))
            .Select(change => new AgentProposalChange(turn, change)));
}

internal sealed record ProposalGhost(AgentProposalChange Entry, TimelineLane Lane, int Row, TimeRange Range, double Source, TimelineItemId? Item = null, bool Historical = false)
{
    internal static double SeekTime(ProposalGhost? ghost, double source, RenderTimeline timeline, bool play)
    {
        var anchor = ghost is { Historical: false, Entry.Undone: false } && timeline is RenderTimeline.Legacy ? ghost.Range.Start : timeline.MapTime(source);
        return Math.Clamp(anchor - (play ? 1.25 : 0), 0, timeline.Duration);
    }
}
internal sealed record ProposalWord(string Agent, List<int> Parts);
