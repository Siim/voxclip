using System.Globalization;
using System.Text.Json;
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
            var old = patch.Before.EnumerateArray().ToArray();
            var current = patch.After.EnumerateArray().ToArray();
            for (var index = 0; index < Math.Min(old.Length, current.Length); index++)
            {
                if (JsonElement.DeepEquals(old[index], current[index])) continue;
                // Seams sit between parts that render, so a part whose words are all cut doesn't count.
                var rendered = RenderedPartIds(project, clipId);
                var join = Math.Max(0, current.Take(index).Count(id => id.ValueKind == JsonValueKind.String && rendered.Contains(id.GetString()!)) - 1);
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

    /// <summary>The source seconds the effects and overlays a change touches cover in <paramref name="project"/>, from the first
    /// start to the last end.</summary>
    internal static (double Start, double End)? EffectSpan(AgentChange change, Project project)
    {
        var ids = new HashSet<string>(StringComparer.Ordinal);
        foreach (var patch in change.Patch)
        {
            if (AgentPatchPath.Tokens(patch.Path) is not [{ Name: "clipEffects", Member: false }, ..] tokens) continue;
            if (tokens.Length > 1 && tokens[1].Member) { ids.Add(tokens[1].Name); continue; }
            var before = patch.Before.ValueKind == JsonValueKind.Array ? patch.Before.EnumerateArray().ToArray() : [];
            var after = patch.After.ValueKind == JsonValueKind.Array ? patch.After.EnumerateArray().ToArray() : [];
            foreach (var item in before.Concat(after))
                if (!(before.Any(other => JsonElement.DeepEquals(other, item)) && after.Any(other => JsonElement.DeepEquals(other, item))) &&
                    item.ValueKind == JsonValueKind.Object && item.TryGetProperty("id", out var id) && id.ValueKind == JsonValueKind.String)
                    ids.Add(id.GetString()!);
        }
        (double Start, double End)? span = null;
        foreach (var effect in project.ClipEffects)
        {
            if (effect.ValueKind != JsonValueKind.Object || !effect.TryGetProperty("id", out var id) || id.ValueKind != JsonValueKind.String ||
                !ids.Contains(id.GetString()!) || !effect.TryGetProperty("start", out var start) || !effect.TryGetProperty("end", out var end) ||
                start.ValueKind != JsonValueKind.Number || end.ValueKind != JsonValueKind.Number) continue;
            var (low, high) = (Math.Min(start.GetDouble(), end.GetDouble()), Math.Max(start.GetDouble(), end.GetDouble()));
            span = span is { } known ? (Math.Min(known.Start, low), Math.Max(known.End, high)) : (low, high);
        }
        return span;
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
