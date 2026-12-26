using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;

namespace VoxClip.Core.Domain.Editing;

/// <summary>Local context for one recorded edit, with text changes marked for review.</summary>
/// <param name="Before">Earlier text and values.</param>
/// <param name="After">Current text and values.</param>
/// <param name="SourceSpan">Source time affected by the change, when available.</param>
public sealed record AgentChangeContext(IReadOnlyList<AgentChangeContext.Segment> Before,
    IReadOnlyList<AgentChangeContext.Segment> After, (double Start, double End)? SourceSpan)
{
    /// <summary>Find the affected span with context on the installed playback clock.</summary>
    /// <summary>The span Before/After plays. <paramref name="project"/> is the version on <paramref name="timeline"/>;
    /// <paramref name="before"/> is the project before the change (its checkpoint), where an item the change deleted still has its place.</summary>
    public static (double Start, double End) PreviewSpan(AgentChange change, Project project, RenderTimeline timeline, string? clipId,
        Project? before = null)
    {
        (double, double) Padded(double first, double last) =>
            (Math.Max(0, Math.Min(first, last) - PreviewPadding), Math.Min(timeline.Duration, Math.Max(first, last) + PreviewPadding));
        if ((Build(change, project).SourceSpan ?? (before is null ? null : Build(change, before).SourceSpan)) is { } span)
            return Padded(timeline.MapTime(span.Start), timeline.MapTime(span.End));
        var seams = timeline switch
        {
            RenderTimeline.Legacy legacy => legacy.Plan.PartSeams,
            RenderTimeline.VoiceLab voice => voice.Plan.PartSeams,
            _ => [],
        };
        var patches = change.Patch.Select(patch => (Patch: patch, Tokens: AgentPatchPath.Tokens(patch.Path))).Where(item => item.Tokens is not null).ToArray();
        foreach (var (patch, tokens) in patches)
        {
            if (clipId is null || tokens is not [{ Name: "edits" }, { Name: "clips" }, { Member: true } clip, { Name: "parts" }, { Name: "@order" }] ||
                clip.Name != clipId || patch.Before.ValueKind != JsonValueKind.Array || patch.After.ValueKind != JsonValueKind.Array) continue;
            // Seams sit between parts that render, so the changed join is where the parts that render on each side first differ:
            // a part whose words are all cut doesn't count, even when it moves.
            var oldRendered = RenderedPartIds(before ?? project, clipId);
            var newRendered = RenderedPartIds(project, clipId);
            var old = patch.Before.EnumerateArray().Where(id => id.ValueKind == JsonValueKind.String).Select(id => id.GetString()!).Where(oldRendered.Contains).ToArray();
            var current = patch.After.EnumerateArray().Where(id => id.ValueKind == JsonValueKind.String).Select(id => id.GetString()!).Where(newRendered.Contains).ToArray();
            for (var index = 0; index < Math.Min(old.Length, current.Length); index++)
            {
                if (old[index] == current[index]) continue;
                var join = Math.Max(0, index - 1);
                if (join >= seams.Count) break;
                var time = seams[join] / timeline.SampleRate;
                return Padded(time, time);
            }
        }
        var anchor = Anchor(project) ?? (before is null ? null : Anchor(before)) ?? 0;
        return Padded(anchor, anchor);

        double? Anchor(Project layout)
        {
            if (clipId is not null && !layout.Edits.Clips.Any(clip => clip.Id == clipId)) return null;
            var items = TimelineItems.Layout(layout, RenderCallerInputs.PlacementPlan(layout, clipId), clipId, TimelineAxis.Edited).Items;
            var anchors = items.Where(item => patches.Any(patch => Touches(item.Id, patch.Tokens!))).Select(item => timeline.MapTime(item.SourceAnchor)).ToArray();
            return anchors.Length == 0 ? null : anchors.Min();
        }

        bool Touches(TimelineItemId item, AgentPatchPath.Token[] tokens)
        {
            var member = new AgentPatchPath.Token(item.Value, Member: true);
            if (item.Type == TimelineItemType.Clip && tokens is [{ Name: "clipControls" }, var controls, ..] && controls == member) return true;
            AgentPatchPath.Token[] prefix = item.Type switch
            {
                TimelineItemType.Effect => [new("clipEffects"), member],
                TimelineItemType.Motion => [new("motionCues"), member],
                TimelineItemType.Music => [new("music"), member],
                TimelineItemType.Footage => [new("media"), new("footage"), member],
                TimelineItemType.Clip => [new("edits"), new("clips"), member],
                TimelineItemType.Part when clipId is not null => [new("edits"), new("clips"), new(clipId, Member: true), new("parts"), member],
                _ => [],
            };
            return prefix.Length != 0 && (tokens.AsSpan().StartsWith(prefix) || prefix.AsSpan().StartsWith(tokens));
        }
    }
    /// <summary>How the words or value contributed to the change.</summary>
    public enum Mark
    {
        /// <summary>Unchanged context.</summary>
        Unchanged,
        /// <summary>Removed from the earlier version.</summary>
        Removed,
        /// <summary>Added in the current version.</summary>
        Added
    }
    /// <summary>One piece of marked comparison text.</summary>
    /// <param name="Text">Text shown in context.</param>
    /// <param name="Mark">How the text changed.</param>
    public sealed record Segment(string Text, Mark Mark);
    /// <summary>Seconds of playback context on each side of the edit.</summary>
    public const double PreviewPadding = 1.5;

    /// <summary>Describe the edit using its patch and the local transcript.</summary>
    public static AgentChangeContext Build(AgentChange change, Project project)
    {
        var clock = ProjectClock.Build(project);
        var words = clock.Words.Where(word => word.Kind != WordKind.Event).ToArray();
        var byId = words.GroupBy(word => word.Id).ToDictionary(group => group.Key, group => group.First());
        var before = new List<Segment>();
        var after = new List<Segment>();
        (double Start, double End)? span = null;

        foreach (var patch in change.Patch)
        {
            var keys = (AgentPatchPath.Tokens(patch.Path) ?? []).Where(token => !token.Member).Select(token => token.Name).ToArray();
            if (keys.LastOrDefault() is not { } field || field is "activeClipId" or "selected" or "cutEdges") continue;
            if (field == "cutWordIds")
            {
                var old = Ids(patch.Before);
                var next = Ids(patch.After);
                var changed = new HashSet<string>(old);
                changed.SymmetricExceptWith(next);
                var indices = Enumerable.Range(0, words.Length).Where(index => changed.Contains(words[index].Id)).ToArray();
                if (indices.Length != 0)
                {
                    int? last = null;
                    var context = indices.SelectMany(index => Enumerable.Range(Math.Max(0, index - 3),
                        Math.Min(words.Length - 1, index + 3) - Math.Max(0, index - 3) + 1)).Distinct().Order();
                    foreach (var index in context)
                    {
                        if (last is { } previous && index > previous + 1)
                        {
                            before.Add(new("…", Mark.Unchanged));
                            after.Add(new("…", Mark.Unchanged));
                        }
                        last = index;
                        var word = words[index];
                        var text = WordText(word);
                        if (!old.Contains(word.Id)) before.Add(new(text, next.Contains(word.Id) ? Mark.Removed : Mark.Unchanged));
                        if (!next.Contains(word.Id)) after.Add(new(text, old.Contains(word.Id) ? Mark.Added : Mark.Unchanged));
                        if (changed.Contains(word.Id)) Include(word.Start, word.End);
                    }
                    continue;
                }
            }
            if (field == "cutPauseIds")
            {
                var old = Ids(patch.Before);
                var next = Ids(patch.After);
                foreach (var pause in clock.Pauses(project.Edits.PauseThresholdSeconds).Where(pause => old.Contains(pause.Id) != next.Contains(pause.Id)))
                    Include(pause.Start, pause.End);
                Append(old.IsSupersetOf(next) ? "Shortened pause" : "Original pause", next.IsSupersetOf(old) ? "Shortened pause" : "Original pause");
                continue;
            }
            if (keys.Length > 1 && keys[^2] == "corrections" && byId.TryGetValue(field, out var corrected))
            {
                Include(corrected.Start, corrected.End);
                Append(Text(patch.Before) ?? corrected.Text, Text(patch.After) ?? corrected.Text);
                continue;
            }
            var heading = field switch { "startWordId" => "Start", "endWordId" => "End", "@order" => "Order", _ => char.ToUpperInvariant(field[0]) + field[1..] };
            string Value(JsonElement value) => (field is "startWordId" or "endWordId") && Text(value) is { } id && byId.TryGetValue(id, out var word)
                ? WordText(word) : Display(value);
            if (field is "startWordId" or "endWordId")
                foreach (var id in new[] { Text(patch.Before), Text(patch.After) })
                    if (id is not null && byId.TryGetValue(id, out var word))
                    {
                        var time = field == "startWordId" ? word.Start : word.End;
                        Include(time, time);
                    }
            Append($"{heading}: {Value(patch.Before)}", $"{heading}: {Value(patch.After)}");
        }
        return new AgentChangeContext(before, after, span);

        string WordText(TimedWord word) => project.Edits.Corrections.GetValueOrDefault(word.Id) ?? word.Text;
        void Include(double start, double end) => span = (Math.Min(start, span?.Start ?? start), Math.Max(end, span?.End ?? end));
        void Append(string old, string next)
        {
            before.Add(new(old, Mark.Removed));
            after.Add(new(next, Mark.Added));
        }
    }

    private static string? Text(JsonElement value) => value.ValueKind == JsonValueKind.String ? value.GetString() : null;
    private static HashSet<string> Ids(JsonElement value) => value.ValueKind == JsonValueKind.Array
        ? value.EnumerateArray().Select(Text).OfType<string>().ToHashSet(StringComparer.Ordinal) : new(StringComparer.Ordinal);

    /// <summary>The clip's parts with at least one word left uncut: the parts its render plan plays.</summary>
    internal static HashSet<string> RenderedPartIds(Project project, string clipId)
    {
        var rendered = new HashSet<string>(StringComparer.Ordinal);
        if (project.Edits.Clips.FirstOrDefault(clip => clip.Id == clipId)?.Parts is not { } parts) return rendered;
        var words = ProjectClock.Build(project).Words;
        var cut = project.Edits.CutWordIds.ToHashSet(StringComparer.Ordinal);
        foreach (var part in parts)
            if (StoryClips.Indices([(part.StartWordId, part.EndWordId)], words) is [var range, ..] &&
                Enumerable.Range(range.Start, range.End - range.Start + 1).Any(index => !cut.Contains(words[index].Id)))
                rendered.Add(part.Id);
        return rendered;
    }

    /// <summary>What a change added, removed or modified: clips, effects and overlays, motion cues, music and sound by id, cut
    /// words and pauses by id, and any other field by its path, in the order the change's patch first names them.</summary>
    internal static List<(string Kind, string Id)> Items(AgentChange change)
    {
        static (string Kind, string Id) Item(IReadOnlyList<AgentPatchPath.Token> tokens)
        {
            static string Path(IEnumerable<AgentPatchPath.Token> tokens) =>
                string.Concat(tokens.Select(token => token.Member ? $"[id={AgentPatchPath.Escape(token.Name)}]" : $"/{AgentPatchPath.Escape(token.Name)}"));
            var index = tokens.ToList().FindIndex(token => token.Member);
            if (index < 0) return ("field", Path(tokens));
            var collection = Path(tokens.Take(index));
            var id = tokens[index].Name;
            return collection switch
            {
                "/edits/clips" or "/clipControls" => ("clip", id),
                "/clipEffects" => ("effect", id),
                "/motionCues" => ("motion", id),
                "/music" => ("music", id),
                "/voiceLab/segments" => ("voiceSegment", id),
                _ => ("field", Path(tokens.Take(index + 1)))
            };
        }
        var items = new List<(string Kind, string Id)>();
        var seen = new HashSet<(string Kind, string Id)>();
        void Insert((string Kind, string Id) item)
        {
            if (seen.Add(item)) items.Add(item);
        }
        foreach (var patch in change.Patch)
        {
            if (AgentPatchPath.Tokens(patch.Path) is not { Length: > 0 } tokens || tokens[^1] is { Name: "activeClipId" or "selected", Member: false }) continue;
            if (AgentPatchPath.CutDelta(patch) is { } members)
                foreach (var id in members) Insert((patch.Path == "/edits/cutWordIds" ? "word" : "pause", id));
            else if (tokens is [{ Name: "edits", Member: false }, { Name: "cutEdges", Member: false }, { Member: false } edge, ..])
                Insert(("word", edge.Name));
            else if (tokens[^1] is { Name: "@order", Member: false })
            {
                var before = patch.Before.ValueKind == JsonValueKind.Array ? patch.Before.EnumerateArray().Select(id => id.GetString()).ToList() : [];
                var after = patch.After.ValueKind == JsonValueKind.Array ? patch.After.EnumerateArray().Select(id => id.GetString()).ToList() : [];
                for (var index = 0; index < before.Count; index++)
                    if (before[index] is { } id && after.IndexOf(id) != index) Insert(Item([.. tokens[..^1], new AgentPatchPath.Token(id, true)]));
            }
            else Insert(Item(tokens));
        }
        return items;
    }

    /// <summary>The ids a revision of <paramref name="original"/> gives the effects and motion cues it proposes, before the item
    /// rule runs (doc/spec/agent-chat-proposals.md, Revise). First, one that proposes the id of an item the original change
    /// touched, or of an effect or cue of the same kind and clip it added that the project does not hold yet, keeps that id.
    /// Then each other takes, by kind and clip in the original's patch order, an added id still free. Any other keeps its id
    /// unless it is taken or the project or <paramref name="applied"/> already uses it for an item the original change did not
    /// touch; then it gets an id nothing uses. <paramref name="basis"/> is the project without the original change and
    /// <paramref name="applied"/> with it.</summary>
    internal static Func<IReadOnlyList<ClipAutopilotOperation>, Project, IReadOnlyList<ClipAutopilotOperation>> RevisionIds(
        AgentChange original, Project basis, Project applied)
    {
        static string? EffectId(JsonElement effect) => effect.ValueKind == JsonValueKind.Object && effect.TryGetProperty("id", out var id) &&
            id.ValueKind == JsonValueKind.String ? id.GetString() : null;
        static string EffectClip(JsonElement effect) => effect.TryGetProperty("clipId", out var clip) && clip.ValueKind == JsonValueKind.String
            ? clip.GetString()! : "";
        var basisEffects = basis.ClipEffects.Select(EffectId).OfType<string>().ToHashSet(StringComparer.Ordinal);
        var basisCues = basis.MotionCues.Select(cue => cue.Id).ToHashSet(StringComparer.Ordinal);
        var added = new List<(string Scope, string Id)>();
        var touched = new HashSet<string>(StringComparer.Ordinal);
        foreach (var (kind, id) in Items(original))
        {
            if (kind == "effect" && basisEffects.Contains(id) || kind == "motion" && basisCues.Contains(id)) touched.Add(id);
            else if (kind == "effect" && applied.ClipEffects.FirstOrDefault(effect => EffectId(effect) == id) is { ValueKind: JsonValueKind.Object } effect)
                added.Add(($"effect {EffectClip(effect)}", id));
            else if (kind == "motion" && applied.MotionCues.FirstOrDefault(cue => cue.Id == id) is { } cue)
                added.Add(($"motion {cue.ClipID}", id));
        }
        var appliedIds = applied.ClipEffects.Select(EffectId).OfType<string>().Concat(applied.MotionCues.Select(cue => cue.Id)).ToHashSet(StringComparer.Ordinal);
        return (operations, project) =>
        {
            var heldEffects = project.ClipEffects.Select(EffectId).OfType<string>().ToHashSet(StringComparer.Ordinal);
            var heldCues = project.MotionCues.Select(cue => cue.Id).ToHashSet(StringComparer.Ordinal);
            var used = appliedIds.Concat(heldEffects).Concat(heldCues).ToHashSet(StringComparer.Ordinal);
            var proposals = operations.Select(operation => operation.Action switch
            {
                ClipAutopilotAction.Effect { Value: var value } when EffectId(value) is { } id =>
                    (Id: id, Scope: $"effect {EffectClip(value)}", Held: heldEffects),
                ClipAutopilotAction.Motion motion => (Id: motion.Cue.Id, Scope: $"motion {motion.Cue.ClipID}", Held: heldCues),
                _ => ((string Id, string Scope, HashSet<string> Held)?)null,
            }).ToList();
            var taken = new HashSet<string>(StringComparer.Ordinal);
            var chosen = new string?[operations.Count];
            // First pass: an id the original change touched or added stays with the operation that proposes it.
            for (var index = 0; index < proposals.Count; index++)
            {
                if (proposals[index] is not { } proposal || taken.Contains(proposal.Id)) continue;
                if (!touched.Contains(proposal.Id) && (proposal.Held.Contains(proposal.Id)
                    || !added.Any(item => item.Scope == proposal.Scope && item.Id == proposal.Id))) continue;
                taken.Add(proposal.Id);
                chosen[index] = proposal.Id;
            }
            // Second pass: the others take the added ids left, in the original's patch order, or an id nothing uses.
            for (var index = 0; index < proposals.Count; index++)
            {
                if (chosen[index] is not null || proposals[index] is not { } proposal) continue;
                var id = proposal.Id;
                var reused = added.FirstOrDefault(item => item.Scope == proposal.Scope && !proposal.Held.Contains(item.Id) && !taken.Contains(item.Id));
                if (reused.Id is not null) id = reused.Id;
                else if (taken.Contains(id) || used.Contains(id) && !touched.Contains(id))
                    id = UnusedId(proposal.Id, used.Concat(taken).ToHashSet(StringComparer.Ordinal));
                taken.Add(id);
                chosen[index] = id;
            }
            return operations.Select((operation, index) =>
            {
                switch (operation.Action)
                {
                    case ClipAutopilotAction.Effect { Value: var value } when chosen[index] is { } id && id != EffectId(value):
                        return operation with { Action = new ClipAutopilotAction.Effect(WithId(value, id)) };
                    case ClipAutopilotAction.Motion motion when chosen[index] is { } cueId && cueId != motion.Cue.Id:
                        return operation with { Action = motion with { Cue = motion.Cue with { Id = cueId } } };
                    default: return operation;
                }
            }).ToList();
        };
    }

    private static readonly string[] TextKinds = ["title", "lowerThird", "sticker"];

    private static string? Field(JsonElement value, string name) => value.ValueKind == JsonValueKind.Object &&
        value.TryGetProperty(name, out var field) && field.ValueKind == JsonValueKind.String ? field.GetString() : null;

    private static JsonElement WithId(JsonElement value, string id)
    {
        var fields = JsonNode.Parse(value.GetRawText())!.AsObject();
        fields["id"] = id;
        using var document = JsonDocument.Parse(fields.ToJsonString());
        return document.RootElement.Clone();
    }

    /// <summary>The ids a proposal that revises nothing gives its effects and motion cues (doc/spec/agent-chat-proposals.md,
    /// Proposal ids), as on the Mac. A proposal plans its ids by position, counting its own effects from 0, so a later
    /// proposal's id can name another item. A text effect (title, lower third, sticker) with the clip, kind and text of one
    /// <paramref name="addedThisTurn"/> holds, still in the project, takes that one's id: a fix that proposes this turn's text
    /// again replaces it. Every other keeps its planned id when nothing in the project uses it, and otherwise gets one nothing
    /// uses, so it never lands on the creator's effects or those of earlier changes. Outside a chat turn the list is empty.</summary>
    internal static Func<IReadOnlyList<ClipAutopilotOperation>, Project, IReadOnlyList<ClipAutopilotOperation>> ProposalIds(
        IReadOnlyList<JsonElement>? addedThisTurn = null) => (operations, project) =>
    {
        var used = project.ClipEffects.Select(effect => Field(effect, "id")).OfType<string>()
            .Concat(project.MotionCues.Select(cue => cue.Id)).ToHashSet(StringComparer.Ordinal);
        var open = (addedThisTurn ?? []).Where(added => Field(added, "id") is { } id &&
            project.ClipEffects.Any(effect => Field(effect, "id") == id)).ToList();
        return operations.Select(operation =>
        {
            switch (operation.Action)
            {
                case ClipAutopilotAction.Effect { Value: var value } when Field(value, "id") is { } planned:
                    var match = TextKinds.Contains(Field(value, "kind"), StringComparer.Ordinal)
                        ? open.FindIndex(added => Field(added, "clipId") == Field(value, "clipId") && Field(added, "kind") == Field(value, "kind")
                            && Field(added, "text") == Field(value, "text"))
                        : -1;
                    string id;
                    if (match >= 0)
                    {
                        id = Field(open[match], "id")!;
                        open.RemoveAt(match);
                    }
                    else
                    {
                        id = UnusedId(planned, used);
                        used.Add(id);
                    }
                    return id == planned ? operation : operation with { Action = new ClipAutopilotAction.Effect(WithId(value, id)) };
                case ClipAutopilotAction.Motion motion:
                    var cueId = UnusedId(motion.Cue.Id, used);
                    used.Add(cueId);
                    return cueId == motion.Cue.Id ? operation : operation with { Action = motion with { Cue = motion.Cue with { Id = cueId } } };
                default: return operation;
            }
        }).ToList();
    };

    /// <summary><paramref name="operations"/> with each new footage placement under an id no placement in
    /// <paramref name="project"/> has (review 2 of the finished picture, finding C), as on the Mac. Planned ids count from 0
    /// in every proposal, so without this a second picture would take the first one's id and be refused. Footage has no
    /// change row whose id a revision could keep, so every proposal takes fresh ones; the run's earlier placements are in
    /// <paramref name="project"/>.</summary>
    internal static IReadOnlyList<ClipAutopilotOperation> FootageIds(IReadOnlyList<ClipAutopilotOperation> operations, Project project)
    {
        var used = (project.Media.Footage ?? []).Select(entry => entry.Id).ToHashSet(StringComparer.Ordinal);
        return operations.Select(operation =>
        {
            if (operation.Action is not ClipAutopilotAction.Footage footage) return operation;
            var id = UnusedId(footage.Entry.Id, used);
            used.Add(id);
            return id == footage.Entry.Id ? operation : operation with { Action = new ClipAutopilotAction.Footage(footage.Entry with { Id = id }) };
        }).ToList();
    }

    /// <summary>The effects the applied changes of <paramref name="turn"/> added that <paramref name="project"/> still holds,
    /// in the order they were added.</summary>
    internal static IReadOnlyList<JsonElement> AddedEffects(AgentTurn turn, Project project) =>
        turn.Changes.Where(change => change.State == AgentChangeState.Applied).SelectMany(change => change.Patch)
            .Where(patch => patch.BeforeMissing == true).Select(patch => AgentPatchPath.Tokens(patch.Path))
            .Where(tokens => tokens is [{ Name: "clipEffects", Member: false }, { Member: true }]).Select(tokens => tokens![1].Name)
            .Select(id => project.ClipEffects.FirstOrDefault(effect => Field(effect, "id") == id))
            .Where(effect => effect.ValueKind == JsonValueKind.Object).ToArray();

    /// <summary><paramref name="id"/> when <paramref name="used"/> doesn't hold it, else the first of <c>id-2</c>, <c>id-3</c>
    /// … that it doesn't.</summary>
    internal static string UnusedId(string id, IReadOnlySet<string> used)
    {
        if (!used.Contains(id)) return id;
        var suffix = 2;
        while (used.Contains(string.Concat(id, "-", suffix.ToString(CultureInfo.InvariantCulture)))) suffix++;
        return string.Concat(id, "-", suffix.ToString(CultureInfo.InvariantCulture));
    }

    /// <summary>The original row's items: patch-derived items, words covered by any bound voice segment, and offer-derived
    /// word or music items from its alternates (#129 Invariant 1).</summary>
    internal static List<(string Kind, string Id)> OriginalItems(AgentChange change, AgentTurn turn, Project basis, Project applied) =>
        OriginalItems(change, turn.Offers, basis, applied);

    internal static List<(string Kind, string Id)> OriginalItems(AgentChange change, IReadOnlyList<AgentOffer> originalOffers, Project basis, Project applied)
    {
        var result = new List<(string Kind, string Id)>();
        var seen = new HashSet<(string Kind, string Id)>();
        void Insert((string Kind, string Id) item)
        {
            if (seen.Add(item)) result.Add(item);
        }
        var patchItems = Items(change);
        foreach (var item in patchItems) Insert(item);
        var words = ProjectClock.Build(applied).Words;
        var positions = new Dictionary<string, int>(StringComparer.Ordinal);
        for (var index = 0; index < words.Count; index++) positions.TryAdd(words[index].Id, index);
        foreach (var (kind, id) in patchItems)
        {
            if (kind != "voiceSegment") continue;
            var seg = applied.VoiceLab.Segments.FirstOrDefault(s => s.Id == id)
                ?? basis.VoiceLab.Segments.FirstOrDefault(s => s.Id == id);
            if (seg is not null && positions.TryGetValue(seg.Replace.FirstWordId, out var first) &&
                positions.TryGetValue(seg.Replace.LastWordId, out var last) && first <= last)
                for (var idx = first; idx <= last; idx++) Insert(("word", words[idx].Id));
        }
        if (change.Alternates is { Count: > 0 })
        {
            foreach (var offerId in change.Alternates.Select(alt => alt.OfferId).OfType<string>())
            {
                var offer = originalOffers.FirstOrDefault(o => o.Id == offerId);
                if (offer is null) continue;
                if (offer.Kind == AgentOfferKind.Revoice && offer.Words is { Count: > 0 })
                    foreach (var wordId in offer.Words) Insert(("word", wordId));
                else if (offer.Kind == AgentOfferKind.GenerateMusic && offer.Target is { Length: > 0 } target)
                    Insert(("musicOffer", target));
            }
        }
        return result;
    }

    /// <summary>Whether a revision's paid offer stays on the original row's item rule (#129 Invariant 1).</summary>
    internal static bool RevisionOfferStaysOnChange(AgentChange original, IReadOnlyList<AgentOffer> originalOffers, AgentOffer offer,
        Project basis, Project applied)
    {
        var origItems = OriginalItems(original, originalOffers, basis, applied);
        if (offer.Kind == AgentOfferKind.Revoice)
        {
            if (offer.Target is not { Length: > 0 } target || offer.Words is not { Count: > 0 } offerWords) return false;
            var expectedClipId = original.ClipId ?? AgentTurns.RevisionClipId(original, applied);
            if (expectedClipId is null && original.Patch.Count == 0 && original.Alternates is { Count: > 0 })
            {
                var targets = original.Alternates.Select(alt => alt.OfferId).OfType<string>()
                    .Select(id => originalOffers.FirstOrDefault(o => o.Id == id)?.Target)
                    .OfType<string>().Distinct(StringComparer.Ordinal).ToArray();
                if (targets.Length == 1) expectedClipId = targets[0];
            }
            if (expectedClipId != target) return false;
            var words = ProjectClock.Build(applied).Words;
            var positions = new Dictionary<string, int>(StringComparer.Ordinal);
            for (var index = 0; index < words.Count; index++) positions.TryAdd(words[index].Id, index);
            var ranges = applied.Edits.Clips.FirstOrDefault(clip => clip.Id == target)?.PlayPartIndices(words);
            if (ranges is not { Count: > 0 }) return false;
            var offerIndices = new List<int>(offerWords.Count);
            foreach (var wordId in offerWords)
            {
                if (!positions.TryGetValue(wordId, out var idx) || !ranges.Any(r => r.Start <= idx && idx <= r.End)) return false;
                offerIndices.Add(idx);
            }
            var origWordIndices = origItems.Where(item => item.Kind == "word" && positions.ContainsKey(item.Id))
                .Select(item => positions[item.Id]).ToList();
            if (origWordIndices.Count == 0) return false;
            var minIndex = origWordIndices.Min();
            var maxIndex = origWordIndices.Max();
            return offerIndices.All(idx => idx >= minIndex && idx <= maxIndex);
        }
        if (offer.Kind == AgentOfferKind.GenerateMusic)
        {
            if (offer.Target is not { Length: > 0 } target) return false;
            return origItems.Any(item =>
                (item.Kind == "music" && (applied.Music.FirstOrDefault(m => m.Id == item.Id)?.ClipId == target ||
                    basis.Music.FirstOrDefault(m => m.Id == item.Id)?.ClipId == target)) ||
                (item.Kind == "musicOffer" && item.Id == target));
        }
        return false;
    }

    /// <summary>Whether a revision stays on its change (doc/spec/agent-chat-proposals.md, Revise): it touches only the original
    /// change's items, adding none except cut words inside the original cut's span and replacements, and each clip, effect or
    /// cue overlaps its own span before or after the original change. Items match by id first. Each new item the revision adds
    /// then stands in, one to one and in order, for an item of the same kind on the same clip that the original change added
    /// and the revision drops, and must overlap that item's span. <paramref name="basis"/> is the project without the original change,
    /// <paramref name="applied"/> with it, and <paramref name="proposed"/> with the revision.</summary>
    internal static bool RevisionStaysOnChange(AgentChange original, AgentChange revised, Project basis, Project applied, Project proposed,
        IReadOnlyList<AgentOffer>? originalOffers = null)
    {
        var words = ProjectClock.Build(applied).Words;
        var positions = new Dictionary<string, int>(StringComparer.Ordinal);
        for (var index = 0; index < words.Count; index++) positions.TryAdd(words[index].Id, index);
        IReadOnlyList<(double Start, double End)>? Spans((string Kind, string Id) item, Project project)
        {
            switch (item.Kind)
            {
                case "clip":
                    return project.Edits.Clips.FirstOrDefault(clip => clip.Id == item.Id) is { } clip &&
                        StoryClips.Indices(clip.PlayParts.Select(part => (part.StartWordId, part.EndWordId)), words) is { } ranges
                        ? ranges.Select(range => ((double)range.Start, (double)range.End)).ToList() : null;
                case "effect":
                    foreach (var effect in project.ClipEffects)
                        if (effect.ValueKind == JsonValueKind.Object && effect.TryGetProperty("id", out var id) && id.ValueKind == JsonValueKind.String &&
                            id.GetString() == item.Id && effect.TryGetProperty("start", out var start) && effect.TryGetProperty("end", out var end) &&
                            start.ValueKind == JsonValueKind.Number && end.ValueKind == JsonValueKind.Number)
                            return [(Math.Min(start.GetDouble(), end.GetDouble()), Math.Max(start.GetDouble(), end.GetDouble()))];
                    return null;
                case "motion":
                    return project.MotionCues.FirstOrDefault(cue => cue.Id == item.Id) is { } cue
                        ? [(Math.Min(cue.SourceStart, cue.SourceEnd), Math.Max(cue.SourceStart, cue.SourceEnd))] : null;
                case "voiceSegment":
                    return project.VoiceLab.Segments.FirstOrDefault(seg => seg.Id == item.Id) is { } seg &&
                        positions.TryGetValue(seg.Replace.FirstWordId, out var segFirst) &&
                        positions.TryGetValue(seg.Replace.LastWordId, out var segLast) && segFirst <= segLast
                        ? [(segFirst, segLast)] : null;
                default: return null;
            }
        }
        // The item's kind and clip when it is in the project and may be replaced: a clip, an effect, a cue, a track or a voice segment.
        static string? Scope((string Kind, string Id) item, Project project, bool isApplied)
        {
            switch (item.Kind)
            {
                case "clip": return project.Edits.Clips.Any(clip => clip.Id == item.Id) ? "clip" : null;
                case "effect":
                    foreach (var effect in project.ClipEffects)
                        if (effect.ValueKind == JsonValueKind.Object && effect.TryGetProperty("id", out var id) && id.ValueKind == JsonValueKind.String &&
                            id.GetString() == item.Id)
                            return $"effect {(effect.TryGetProperty("clipId", out var clip) && clip.ValueKind == JsonValueKind.String ? clip.GetString() : "")}";
                    return null;
                case "motion": return project.MotionCues.FirstOrDefault(cue => cue.Id == item.Id) is { } cue ? $"motion {cue.ClipID}" : null;
                case "music": return project.Music.FirstOrDefault(track => track.Id == item.Id) is { } track ? $"music {track.ClipId ?? ""}" : null;
                case "musicOffer": return isApplied ? $"music {item.Id}" : null;
                case "voiceSegment": return project.VoiceLab.Segments.Any(seg => seg.Id == item.Id) ? "voiceLab" : null;
                default: return null;
            }
        }
        var originalItems = OriginalItems(original, originalOffers ?? [], basis, applied);
        var revisedItems = Items(revised);
        var known = originalItems.ToHashSet();
        var touched = revisedItems.ToHashSet();
        var dropped = originalItems.Where(item => !touched.Contains(item) && Scope(item, basis, false) is null && Scope(item, applied, true) is not null).ToList();
        var partners = new Dictionary<(string Kind, string Id), (string Kind, string Id)>();
        foreach (var item in revisedItems)
        {
            if (known.Contains(item) || Scope(item, basis, false) is not null || Scope(item, proposed, false) is not { } kind) continue;
            var index = dropped.FindIndex(other => Scope(other, applied, true) == kind);
            if (index < 0) continue;
            partners[item] = dropped[index];
            dropped.RemoveAt(index);
        }
        var cut = originalItems.Where(item => item.Kind == "word" && positions.ContainsKey(item.Id)).Select(item => positions[item.Id]).ToList();
        foreach (var item in revisedItems)
        {
            var counterpart = known.Contains(item) ? item : partners.GetValueOrDefault(item);
            if (counterpart == default)
            {
                if (item.Kind != "word" || !positions.TryGetValue(item.Id, out var index) || cut.Count == 0 || index < cut.Min() || index > cut.Max())
                    return false;
                continue;
            }
            if ((Spans(item, proposed) ?? Spans(item, basis)) is not { } revisedSpans) continue;
            var originalSpans = new[] { basis, applied }.Select(project => Spans(counterpart, project)).OfType<IReadOnlyList<(double Start, double End)>>().SelectMany(spans => spans).ToList();
            if (originalSpans.Count > 0 && !revisedSpans.Any(span => originalSpans.Any(known => known.Start <= span.End && span.Start <= known.End)))
                return false;
        }
        return true;
    }

    internal static string Display(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.String => value.GetString()!,
        JsonValueKind.Number => value.GetDouble().ToString("0.###", CultureInfo.InvariantCulture),
        JsonValueKind.True => "On", JsonValueKind.False => "Off",
        JsonValueKind.Array => string.Join(" → ", value.EnumerateArray().Select(Display)),
        JsonValueKind.Object => string.Join(" · ", value.EnumerateObject().Where(field => field.Name is not ("id" or "kind") && field.Value.ValueKind != JsonValueKind.Null)
            .OrderBy(field => field.Name, StringComparer.Ordinal).Select(field => $"{field.Name}: {Display(field.Value)}")),
        _ => "None"
    };
}
