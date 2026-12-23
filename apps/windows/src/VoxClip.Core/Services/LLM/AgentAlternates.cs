using System.Globalization;
using System.Text.Json;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Services.LLM;

internal static class AgentAlternates
{
    internal enum Kind { Hook, Ending, Pause, Music, Part, Rewrite }

    internal sealed record AlternateInput(JsonElement Timeline, string? Label, IReadOnlyDictionary<string, string> Checks);
    internal sealed record ValidatedAlternate(HarnessTimeline Timeline, string? Label, IReadOnlyDictionary<string, string> Checks);
    internal sealed record VersionInput(HarnessTimeline Timeline, ClipProject Project, IReadOnlyList<ClipAutopilotOperation> Pending,
        string? Label, IReadOnlyDictionary<string, string> Checks);
    internal sealed record Slot(Kind Kind, string Key, int? PartIndex = null, bool IsJoin = false);
    internal sealed record ClaudeCandidate(ClipProject Project, IReadOnlyList<AgentPatch> Patch, string? Check, string? OfferId);

    internal static readonly string[] Letters = ["A", "B", "C"];
    private static readonly HashSet<string> MusicOps = new(["setDuck", "setTrackGain", "fade", "setGain", "setLoop"], StringComparer.Ordinal);
    private static readonly HashSet<string> TrackOps = new(["setDuck", "setTrackGain"], StringComparer.Ordinal);

    /// <summary>What a version changes, so versions of one change can be matched field by field.</summary>
    private enum Field { Parts, Cuts, PauseCuts, HookTitle, Music, Rewrites, Edits }

    internal static string DefaultCardLabel(Slot slot) => slot.Kind switch
    {
        Kind.Hook => "Hook",
        Kind.Ending => "Ending",
        Kind.Pause => "Pause",
        Kind.Music => "Music",
        Kind.Part => slot.IsJoin ? "Join" : "Part choice",
        Kind.Rewrite => "Voice",
        _ => "Change",
    };

    /// <summary>Why a version set is refused when a version needs a purchase (a voice rewrite or a bed that must be
    /// made) while <see cref="AgentPaidVersions.GenerationEnabled"/> is off.</summary>
    internal const string FreeOnly = "Versions are for free changes only. Offer a paid rewrite or a new music bed as one change, not as a version.";

    internal static string TasteOnly => AgentPaidVersions.GenerationEnabled
        ? "Alternates are only for taste calls: hook, ending, pause length, music bed, part choice, or voice rewrite."
        : "Alternates are only for taste calls: hook, ending, pause length, music bed, or part choice.";

    internal static Slot Validate(IReadOnlyList<VersionInput> versions, ClipProject basis, string clipId)
    {
        if (versions.Count is < 2 or > 3)
            throw new HarnessException("Offer 2 or 3 versions (1 or 2 alternates) for one change.");
        if (!AgentPaidVersions.GenerationEnabled &&
            versions.Any(version => version.Pending.Count > 0 || version.Timeline.Proposal.Rewrites is not null))
            throw new HarnessException(FreeOnly);

        var firstTarget = versions[0].Timeline.Proposal.Target;
        foreach (var version in versions.Skip(1))
        {
            var target = version.Timeline.Proposal.Target;
            var sameExisting = firstTarget.ClipId is not null && target.ClipId == firstTarget.ClipId;
            var sameNew = firstTarget.New is not null && target.New is not null && target.New.Kind == firstTarget.New.Kind;
            if (!sameExisting && !sameNew)
                throw new HarnessException("All alternate versions must target the same clip.");
        }

        foreach (var version in versions)
        {
            if (version.Pending.Count > 1)
                throw new HarnessException("Each alternate must change only one slot of the same kind.");
            if (version.Pending.Any(op => op.Action is not (ClipAutopilotAction.Rewrite or ClipAutopilotAction.Music)))
                throw new HarnessException(TasteOnly);
            if (ProposalInputsMatch(basis, version.Project) && version.Pending.Count == 0)
                throw new HarnessException("Every alternate version must change the project.");
        }

        var fieldSets = versions.Select(ActiveTasteFields).ToArray();
        Slot slot;
        if (fieldSets.All(fields => fields.Count == 1 && fields.Contains(Field.Parts)))
        {
            slot = ValidatePartsSlot(versions, basis, clipId);
        }
        else
        {
            var slots = versions.Select((version, index) => ClassifyNonParts(version, fieldSets[index], basis, clipId)).ToArray();
            slot = slots[0];
            if (slots.Any(item => item.Kind != slot.Kind || item.Key != slot.Key))
                throw new HarnessException("All alternate versions must replace the same slot of the same kind.");
        }

        for (var i = 0; i < versions.Count; i++)
            for (var j = i + 1; j < versions.Count; j++)
                if (ProposalInputsMatch(versions[i].Project, versions[j].Project) && SamePending(versions[i].Pending, versions[j].Pending))
                    throw new HarnessException("Alternate versions must be different.");

        return slot;
    }

    internal static string VersionLabel(VersionInput version, IReadOnlyList<VersionInput> all, Slot slot, ClipProject basis, string clipId, bool isMain)
    {
        var proposal = version.Timeline.Proposal;
        if (slot.Kind == Kind.Hook && proposal.Hook is { Length: > 0 } hookText) return hookText;
        if (slot.Kind == Kind.Rewrite && proposal.Rewrites is [{ Text.Length: > 0 } rewrite]) return rewrite.Text;
        if (slot.PartIndex is { } partIndex && proposal.Parts is { } parts && partIndex < parts.Count)
        {
            if (slot.IsJoin)
            {
                if (!isMain && version.Label is { Length: > 0 } explicitJoin) return explicitJoin;
                return FormatJoin(parts[partIndex]);
            }
            var spoken = PartWords(parts[partIndex], version.Project);
            if (spoken.Length > 0) return spoken;
        }
        if (slot.Kind == Kind.Music)
        {
            if (!isMain && version.Label is { Length: > 0 } explicitMusic) return explicitMusic;
            if (proposal.Music?.Brief is { Length: > 0 } brief)
            {
                var sameBriefCount = all.Count(item => item.Timeline.Proposal.Music?.Brief == brief);
                if (sameBriefCount > 1 && proposal.Music.Shape?.DuckDb is { } duck)
                    return $"{brief} · −{Math.Abs(duck).ToString("0.#", CultureInfo.InvariantCulture)} dB";
                return brief;
            }
            var track = MusicProject.Entry(clipId, version.Project);
            if (track is not null)
            {
                var sameTitleCount = all.Count(item => item.Timeline.Proposal.Music?.Brief is null &&
                    MusicProject.Entry(clipId, item.Project)?.Title == track.Title);
                if (sameTitleCount > 1 && track.DuckDb is { } duck)
                    return $"{track.Title} · −{Math.Abs(duck).ToString("0.#", CultureInfo.InvariantCulture)} dB";
                return track.Title;
            }
        }
        if (!isMain && version.Label is { Length: > 0 } label) return label;
        return proposal.Reason;
    }

    internal static int PickForClaudeMode(IReadOnlyList<ClaudeCandidate> candidates, ClipProject basis, string clipId,
        string sharedRoot, string? projectPath)
    {
        var targets = CheckTargets(basis, clipId, sharedRoot, projectPath);
        var baseline = basis.Edits.Clips.Any(clip => clip.Id == clipId)
            ? TimelineCheck.Run(basis, clipId, targets).Select(line => (line.Rule, line.Severity, line.Text)).ToHashSet()
            : [];
        var bestIndex = 0;
        var bestScore = (int.MaxValue, int.MaxValue, int.MaxValue, int.MaxValue);
        for (var i = 0; i < candidates.Count; i++)
        {
            var candidate = candidates[i];
            var requiresPaid = candidate.OfferId is not null && candidate.Patch.Count == 0;
            var hasBlocker = false;
            var hasNote = false;
            if (!requiresPaid)
            {
                var lines = TimelineCheck.Run(candidate.Project, clipId, CheckTargets(candidate.Project, clipId, sharedRoot, projectPath))
                    .Where(line => !baseline.Contains((line.Rule, line.Severity, line.Text))).ToArray();
                hasBlocker = lines.Any(line => line.Severity == "blocker");
                hasNote = lines.Any(line => line.Severity == "note");
            }
            var score = (requiresPaid ? 1 : 0, hasBlocker ? 1 : 0, hasNote ? 1 : 0, candidate.Check is not null ? 1 : 0);
            if (score.CompareTo(bestScore) < 0) { bestScore = score; bestIndex = i; }
        }
        return bestIndex;
    }

    private static TimelineCheck.Targets CheckTargets(ClipProject project, string clipId, string sharedRoot, string? projectPath)
    {
        CaptionStyleLibrary? library = null;
        try { library = CaptionStyleLibrary.Load(sharedRoot); }
        catch (Exception) { }
        var captions = project.CaptionsFor(clipId);
        return new([], frame => library?.Resolve(captions, frame), null);
    }

    private static HashSet<Field> ActiveTasteFields(VersionInput version)
    {
        var proposal = version.Timeline.Proposal;
        if (proposal.Corrections is not null || proposal.CaptionStyle is not null || proposal.Font is not null ||
            proposal.TextCase is not null || proposal.WordsPerCaption is not null || proposal.Look is not null ||
            proposal.Speed is not null || proposal.Title is not null || proposal.PostText is not null ||
            proposal.CoverTitle is not null || proposal.Effects is not null || version.Timeline.RecordingKey is not null)
            throw new HarnessException(TasteOnly);

        var fields = new HashSet<Field>();
        if (proposal.Parts is not null) fields.Add(Field.Parts);
        if (proposal.Cuts is not null) fields.Add(Field.Cuts);
        if (proposal.PauseCuts is not null) fields.Add(Field.PauseCuts);
        if (proposal.Hook is not null) fields.Add(Field.HookTitle);
        if (proposal.Music is not null) fields.Add(Field.Music);
        if (proposal.Rewrites is not null) fields.Add(Field.Rewrites);
        if (version.Timeline.Edits.Count > 0) fields.Add(Field.Edits);
        if (fields.Count == 0)
            throw new HarnessException("Every alternate version must change the project.");
        return fields;
    }

    private static Slot ClassifyNonParts(VersionInput version, HashSet<Field> fields, ClipProject basis, string clipId)
    {
        var proposal = version.Timeline.Proposal;
        if (fields.Count == 1 && fields.Contains(Field.HookTitle)) return new(Kind.Hook, "title");
        // A new bed replaces the clip's own bed track, so it targets that track (or the clip's first bed).
        if (fields.Count == 1 && fields.Contains(Field.Music)) return MusicSlot([MusicProject.Entry(clipId, basis)?.Id ?? $"clip:{clipId}"]);
        if (fields.Count == 1 && fields.Contains(Field.Edits))
        {
            if (version.Timeline.Edits.All(edit => MusicOps.Contains(edit.Op)))
                return MusicSlot(MusicTargets(version.Timeline.Edits, basis, clipId));
            if (version.Timeline.Edits.Count == 1 && version.Timeline.Edits[0] is { Op: "trim" or "nudge" } edit)
            {
                var item = edit.Wire.TryGetProperty("item", out var i) && i.ValueKind == JsonValueKind.String ? i.GetString() : "";
                var edge = edit.Wire.TryGetProperty("edge", out var e) && e.ValueKind == JsonValueKind.String ? e.GetString() : "";
                return new(Kind.Pause, $"{edit.Op}:{item}:{edge}");
            }
            throw new HarnessException(TasteOnly);
        }
        if (fields.Count == 1 && fields.Contains(Field.Rewrites) && proposal.Rewrites is [var rewrite])
            return new(Kind.Rewrite, $"rewrite:{rewrite.StartWord}-{rewrite.EndWord}");
        if (fields.Contains(Field.PauseCuts) && fields.All(field => field is Field.PauseCuts or Field.Cuts) && proposal.PauseCuts is [var pause])
        {
            if (proposal.Cuts is { } cuts && cuts.Any(cut => cut.StartWord < pause.AfterWord || cut.EndWord > pause.AfterWord + 1))
                throw new HarnessException("Each alternate must change only one slot of the same kind.");
            return new(Kind.Pause, $"pause:{pause.AfterWord}");
        }
        if (fields.Count == 1 && fields.Contains(Field.Cuts) && proposal.Cuts is { Count: > 0 } wordCuts)
        {
            var clip = basis.Edits.Clips.FirstOrDefault(item => item.Id == clipId);
            var words = ProjectClock.Build(basis).Words;
            var ranges = clip?.PlayPartIndices(words);
            if (ranges is { Count: > 0 })
            {
                var clipFirst = ranges[0].Start;
                var clipLast = ranges[^1].End;
                var first = wordCuts.Min(cut => cut.StartWord);
                var last = wordCuts.Max(cut => cut.EndWord);
                if (first == clipFirst && last < clipLast) return new(Kind.Hook, "cut-start");
                if (last == clipLast && first > clipFirst) return new(Kind.Ending, "cut-end");
            }
            throw new HarnessException(TasteOnly);
        }
        throw new HarnessException("Each alternate must change only one slot of the same kind.");
    }

    /// <summary>A music version's slot is the exact set of tracks it changes: a version that touches two tracks only
    /// matches versions that touch the same two.</summary>
    private static Slot MusicSlot(IEnumerable<string> tracks) =>
        new(Kind.Music, "tracks:" + string.Join(",", tracks.Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal)));

    /// <summary>The music tracks a list of music edits changes: a track edit names its track, and an item edit names a
    /// music item on the clip's timeline (<c>music:&lt;track&gt;/&lt;segment&gt;</c> or a bare segment or bed ID). Any
    /// other item is not music.</summary>
    private static List<string> MusicTargets(IReadOnlyList<TimelineEditRequest> edits, ClipProject basis, string clipId)
    {
        var clipTracks = basis.Music.Where(track => track.ClipId == clipId).ToArray();
        var tracks = new List<string>();
        foreach (var edit in edits)
        {
            if (TrackOps.Contains(edit.Op))
            {
                tracks.Add(edit.Wire.TryGetProperty("track", out var t) && t.ValueKind == JsonValueKind.String ? t.GetString() ?? "" : "");
                continue;
            }
            var names = new List<string>();
            if (edit.Wire.TryGetProperty("item", out var item) && item.ValueKind == JsonValueKind.String) names.Add(item.GetString() ?? "");
            else if (edit.Wire.TryGetProperty("items", out var items) && items.ValueKind == JsonValueKind.Array)
                names.AddRange(items.EnumerateArray().Where(e => e.ValueKind == JsonValueKind.String).Select(e => e.GetString() ?? ""));
            foreach (var name in names)
            {
                ProjectMusic? track;
                if (name.StartsWith("music:", StringComparison.Ordinal))
                {
                    var trackId = name["music:".Length..].Split('/', 2)[0];
                    track = clipTracks.FirstOrDefault(entry => entry.Id == trackId);
                }
                else
                {
                    track = clipTracks.FirstOrDefault(entry => entry.Id == name || entry.Segments?.Any(segment => segment.Id == name) == true);
                }
                if (track is null)
                    throw new HarnessException(TasteOnly);
                tracks.Add(track.Id);
            }
        }
        return tracks;
    }

    private static Slot ValidatePartsSlot(IReadOnlyList<VersionInput> versions, ClipProject basis, string clipId)
    {
        var partLists = versions.Select(version => version.Timeline.Proposal.Parts!).ToArray();
        var count = partLists[0].Count;
        if (count == 0 || partLists.Any(parts => parts.Count != count))
            throw new HarnessException("All alternate versions must replace the same part or join.");

        var baseClip = versions[0].Timeline.Proposal.Target.ClipId is not null
            ? basis.Edits.Clips.FirstOrDefault(item => item.Id == clipId) : null;
        var baseParts = baseClip is null ? null : MapBaseParts(baseClip, basis);

        if (count == 1)
        {
            if (baseParts is [{ } baseOnly])
            {
                Kind ClassifySingle(ClipProposal.Part part)
                {
                    var startDiff = part.StartWord != baseOnly.StartWord;
                    var endDiff = part.EndWord != baseOnly.EndWord;
                    if (startDiff && !endDiff) return Kind.Hook;
                    if (!startDiff && endDiff) return Kind.Ending;
                    if (startDiff && endDiff) return Kind.Part;
                    throw new HarnessException("Every alternate version must change the project.");
                }
                var kinds = partLists.Select(parts => ClassifySingle(parts[0])).ToArray();
                if (kinds.Distinct().Count() != 1)
                    throw new HarnessException("All alternate versions must replace the same slot of the same kind.");
                return new(kinds[0], "part:0", PartIndex: 0);
            }
            return new(Kind.Part, "part-0", PartIndex: 0);
        }

        var differing = new List<int>();
        for (var k = 0; k < count; k++)
            if (partLists.Skip(1).Any(parts => !SamePart(parts[k], partLists[0][k])))
                differing.Add(k);
        if (differing.Count == 0) throw new HarnessException("Alternate versions must be different.");
        if (differing.Count > 1) throw new HarnessException("All alternate versions must replace the same part or join.");
        var index = differing[0];

        if (baseParts is not null)
        {
            if (baseParts.Length == count)
            {
                for (var j = 0; j < count; j++)
                    if (j != index && !SamePart(partLists[0][j], baseParts[j]))
                        throw new HarnessException("All alternate versions must replace the same part or join.");
            }
            else if (baseParts.Length == count - 1)
            {
                var remaining = partLists[0].Where((_, j) => j != index).ToArray();
                if (!remaining.Zip(baseParts).All(pair => SamePart(pair.First, pair.Second)))
                    throw new HarnessException("All alternate versions must replace the same part or join.");
            }
            else
            {
                throw new HarnessException("All alternate versions must replace the same part or join.");
            }
        }

        var allSameSpan = partLists.All(parts => parts[index].StartWord == partLists[0][index].StartWord &&
            parts[index].EndWord == partLists[0][index].EndWord);
        if (allSameSpan)
        {
            if (index == 0) throw new HarnessException("Alternate versions must be different.");
            return new(Kind.Part, $"join:{index}", PartIndex: index, IsJoin: true);
        }
        if (baseParts is not null && baseParts.Length == count)
        {
            var basePart = baseParts[index];
            var anyOnlyJoin = partLists.Any(parts => parts[index].StartWord == basePart.StartWord && parts[index].EndWord == basePart.EndWord);
            if (anyOnlyJoin) throw new HarnessException("All alternate versions must replace the same slot of the same kind.");
        }
        var slotKind = index == 0 ? Kind.Hook : index == count - 1 ? Kind.Ending : Kind.Part;
        return new(slotKind, $"part:{index}", PartIndex: index);
    }

    private static ClipProposal.Part[]? MapBaseParts(ClipRange clip, ClipProject project)
    {
        var words = ProjectClock.Build(project).Words;
        var indices = new Dictionary<string, int>(StringComparer.Ordinal);
        for (var i = 0; i < words.Count; i++) indices.TryAdd(words[i].Id, i);
        var mapped = new List<ClipProposal.Part>();
        foreach (var part in clip.PlayParts)
        {
            if (!indices.TryGetValue(part.StartWordId, out var start) || !indices.TryGetValue(part.EndWordId, out var end)) return null;
            mapped.Add(new(start, end, Transition: part.Transition, TransitionSeconds: part.TransitionSeconds, AudioOffsetSeconds: part.AudioOffsetSeconds));
        }
        return mapped.ToArray();
    }

    private static bool SamePart(ClipProposal.Part left, ClipProposal.Part right) =>
        left.StartWord == right.StartWord && left.EndWord == right.EndWord &&
        NormalizedTransition(left.Transition) == NormalizedTransition(right.Transition) &&
        Math.Abs((left.TransitionSeconds ?? (NormalizedTransition(left.Transition) == JoinTransition.Cut ? 0 : 0.4)) -
                 (right.TransitionSeconds ?? (NormalizedTransition(right.Transition) == JoinTransition.Cut ? 0 : 0.4))) < 1e-6 &&
        Math.Abs((left.AudioOffsetSeconds ?? 0) - (right.AudioOffsetSeconds ?? 0)) < 1e-6;

    private static JoinTransition NormalizedTransition(JoinTransition? value) => value ?? JoinTransition.Cut;

    private static string PartWords(ClipProposal.Part part, ClipProject project)
    {
        var words = ProjectClock.Build(project).Words;
        if (part.StartWord < 0 || part.EndWord >= words.Count || part.EndWord < part.StartWord) return "";
        var cut = project.Edits.CutWordIds.ToHashSet(StringComparer.Ordinal);
        var parts = new List<string>();
        for (var i = part.StartWord; i <= part.EndWord; i++)
        {
            var word = words[i];
            if (word.Kind == WordKind.Event || cut.Contains(word.Id)) continue;
            parts.Add(project.Edits.Corrections.GetValueOrDefault(word.Id, word.Text));
        }
        var text = string.Join(' ', parts).Trim();
        return text.Length <= 120 ? text : text[..119].TrimEnd() + "…";
    }

    private static string FormatJoin(ClipProposal.Part part)
    {
        var pieces = new List<string>();
        var transition = NormalizedTransition(part.Transition);
        if (transition != JoinTransition.Cut)
        {
            var name = transition switch
            {
                JoinTransition.Dissolve => "Dissolve",
                JoinTransition.DipBlack => "Dip to black",
                JoinTransition.DipWhite => "Dip to white",
                JoinTransition.Push => "Push",
                JoinTransition.Whip => "Whip",
                _ => transition.ToString(),
            };
            var seconds = (part.TransitionSeconds ?? 0.4).ToString("0.#", CultureInfo.InvariantCulture);
            pieces.Add($"{name} {seconds} s");
        }
        if (part.AudioOffsetSeconds is { } offset && Math.Abs(offset) > 1e-6)
        {
            var kind = offset < 0 ? "J-cut" : "L-cut";
            var sign = offset < 0 ? "−" : "+";
            pieces.Add($"{kind} {sign}{Math.Abs(offset).ToString("0.#", CultureInfo.InvariantCulture)} s");
        }
        return pieces.Count > 0 ? string.Join(" · ", pieces) : "Plain cut";
    }

    private static bool SamePending(IReadOnlyList<ClipAutopilotOperation> left, IReadOnlyList<ClipAutopilotOperation> right)
    {
        if (left.Count != right.Count) return false;
        static string Key(ClipAutopilotOperation op) => op.Action switch
        {
            ClipAutopilotAction.Rewrite rewrite => $"rewrite:{rewrite.Words.Start}:{rewrite.Words.Count}:{rewrite.Text}",
            ClipAutopilotAction.Music music => $"music:{music.Cue.Picked.Prompt}:{(music.Cue.Picked.TimelineShape is { } shape ? JsonSerializer.Serialize(shape, ProjectJsonContext.Default.ClipPlanMusicShape) : "")}",
            ClipAutopilotAction.Asset asset => $"asset:{asset.Kind}:{asset.Text}",
            _ => op.Id,
        };
        return left.Select(Key).SequenceEqual(right.Select(Key), StringComparer.Ordinal);
    }

    private static bool ProposalInputsMatch(ClipProject snapshot, ClipProject current) =>
        snapshot.Id == current.Id && SameValue(snapshot.Transcript, current.Transcript) &&
        SameValue(Unordered(snapshot.Edits with { ActiveClipId = current.Edits.ActiveClipId }), Unordered(current.Edits)) &&
        SameValue(snapshot.Media, current.Media) && SameValue(snapshot.Captions, current.Captions) &&
        SameValue(snapshot.ClipStyle, current.ClipStyle) && SameValue(snapshot.StyleKit, current.StyleKit) && SameValue(snapshot.ClipControls, current.ClipControls) &&
        SameValue(snapshot.MotionCues, current.MotionCues) && SameValue(snapshot.ClipEffects, current.ClipEffects) &&
        SameValue(snapshot.Music, current.Music) && SameValue(snapshot.Share.Captions, current.Share.Captions) &&
        SameValue(snapshot.VoiceLab, current.VoiceLab);

    private static ProjectEdits Unordered(ProjectEdits edits) => edits with
    {
        CutWordIds = [.. edits.CutWordIds.Order(StringComparer.Ordinal)],
        CutPauseIds = [.. edits.CutPauseIds.Order(StringComparer.Ordinal)],
    };

    private static bool SameValue<T>(T snapshot, T current) =>
        ReferenceEquals(snapshot, current) || JsonElement.DeepEquals(
            JsonSerializer.SerializeToElement(snapshot, typeof(T), ProjectJsonContext.Default),
            JsonSerializer.SerializeToElement(current, typeof(T), ProjectJsonContext.Default));
}
