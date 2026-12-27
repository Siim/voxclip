using System.Diagnostics;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using VoxClip.Core.Services.Speech;
using VoxClip.Core.Services.VoiceLab;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Services.LLM;

public sealed partial class AgentChatSession
{
    private static readonly JsonElement EmptyArguments = JsonElement.Parse("{}");
    private static readonly AgentChatJsonContext Wire = AgentChatJsonContext.Default;

    /// <summary>Returns true when every project input affecting <paramref name="clipId"/> (or the whole project when null) is unchanged.</summary>
    public static bool ClipInputsMatch(ClipProject snapshot, ClipProject current, string? clipId)
    {
        if (snapshot.SchemaVersion < 4 && current.SchemaVersion >= 4) snapshot = ContextDemoProject.UpgradeToV4(snapshot);
        if (current.SchemaVersion < 4 && snapshot.SchemaVersion >= 4) current = ContextDemoProject.UpgradeToV4(current);
        if (clipId is null) return ProposalInputsMatch(snapshot, current);
        if (snapshot.Id != current.Id || !SameValue(snapshot.Transcript, current.Transcript) ||
            !SameValue(snapshot.Media, current.Media) || !SameValue(snapshot.Captions, current.Captions) ||
            !SameValue(snapshot.StyleKit, current.StyleKit) || !SameValue(snapshot.Share.Captions, current.Share.Captions) ||
            !SameValue(snapshot.VoiceLab, current.VoiceLab) ||
            snapshot.Edits.PauseThresholdSeconds != current.Edits.PauseThresholdSeconds)
            return false;

        ClipStyle? ScopedClipStyle(ClipStyle? style) => style is null ? null : style with
        {
            CaptionPicks = style.CaptionPicks.Where(pair => pair.Key == clipId).ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal)
        };
        if (!SameValue(ScopedClipStyle(snapshot.ClipStyle), ScopedClipStyle(current.ClipStyle))) return false;
        if (!SameList(snapshot.ClipControls.Where(c => c.ClipId == clipId).ToArray(), current.ClipControls.Where(c => c.ClipId == clipId).ToArray())) return false;
        if (!SameList(snapshot.MotionCues.Where(m => m.ClipID == clipId).ToArray(), current.MotionCues.Where(m => m.ClipID == clipId).ToArray())) return false;
        var snapEffects = snapshot.ClipEffects.Where(e => EffectClipId(e) == clipId || EffectClipId(e) is null || EffectIsCensor(e)).ToArray();
        var currEffects = current.ClipEffects.Where(e => EffectClipId(e) == clipId || EffectClipId(e) is null || EffectIsCensor(e)).ToArray();
        if (snapEffects.Length != currEffects.Length || !snapEffects.Zip(currEffects).All(pair => JsonElement.DeepEquals(pair.First, pair.Second))) return false;
        if (!SameList(snapshot.Music.Where(m => m.ClipId == clipId || m.ClipId is null).ToArray(), current.Music.Where(m => m.ClipId == clipId || m.ClipId is null).ToArray())) return false;

        var snapshotClip = snapshot.Edits.Clips.FirstOrDefault(c => c.Id == clipId);
        var currentClip = current.Edits.Clips.FirstOrDefault(c => c.Id == clipId);
        if (!SameValue(snapshotClip, currentClip)) return false;
        if (snapshotClip is null) return true;

        var words = ProjectClock.Build(snapshot).Words;
        var clipWordIds = ClipWordIds(snapshotClip, words);
        var snapCutWords = snapshot.Edits.CutWordIds.Where(clipWordIds.Contains).ToHashSet(StringComparer.Ordinal);
        var currCutWords = current.Edits.CutWordIds.Where(clipWordIds.Contains).ToHashSet(StringComparer.Ordinal);
        if (!snapCutWords.SetEquals(currCutWords)) return false;

        var snapCorrections = snapshot.Edits.Corrections.Where(pair => clipWordIds.Contains(pair.Key)).ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal);
        var currCorrections = current.Edits.Corrections.Where(pair => clipWordIds.Contains(pair.Key)).ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal);
        if (snapCorrections.Count != currCorrections.Count || snapCorrections.Any(pair => !currCorrections.TryGetValue(pair.Key, out var value) || value != pair.Value)) return false;

        var snapEdges = (snapshot.Edits.CutEdges ?? new Dictionary<string, double>()).Where(pair => clipWordIds.Contains(pair.Key)).ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal);
        var currEdges = (current.Edits.CutEdges ?? new Dictionary<string, double>()).Where(pair => clipWordIds.Contains(pair.Key)).ToDictionary(pair => pair.Key, pair => pair.Value, StringComparer.Ordinal);
        if (snapEdges.Count != currEdges.Count || snapEdges.Any(pair => !currEdges.TryGetValue(pair.Key, out var value) || value != pair.Value)) return false;

        var clipPauseIds = ClipPauseIds(snapshotClip, snapshot, words);
        var snapCutPauses = snapshot.Edits.CutPauseIds.Where(clipPauseIds.Contains).ToHashSet(StringComparer.Ordinal);
        var currCutPauses = current.Edits.CutPauseIds.Where(clipPauseIds.Contains).ToHashSet(StringComparer.Ordinal);
        return snapCutPauses.SetEquals(currCutPauses);
    }

    private static bool ProposalInputsMatch(ClipProject snapshot, ClipProject current)
    {
        if (snapshot.SchemaVersion < 4 && current.SchemaVersion >= 4) snapshot = ContextDemoProject.UpgradeToV4(snapshot);
        if (current.SchemaVersion < 4 && snapshot.SchemaVersion >= 4) current = ContextDemoProject.UpgradeToV4(current);
        return snapshot.Id == current.Id && SameValue(snapshot.Transcript, current.Transcript) &&
            SameValue(Unordered(snapshot.Edits with { ActiveClipId = current.Edits.ActiveClipId }), Unordered(current.Edits)) &&
            SameValue(snapshot.Media, current.Media) && SameValue(snapshot.Captions, current.Captions) &&
            SameValue(snapshot.ClipStyle, current.ClipStyle) && SameValue(snapshot.StyleKit, current.StyleKit) && SameValue(snapshot.ClipControls, current.ClipControls) &&
            SameValue(snapshot.MotionCues, current.MotionCues) && SameValue(snapshot.ClipEffects, current.ClipEffects) &&
            SameValue(snapshot.Music, current.Music) && SameValue(snapshot.Share.Captions, current.Share.Captions) &&
            SameValue(snapshot.VoiceLab, current.VoiceLab);
    }

    private static string? EffectClipId(JsonElement effect) =>
        effect.ValueKind == JsonValueKind.Object && effect.TryGetProperty("clipId", out var prop) && prop.ValueKind == JsonValueKind.String ? prop.GetString() : null;

    private static bool EffectIsCensor(JsonElement effect) =>
        effect.ValueKind == JsonValueKind.Object && effect.TryGetProperty("kind", out var prop) && prop.ValueKind == JsonValueKind.String &&
        prop.GetString() is { } kind && ClipEffects.IsCensor(kind);

    private static string? EffectId(JsonElement effect) =>
        effect.ValueKind == JsonValueKind.Object && effect.TryGetProperty("id", out var prop) && prop.ValueKind == JsonValueKind.String ? prop.GetString() : null;

    private static HashSet<string> ClipWordIds(ClipRange clip, IReadOnlyList<TimedWord> words)
    {
        var result = new HashSet<string>(StringComparer.Ordinal);
        if (clip.PlayPartIndices(words) is not { } ranges) return result;
        foreach (var (start, end) in ranges)
            for (var index = start; index <= end && index < words.Count; index++)
                result.Add(words[index].Id);
        return result;
    }

    private static HashSet<string> ClipPauseIds(ClipRange clip, ClipProject project, IReadOnlyList<TimedWord> words)
    {
        var wordIds = ClipWordIds(clip, words);
        var pauses = ProjectClock.Build(project).Pauses(project.Edits.PauseThresholdSeconds);
        var result = new HashSet<string>(StringComparer.Ordinal);
        foreach (var pause in pauses)
            if (pause.AfterIndex >= 0 && pause.AfterIndex + 1 < words.Count &&
                (wordIds.Contains(words[pause.AfterIndex].Id) || wordIds.Contains(words[pause.AfterIndex + 1].Id)))
                result.Add(pause.Id);
        return result;
    }

    private static bool SameList<T>(IReadOnlyList<T> left, IReadOnlyList<T> right) =>
        left.Count == right.Count && left.Zip(right).All(pair => SameValue(pair.First, pair.Second));

    private static string? SingleTargetClipId(JsonElement arguments)
    {
        var proposals = arguments.ValueKind == JsonValueKind.Object &&
                        arguments.TryGetProperty("timelines", out var list) && list.ValueKind == JsonValueKind.Array && list.GetArrayLength() > 0
            ? list.EnumerateArray().ToArray()
            : [arguments];
        var targets = new HashSet<string>(StringComparer.Ordinal);
        foreach (var proposal in proposals)
        {
            if (proposal.ValueKind != JsonValueKind.Object) return null;
            if (proposal.TryGetProperty("newClip", out var newClip) && newClip.ValueKind == JsonValueKind.Object) return null;
            if (!proposal.TryGetProperty("clipId", out var clipId) || clipId.ValueKind != JsonValueKind.String || string.IsNullOrEmpty(clipId.GetString())) return null;
            targets.Add(clipId.GetString()!);
        }
        return targets.Count == 1 ? targets.First() : null;
    }

    private static string ClipLabel(string? clipId, ClipProject project)
    {
        if (clipId is not null)
        {
            for (var index = 0; index < project.Edits.Clips.Count; index++)
                if (project.Edits.Clips[index].Id == clipId) return $"Clip {index + 1}";
        }
        return "another clip";
    }

    private string IsolationRefusal(string? targetClipId, string excludingRequestId, ClipProject project)
    {
        lock (gate)
        {
            if (targetClipId is not null && scheduler.ActiveOwner(targetClipId, excludingRequestId) is not null)
                return $"Another request is working on {ClipLabel(targetClipId, project)}. Ask again after it finishes.";
            if (scheduler.ActiveClips(excludingRequestId).FirstOrDefault() is { } otherClip)
                return $"Another request is working on {ClipLabel(otherClip, project)}. Ask again after it finishes.";
        }
        return "Another request is working on another clip. Ask again after it finishes.";
    }

    private bool HasOtherActive(string requestId)
    {
        lock (gate) return requestId.Length > 0 && scheduler.HasOtherActive(requestId);
    }

    private IReadOnlyList<string> ActiveOtherClips(string requestId)
    {
        lock (gate) return scheduler.ActiveClips(requestId);
    }

    /// <summary>Holds a proposal to the clip its run owns while other requests run. A revision of the one change the run is
    /// aimed at (<c>aim</c>) is held to that change's clip, not to the clip its turn moved to since.</summary>
    private void RequireClipIsolation(Run run, JsonElement arguments, string? revision, AgentAim? aim, ClipProject project)
    {
        if (!HasOtherActive(run.RequestId)) return;
        if (run.Scope is not AgentChatScope.Clip(var ownedClipId))
            throw new HarnessException(IsolationRefusal(null, run.RequestId, project));
        var proposals = arguments.ValueKind == JsonValueKind.Object &&
                        arguments.TryGetProperty("timelines", out var list) && list.ValueKind == JsonValueKind.Array && list.GetArrayLength() > 0
            ? list.EnumerateArray().ToArray()
            : [arguments];
        foreach (var proposal in proposals)
        {
            if (proposal.ValueKind == JsonValueKind.Object && proposal.TryGetProperty("newClip", out var newClip) && newClip.ValueKind == JsonValueKind.Object)
                throw new HarnessException(IsolationRefusal(null, run.RequestId, project));
            var target = proposal.ValueKind == JsonValueKind.Object && proposal.TryGetProperty("clipId", out var clipProp) && clipProp.ValueKind == JsonValueKind.String
                ? clipProp.GetString() : null;
            if (target != ownedClipId)
                throw new HarnessException(IsolationRefusal(target, run.RequestId, project));
        }
        if (revision is not null && project.AgentThread?.Turns.FirstOrDefault(item => item.Id == revision) is { } revisedTurn)
        {
            // A revision never lands on a turn that still runs, which would lose its row (checked again on the live project).
            AgentChatScheduler.Entry? owner;
            lock (gate) owner = scheduler.Running.FirstOrDefault(entry => entry.TurnId == revision && entry.Id != run.RequestId);
            if (owner is not null) throw new HarnessException(IsolationRefusal(owner.Scope.TargetClipId, run.RequestId, project));
            var revisedScope = AgentChatScope.Resolve(aim is { Kind: AgentAimKind.Change } && aim.TurnId == revision
                ? new AgentRequest("", [], aim) : revisedTurn.Request, project);
            if (revisedScope != new AgentChatScope.Clip(ownedClipId))
                throw new HarnessException(IsolationRefusal(revisedScope.TargetClipId, run.RequestId, project));
        }
    }

    private void RequireClipIsolation(Run run, IEnumerable<AgentChange> changes, ClipProject live, ClipProject candidate)
    {
        if (!HasOtherActive(run.RequestId)) return;
        if (run.Scope is not AgentChatScope.Clip(var ownedClipId))
            throw new HarnessException(IsolationRefusal(null, run.RequestId, live));
        var otherClips = ActiveOtherClips(run.RequestId);
        var words = ProjectClock.Build(live).Words;
        var protectedWords = new List<(string ClipId, HashSet<string> Words, HashSet<string> Pauses)>();
        foreach (var otherId in otherClips)
        {
            if (live.Edits.Clips.FirstOrDefault(c => c.Id == otherId) is { } clip)
                protectedWords.Add((otherId, ClipWordIds(clip, words), ClipPauseIds(clip, live, words)));
        }
        foreach (var change in changes)
        {
            // A change's other versions are held to the run's clip as its applied patch is (#114 versions).
            foreach (var patch in change.Patch.Concat(change.Alternates?.SelectMany(alternate => alternate.Patch) ?? []))
            {
                if (AgentPatchPath.Tokens(patch.Path) is not { Length: > 0 } tokens) continue;
                var first = tokens[0];
                if (first.Member) continue;
                switch (first.Name)
                {
                    case "clipStyle":
                        if (tokens.Length >= 3 && !tokens[1].Member && tokens[1].Name == "captionPicks" && !tokens[2].Member)
                        {
                            if (tokens[2].Name != ownedClipId)
                                throw new HarnessException(IsolationRefusal(tokens[2].Name, run.RequestId, live));
                        }
                        else if (live.ClipStyle is null && candidate.ClipStyle is { } afterStyle &&
                                 afterStyle.CaptionPicks.Keys.All(key => key == ownedClipId))
                            break;
                        else
                            throw new HarnessException(IsolationRefusal(null, run.RequestId, live));
                        break;
                    case "edits":
                        if (tokens.Length >= 3 && !tokens[1].Member && tokens[1].Name == "clips" && tokens[2].Member && tokens[2].Name != ownedClipId)
                            throw new HarnessException(IsolationRefusal(tokens[2].Name, run.RequestId, live));
                        if (tokens.Length == 2 && !tokens[1].Member && tokens[1].Name == "cutWordIds")
                        {
                            var before = JsonStringSet(patch.Before);
                            var after = JsonStringSet(patch.After);
                            before.SymmetricExceptWith(after);
                            foreach (var item in protectedWords)
                                if (before.Overlaps(item.Words))
                                    throw new HarnessException(IsolationRefusal(item.ClipId, run.RequestId, live));
                        }
                        if (tokens.Length == 2 && !tokens[1].Member && tokens[1].Name == "cutPauseIds")
                        {
                            var before = JsonStringSet(patch.Before);
                            var after = JsonStringSet(patch.After);
                            before.SymmetricExceptWith(after);
                            foreach (var item in protectedWords)
                                if (before.Overlaps(item.Pauses))
                                    throw new HarnessException(IsolationRefusal(item.ClipId, run.RequestId, live));
                        }
                        if (tokens.Length == 3 && !tokens[1].Member && tokens[1].Name is "corrections" or "cutEdges" && !tokens[2].Member)
                        {
                            var wordId = tokens[2].Name;
                            foreach (var item in protectedWords)
                                if (item.Words.Contains(wordId))
                                    throw new HarnessException(IsolationRefusal(item.ClipId, run.RequestId, live));
                        }
                        break;
                    case "clipControls":
                        if (tokens.Length >= 2 && tokens[1].Member && tokens[1].Name != ownedClipId)
                            throw new HarnessException(IsolationRefusal(tokens[1].Name, run.RequestId, live));
                        break;
                    case "clipEffects":
                        if (tokens.Length >= 2 && tokens[1].Member)
                        {
                            var id = tokens[1].Name;
                            var clip = candidate.ClipEffects.Where(e => EffectId(e) == id).Select(EffectClipId).FirstOrDefault()
                                ?? live.ClipEffects.Where(e => EffectId(e) == id).Select(EffectClipId).FirstOrDefault()
                                ?? EffectClipId(patch.After) ?? EffectClipId(patch.Before);
                            if (clip != ownedClipId)
                                throw new HarnessException(IsolationRefusal(clip, run.RequestId, live));
                        }
                        break;
                    case "motionCues":
                        if (tokens.Length >= 2 && tokens[1].Member)
                        {
                            var id = tokens[1].Name;
                            var clip = candidate.MotionCues.FirstOrDefault(m => m.Id == id)?.ClipID
                                ?? live.MotionCues.FirstOrDefault(m => m.Id == id)?.ClipID
                                ?? JsonStringProp(patch.After, "clipID") ?? JsonStringProp(patch.Before, "clipID");
                            if (clip != ownedClipId)
                                throw new HarnessException(IsolationRefusal(clip, run.RequestId, live));
                        }
                        break;
                    case "music":
                        if (tokens.Length >= 2 && tokens[1].Member)
                        {
                            var id = tokens[1].Name;
                            var clip = candidate.Music.FirstOrDefault(m => m.Id == id)?.ClipId
                                ?? live.Music.FirstOrDefault(m => m.Id == id)?.ClipId
                                ?? JsonStringProp(patch.After, "clipId") ?? JsonStringProp(patch.Before, "clipId");
                            if (clip != ownedClipId)
                                throw new HarnessException(IsolationRefusal(clip, run.RequestId, live));
                        }
                        break;
                    case "voiceLab":
                        if (tokens.Length == 2 && !tokens[1].Member && tokens[1].Name == "cleanAudio" &&
                            patch.Before.ValueKind == JsonValueKind.Null && JsonStringProp(patch.After, "mode") == "off")
                            break;
                        throw new HarnessException(IsolationRefusal(null, run.RequestId, live));
                    default:
                        throw new HarnessException(IsolationRefusal(null, run.RequestId, live));
                }
            }
        }
    }

    private static HashSet<string> JsonStringSet(JsonElement element)
    {
        var result = new HashSet<string>(StringComparer.Ordinal);
        if (element.ValueKind != JsonValueKind.Array) return result;
        foreach (var item in element.EnumerateArray())
            if (item.ValueKind == JsonValueKind.String && item.GetString() is { } text) result.Add(text);
        return result;
    }

    private static string? JsonStringProp(JsonElement element, string name) =>
        element.ValueKind == JsonValueKind.Object && element.TryGetProperty(name, out var prop) && prop.ValueKind == JsonValueKind.String ? prop.GetString() : null;

    /// <summary>The editor rebuilds cuts from sets, so their order carries no meaning.</summary>
    private static ProjectEdits Unordered(ProjectEdits edits) => edits with
    {
        CutWordIds = [.. edits.CutWordIds.Order(StringComparer.Ordinal)],
        CutPauseIds = [.. edits.CutPauseIds.Order(StringComparer.Ordinal)],
    };

    /// <summary>A revision replaces its aimed row, so the row must still be as it was when the turn took aim: one kept,
    /// chosen or undone meanwhile is the creator's decision, and the revision is refused with no change (#114 T4).</summary>
    private static void RequireAimedChange(AgentChange? expected, AgentAim? aim, ClipProject project)
    {
        if (aim?.ChangeId is null) return;
        if (expected is null || AimedChange(aim, project) is not { } current || !SameValue(expected, current))
            throw new HarnessException(AgentTurns.StaleRevision);
    }

    private static bool SameValue<T>(T snapshot, T current) =>
        ReferenceEquals(snapshot, current) || JsonElement.DeepEquals(
            JsonSerializer.SerializeToElement(snapshot, typeof(T), ProjectJsonContext.Default),
            JsonSerializer.SerializeToElement(current, typeof(T), ProjectJsonContext.Default));

    private async Task<ClipProject?> PerformAsync(AgentChatReply.Call call, Run run, ClipProject expectedProposalInputs,
        CancellationToken ct, bool advanceOnRead = false)
    {
        var bounds = ToolBounds(run);
        var stopwatch = Stopwatch.StartNew();
        var snapshot = Project;
        var candidate = snapshot;
        var turn = run.Turn;
        JsonObject output;
        var appliedProposal = false;
        var ok = false;
        string? scopedClipForStale = null;
        ClipProject? committed = null;
        ClipProject? saved = null;
        var proposalHandled = false;
        try
        {
            // Scene plan package 5: Windows lists no scene or music tool. While the switch is on, a call to one is checked as on
            // the Mac and hears that graphics need the Mac app; off, it is an unknown tool, as before.
            if (scenes && SceneToolArguments.Names.Contains(call.Tool))
            {
                SceneToolArguments.Check(call.Tool, JsonSerializer.SerializeToElement(call.Args, Wire.JsonObject));
                throw new HarnessException(SceneToolArguments.NeedsMacText);
            }
            if (!HarnessToolDefinition.AgentTools.TryGetValue(call.Tool, out var tool)) throw new HarnessException($"Unknown tool: {call.Tool}");
            if (tool == HarnessTool.ProposeTimeline && Mode == AgentMode.AskFirst) throw new HarnessException("Waiting for Go.");
            var arguments = JsonSerializer.SerializeToElement(call.Args, Wire.JsonObject);
            var timeline = tool == HarnessTool.ProposeTimeline ? HarnessChatTools.Timeline(arguments) : default;
            if (tool == HarnessTool.ProposeTimeline && run.Scope is AgentChatScope.Clip(var ownedClip) && SingleTargetClipId(timeline.Arguments) == ownedClip)
                scopedClipForStale = ownedClip;
            if (tool == HarnessTool.ProposeTimeline && !ClipInputsMatch(expectedProposalInputs, snapshot, scopedClipForStale))
                throw new HarnessException("stale: the words changed");
            if (tool == HarnessTool.ProposeTimeline)
            {
                RequireClipIsolation(run, timeline.Arguments, timeline.Revises, bounds.Aim, snapshot);
                AgentAimBounds.Require(bounds.Aim, bounds.Range, snapshot, timeline.Arguments, timeline.Revises, turn.Request.StyleKit is not null);
                foreach (var list in timeline.Alternates)
                    foreach (var alt in list)
                    {
                        // A version is held to the run's clip as the main timeline is (#112 isolation, #114 versions).
                        RequireClipIsolation(run, alt.Timeline, timeline.Revises, bounds.Aim, snapshot);
                        AgentAimBounds.Require(bounds.Aim, bounds.Range, snapshot, alt.Timeline, timeline.Revises, turn.Request.StyleKit is not null);
                    }
                var hasAlternates = timeline.Alternates.Any(list => list.Count > 0);
                if (hasAlternates && bounds.Aim?.Kind != AgentAimKind.Change && turn.Changes.Any(item => item.HasAlternates))
                    throw new HarnessException("Offer alternates on at most one change per turn.");
            }
            var aim = tool == HarnessTool.ProposeTimeline && bounds.Aim?.Kind == AgentAimKind.Change ? bounds.Aim : null;
            var revision = aim?.TurnId ?? timeline.Revises;
            // The project without the revised turn or change, where its revision is proposed. The tool runs on the snapshot's
            // basis; the proposal is then applied again on the live project's, so a note or hand edit saved during the await survives.
            ClipProject RevisionBasis(ClipProject source)
            {
                if (revision is null) return source;
                var basis = AgentTurns.Undo(source, AgentTurns.PlanUndo(source, revision, aim?.ChangeId), pinned: PinnedTurnIds);
                var existing = basis.Edits.Clips.Select(clip => clip.Id).ToHashSet(StringComparer.Ordinal);
                var targets = HarnessTimeline.ReadSeries(timeline.Arguments).Select(intent => intent.Proposal.Target.ClipId).ToHashSet(StringComparer.Ordinal);
                var removed = source.Edits.Clips.Where(clip => !existing.Contains(clip.Id)).ToArray();
                var discarded = removed.Where(clip => !targets.Contains(clip.Id)).ToArray();
                if (discarded.Length > 0)
                {
                    var windows = StoryClips.LipsyncWindows(source).ToArray();
                    var words = windows.Length == 0 ? [] : ProjectClock.Build(source).Words;
                    if (discarded.Any(clip => source.VoiceLab.WholeClipRevoices?.Any(record => record.ClipId == clip.Id) == true ||
                        windows.Length > 0 && StoryClips.Times(clip, words).Any(span => windows.Any(window => StoryClips.Overlaps(span, window)))))
                        throw new HarnessException("Revising this turn would remove a clip with paid voice work. Propose a new clip instead.");
                }
                // A restored clip goes back in its place, after the clip that came before it.
                var clips = basis.Edits.Clips.ToList();
                var all = source.Edits.Clips;
                for (var index = 0; index < all.Count; index++)
                {
                    if (existing.Contains(all[index].Id) || !targets.Contains(all[index].Id)) continue;
                    var previous = all.Take(index).LastOrDefault(earlier => clips.Any(clip => clip.Id == earlier.Id));
                    clips.Insert(previous is null ? 0 : clips.FindIndex(clip => clip.Id == previous.Id) + 1, all[index]);
                }
                return clips.Count == basis.Edits.Clips.Count ? basis : basis with { Edits = basis.Edits with { Clips = clips } };
            }
            // Checked on the snapshot and again on the live project inside the commit gate: another clip's turn, or the
            // creator's Keep on the card, can land while the tool call awaits.
            void RequireRevisable(ClipProject source)
            {
                if (revision is null) return;
                var original = source.AgentThread?.Turns.FirstOrDefault(item => item.Id == revision);
                if (aim is not null && ((timeline.Revises is not null && timeline.Revises != revision) || original?.RevisionOf == turn.Id))
                    throw new HarnessException("Revise only the aimed change once per request.");
                if (aim is null && original?.IsPending != true)
                    throw new HarnessException($"Turn {revision[1..]} is already kept. Propose a new change instead.");
                // One guard: the aimed row must still be as it was when the turn took aim (#114 T4).
                RequireAimedChange(bounds.AimedChange, aim, source);
            }
            RequireRevisable(snapshot);
            // The revision's new effects and cues take the aimed change's ids; others get ids outside it. A proposal that
            // revises nothing never lands on another item by its number, and its text replaces the same text this turn added.
            Func<IReadOnlyList<ClipAutopilotOperation>, ClipProject, IReadOnlyList<ClipAutopilotOperation>>? RevisionIds(ClipProject applied, ClipProject without) =>
                revision is not null && aim?.ChangeId is { } changeId && applied.AgentThread?.Turns.FirstOrDefault(item => item.Id == revision)?
                    .Changes.FirstOrDefault(change => change.Id == changeId) is { } original
                    ? AgentChangeContext.RevisionIds(original, without, applied)
                    : revision is null ? AgentChangeContext.ProposalIds(AgentChangeContext.AddedEffects(turn, applied)) : null;
            var basis = RevisionBasis(snapshot);
            var result = await HarnessTools.Call(tool, arguments, basis, sharedRoot, projectPath, cache, decodeFrames, music, check, LiveContext.CapLeft, ct: ct,
                styleKit: turn.Request.StyleKit, revisionIds: RevisionIds(snapshot, basis));
            if (IsStopped(run) || ct.IsCancellationRequested) return null;
            if (tool == HarnessTool.ProposeTimeline)
            {
                bounds = ToolBounds(run);
                turn = run.Turn;
            }
            lock (commitGate)
            {
                // A stop can land while this call waits behind another clip's save.
                if (IsStopped(run) || ct.IsCancellationRequested) return null;
                var live = Project;
                if (tool == HarnessTool.ProposeTimeline && !ClipInputsMatch(snapshot, live, scopedClipForStale))
                    throw new HarnessException("stale: the words changed");
                if (tool == HarnessTool.ProposeTimeline)
                {
                    var currentAim = bounds.Aim?.Kind == AgentAimKind.Change ? bounds.Aim : null;
                    if (currentAim != aim) throw new HarnessException("The aimed change moved. Try the proposal again.");
                    RequireClipIsolation(run, timeline.Arguments, revision, aim, live);
                    AgentAimBounds.Require(bounds.Aim, bounds.Range, live, timeline.Arguments, revision, turn.Request.StyleKit is not null);
                    foreach (var list in timeline.Alternates)
                        foreach (var alt in list)
                        {
                            RequireClipIsolation(run, alt.Timeline, revision, aim, live);
                            AgentAimBounds.Require(bounds.Aim, bounds.Range, live, alt.Timeline, revision, turn.Request.StyleKit is not null);
                        }
                }
                RequireRevisable(live);
                candidate = live;
                basis = RevisionBasis(live);
                output = result.Fields;
                var refusal = AgentChatPrompt.String((output["refusals"] as JsonArray)?.LastOrDefault()?["reason"]);
                if (revision is not null && refusal is not null) throw new HarnessException(refusal);
                var firstOffer = turn.Offers.Count;
                if (result.Proposal is { } wire)
                {
                    var priorChangesCount = turn.Changes.Count;
                    (candidate, turn) = Apply(HarnessProposal.Read(JsonSerializer.SerializeToElement(wire, Wire.JsonObject)), result, output, basis, candidate, turn, revision, run,
                        aim?.ChangeId, RevisionIds(candidate, basis));
                    // A revision of one aimed change is judged by that change, not by its turn's other ones on other clips.
                    var appliedChanges = (revision is null
                        ? turn.Changes.Skip(priorChangesCount)
                        : (candidate.AgentThread?.Turns.FirstOrDefault(item => item.Id == revision)?.Changes ?? [])
                            .Where(change => aim?.ChangeId is not { } aimed || change.Id == aimed)).ToList();
                    if (revision is not null && AgentTurns.Change(live, candidate, "isolation", "isolation", "isolation") is { } delta)
                        appliedChanges.Add(delta);
                    RequireClipIsolation(run, appliedChanges, live, candidate);
                }
                if (tool == HarnessTool.Offer)
                {
                    var offer = AgentOfferCatalog.Make($"{turn.Id}-o{turn.Offers.Count + 1}", output, candidate);
                    turn = turn with { Offers = [.. turn.Offers, offer] };
                    output = QuoteResult(offer);
                }
                if (tool == HarnessTool.Check)
                {
                    turn = turn with { Check = ReadCheck(output["checks"]) };
                    run.Checked = (live with { AgentThread = null }, arguments.GetProperty("clipId").GetString()!,
                        HarnessChatTools.Strings(arguments, "targets", 8, 32));
                }
                if (tool == HarnessTool.PointTo && output["label"] is not null)
                {
                    var link = new AgentLink(output["panel"]!.GetValue<string>(), output["label"]!.GetValue<string>(), AgentChatPrompt.String(output["target"]));
                    turn = turn with { Links = [.. turn.Links ?? [], link] };
                }
                if (tool == HarnessTool.ReadFrames)
                {
                    var waiting = run.Images.Count;
                    run.Images = [.. run.Images, .. (result.Frames ?? []).Take(4).Select(frame => new LlmImage($"Source frame at {frame.Actual} seconds",
                        "image/jpeg", Convert.FromBase64String(frame.Jpeg), 0, 0))];
                    if (run.Images.Count > waiting) run.WaitingLooks.Add(output);
                }
                if (tool == HarnessTool.ProposeTimeline)
                {
                    output.Remove("pricedActions");
                    if (turn.Offers.Count > firstOffer)
                        output["offers"] = new JsonArray(turn.Offers.Skip(firstOffer).Select(QuoteResult).ToArray());
                }
                if (refusal is not null || run.RefusedTool == call.Tool)
                {
                    run.Refusal = refusal;
                    run.RefusedTool = refusal is null ? null : call.Tool;
                }
                ok = refusal is null;
                appliedProposal = result.Proposal is not null && candidate != live;
                var okDigest = string.Concat(AgentChatPrompt.Text(output).EnumerateRunes().Take(240).Select(rune => rune.ToString()));
                turn = turn with { Steps = [.. turn.Steps, new(call.Tool, ok, okDigest, (int)Math.Min(int.MaxValue, stopwatch.ElapsedMilliseconds))] };
                run.Results.Add((JsonNode)new JsonObject { ["tool"] = call.Tool, ["args"] = call.Args.DeepClone(), ["result"] = output, ["ok"] = ok });
                if (appliedProposal)
                {
                    ClipProject previous;
                    lock (gate)
                    {
                        var thread = candidate.AgentThread ?? new AgentThread(ThreadIdLocked, ModeLocked, []);
                        if (thread.Turns.FirstOrDefault(existing => existing.Id == turn.Id) is { } current)
                        {
                            var offers = current.Offers.ToDictionary(offer => offer.Id);
                            turn = turn with { Events = current.Events, Offers = turn.Offers.Select(offer => offers.GetValueOrDefault(offer.Id) ?? offer).ToArray() };
                        }
                        previous = project;
                        committed = RecordRowLocked(turn, candidate with { AgentThread = thread }, thread.Id);
                        if (SaveProposal is null)
                        {
                            project = committed;
                            projectRevision++;
                        }
                    }
                    if (SaveProposal is { } saveProposal)
                    {
                        saved = saveProposal(committed);
                        lock (gate)
                        {
                            if (saved is not null)
                            {
                                if (!ReferenceEquals(project, saved))
                                {
                                    project = saved;
                                    projectRevision++;
                                }
                            }
                            else if (ReferenceEquals(project, committed))
                            {
                                project = previous;
                                projectRevision++;
                            }
                        }
                        if (saved is null)
                        {
                            // The project refused the save, so the edit never happened: tell the model so.
                            ok = false;
                            output = new JsonObject { ["refusal"] = ProposalNotSaved };
                            run.Refusal = ProposalNotSaved;
                            run.RefusedTool = call.Tool;
                            var steps = turn.Steps.ToArray();
                            steps[^1] = steps[^1] with { Ok = false, Digest = ProposalNotSaved };
                            turn = run.Turn with { Steps = steps };
                            run.Results[^1] = new JsonObject { ["tool"] = call.Tool, ["args"] = call.Args.DeepClone(), ["result"] = output, ["ok"] = false };
                            appliedProposal = false;
                        }
                    }
                    else
                    {
                        saved = committed;
                    }
                    proposalHandled = true;
                }
            }
        }
        catch (Exception error)
        {
            if (IsStopped(run) || ct.IsCancellationRequested) return null;
            turn = run.Turn;
            var refusal = error switch
            {
                HarnessException => error.Message,
                AgentTurnException { Error: AgentTurnError.OutsideAim } => AgentAimBounds.ChangeRefusal,
                _ => "The change was refused.",
            };
            run.Refusal = refusal;
            run.RefusedTool = call.Tool;
            output = new() { ["refusal"] = refusal };
            var errDigest = string.Concat(AgentChatPrompt.Text(output).EnumerateRunes().Take(240).Select(rune => rune.ToString()));
            turn = turn with { Steps = [.. turn.Steps, new(call.Tool, false, errDigest, (int)Math.Min(int.MaxValue, stopwatch.ElapsedMilliseconds))] };
            run.Results.Add((JsonNode)new JsonObject { ["tool"] = call.Tool, ["args"] = call.Args.DeepClone(), ["result"] = output, ["ok"] = false });
        }

        if (proposalHandled)
        {
            // The run holds the committed turn before anyone is told, and an observer that throws changes nothing
            // (#114 decision 4, r17 R14).
            run.Turn = turn;
            Notify(OnChange);
        }
        else
        {
            saved = Save(turn, candidate: null, appliedProposal: false);
        }
        run.Turn = turn;
        if (advanceOnRead && ok && call.Tool.StartsWith("read_", StringComparison.Ordinal))
            return ClipInputsMatch(snapshot, candidate, run.Scope.TargetClipId) ? saved : snapshot;
        return appliedProposal ? saved : null;
    }

    private const string ProposalNotSaved = "This change couldn't be saved, so it wasn't made.";

    private AgentTurn AppendReviewChange(ClipProject before, ClipProject after, string label, string? check, AgentTurn turn)
    {
        var change = AgentTurns.Change(before, after, $"{turn.Id}-c{turn.Changes.Count + 1}", label, "Agent edit", turn.Id);
        if (change is null) return turn;
        var review = check is not null && Mode != AgentMode.Claude ? AgentReviewState.NeedsYou : AgentReviewState.Applied;
        return turn with { Changes = [.. turn.Changes, change with { Check = check, Review = review, Version = 1 }] };
    }

    private AgentTurn AppendPartReviewChanges(ClipProject before, ClipProject after, string clipId, string label,
        IReadOnlyDictionary<string, string> checks, AgentTurn turn)
    {
        var clip = after.Edits.Clips.First(candidate => candidate.Id == clipId);
        var parts = clip.PlayParts;
        var pending = Enumerable.Range(0, parts.Count).Where(index => checks.ContainsKey(PartKey(index))).ToArray();
        var priorParts = before.Edits.Clips.FirstOrDefault(candidate => candidate.Id == clipId)?.Parts ?? [];
        var survivingIds = parts.Select(part => part.Id).Intersect(priorParts.Select(part => part.Id)).ToHashSet();
        (string?, string?) Slot(IReadOnlyList<ClipPart> arrangement, int index) => (
            arrangement.Take(index).LastOrDefault(part => survivingIds.Contains(part.Id))?.Id,
            arrangement.Skip(index + 1).FirstOrDefault(part => survivingIds.Contains(part.Id))?.Id);
        var priorSlots = priorParts.Select((part, index) => (Part: part, Slot: Slot(priorParts, index))).ToArray();
        var unmatched = priorSlots.Where(prior => !survivingIds.Contains(prior.Part.Id)).ToArray();
        var words = ProjectClock.Build(after).Words;
        var order = words.Select((word, index) => (word.Id, index)).ToDictionary(word => word.Id, word => word.index);
        var staged = parts.Cast<ClipPart?>().ToArray();
        var checkpoints = new List<(ClipProject Snapshot, string? Check)>();

        foreach (var index in pending)
        {
            var part = parts[index];
            var proposedSlot = Slot(parts, index);
            var matching = priorSlots.FirstOrDefault(prior => prior.Part.Id == part.Id);
            if (matching.Part is { } priorPart)
            {
                staged[index] = priorPart == part || matching.Slot == proposedSlot ? priorPart : null;
                continue;
            }
            var candidates = unmatched.Where(prior => prior.Slot == proposedSlot).Select(prior => prior.Part).ToArray();
            var overlapping = candidates.Where(prior => order[prior.StartWordId] <= order[part.EndWordId] &&
                order[part.StartWordId] <= order[prior.EndWordId]).ToArray();
            if (overlapping.Length > 1) return AppendCombined();
            staged[index] = overlapping.FirstOrDefault() ??
                (priorParts.Count == parts.Count && unmatched.Length == 1 ? candidates.FirstOrDefault() : null);
        }
        // Replacements sharing a slot must keep the old parts' order; otherwise Undo could restore one at the wrong end.
        var lastInSlot = new Dictionary<(string?, string?), int>();
        foreach (var index in pending)
        {
            if (staged[index] is not { } prior || prior.Id == parts[index].Id) continue;
            var priorIndex = priorParts.Select((part, position) => (part.Id, position)).First(entry => entry.Id == prior.Id).position;
            var key = Slot(parts, index);
            if (lastInSlot.TryGetValue(key, out var last) && last >= priorIndex) return AppendCombined();
            lastInSlot[key] = priorIndex;
        }

        if (!Capture(checks.GetValueOrDefault("clip"))) return AppendCombined();
        foreach (var index in pending)
        {
            staged[index] = parts[index];
            if (!Capture(checks[PartKey(index)])) return AppendCombined();
        }
        var previous = before;
        foreach (var (snapshot, check) in checkpoints)
        {
            turn = AppendReviewChange(previous, snapshot, label, check, turn);
            previous = snapshot;
        }
        return turn;

        AgentTurn AppendCombined() => AppendReviewChange(before, after, label,
            checks.GetValueOrDefault("clip") ?? checks[PartKey(pending[0])], turn);

        bool Capture(string? reason)
        {
            var subset = staged.OfType<ClipPart>().ToArray();
            if (subset.Length == 0 && reason is null) return true;
            var snapshot = after;
            if (!subset.SequenceEqual(parts))
            {
                var range = clip with
                {
                    StartWordId = subset.MinBy(part => order[part.StartWordId])?.StartWordId ?? clip.StartWordId,
                    EndWordId = subset.MaxBy(part => order[part.EndWordId])?.EndWordId ?? clip.EndWordId,
                    Parts = subset.Length > 1 ? subset : null,
                    Kind = subset.Length > 1 ? clip.Kind : null,
                    LeadInSeconds = subset.FirstOrDefault()?.StartWordId == parts[0].StartWordId ? clip.LeadInSeconds : null,
                };
                if (!StoryClips.Valid(range, words)) return false;
                snapshot = after with { Edits = after.Edits with { Clips = after.Edits.Clips.Select(candidate => candidate.Id == clipId ? range : candidate).ToArray() } };
            }
            checkpoints.Add((snapshot, reason));
            return true;
        }
    }

    private static string PartKey(int index) => $"part-{index.ToString(CultureInfo.InvariantCulture)}";

    private (ClipProject Project, AgentTurn Turn) Apply(HarnessProposal proposal, HarnessResult result, JsonObject fields, ClipProject basis,
        ClipProject live, AgentTurn turn, string? revision, Run run, string? replacingChangeId,
        Func<IReadOnlyList<ClipAutopilotOperation>, ClipProject, IReadOnlyList<ClipAutopilotOperation>>? ids)
    {
        var refused = (fields["refusals"] as JsonArray ?? []).Select(refusal => refusal?["timelineIndex"]?.GetValue<int>()).ToHashSet();
        var labels = fields["labels"] as JsonArray ?? [];
        var targets = new List<string>();
        fields["changes"] = new JsonArray();
        var priorChanges = turn.Changes.Count;
        var edited = basis;
        string? revisionCheck = null;
        IReadOnlyList<AgentChangeAlternate>? revisionAlternates = null;
        string? revisionChosenAlternate = null;
        var revisionOffers = new List<AgentOffer>();
        var revisionRanges = new List<(string ClipId, IReadOnlyDictionary<string, string> Checks)>();
        var intents = proposal.Timelines;
        for (var index = 0; index < intents.Count; index++)
        {
            if (refused.Contains(index)) continue;
            var previousChangeCount = turn.Changes.Count;
            var single = proposal.PinTimeline(index, edited);
            var transcript = proposal.RecordingKeyAt(index) is { } key ? HarnessRecording.CachedTranscript(key, cache ?? DataLocations.Resolve().Cache) : null;
            var target = proposal.ClipIdAt(index);
            var checks = result.ReviewChecks is { } allChecks && index < allChecks.Count ? allChecks[index] : null;
            var alternates = result.Alternates is { } allAlternates && index < allAlternates.Count ? allAlternates[index] : null;
            if (alternates is { Count: > 0 })
            {
                var mainReview = single.Review(edited, sharedRoot, recordingTranscript: transcript, preparedMusic: result.PreparedMusic,
                    styleKit: turn.Request.StyleKit, ids: ids, asVersion: true);
                var mainLabel = index < labels.Count ? AgentChatPrompt.String(labels[index]) : null;
                var mainChecks = checks ?? new Dictionary<string, string>();
                var versions = new List<AgentAlternates.VersionInput>
                {
                    new(proposal.ParsedTimelineAt(index), mainReview.Project, mainReview.Pending, mainLabel, mainChecks)
                };
                foreach (var alt in alternates)
                {
                    var altProposal = new HarnessProposal([alt.Timeline], edited);
                    var altTranscript = alt.Timeline.RecordingKey is { } altKey
                        ? HarnessRecording.CachedTranscript(altKey, cache ?? DataLocations.Resolve().Cache) : null;
                    var altReview = altProposal.ReviewForClip(edited, sharedRoot, target, 0, altTranscript, preparedMusic: result.PreparedMusic,
                        styleKit: turn.Request.StyleKit, ids: ids, asVersion: true);
                    versions.Add(new(alt.Timeline, altReview.Project, altReview.Pending, alt.Label, alt.Checks));
                }
                var slot = AgentAlternates.Validate(versions, edited, target);
                var cardLabel = mainLabel ?? AgentAlternates.DefaultCardLabel(slot);
                var built = new List<AgentChangeAlternate>();
                var claudeCandidates = new List<AgentAlternates.ClaudeCandidate>();
                var nextOfferNumber = turn.Offers.Count + revisionOffers.Count;
                for (var vIndex = 0; vIndex < versions.Count; vIndex++)
                {
                    var version = versions[vIndex];
                    var letter = AgentAlternates.Letters[vIndex];
                    var versionLabel = AgentAlternates.VersionLabel(version, versions, slot, edited, target, isMain: vIndex == 0);
                    var versionPatch = AgentTurns.Change(edited, version.Project, "alt", versionLabel, "Agent edit")?.Patch ?? [];
                    var versionCheck = version.Checks.OrderBy(pair => pair.Key, StringComparer.Ordinal).Select(pair => pair.Value).FirstOrDefault();
                    string? offerId = null;
                    foreach (var pending in version.Pending)
                    {
                        nextOfferNumber++;
                        var created = BuildAlternateOffer($"{turn.Id}-o{nextOfferNumber}", pending, version.Project, target);
                        turn = turn with { Offers = [.. turn.Offers, created] };
                        offerId ??= created.Id;
                    }
                    if (versionPatch.Count == 0 && offerId is null)
                        throw new HarnessException("Every alternate version must change the project.");
                    built.Add(new(letter, versionLabel, versionPatch, versionCheck, offerId));
                    claudeCandidates.Add(new(version.Project, versionPatch, versionCheck, offerId));
                }
                if (revision is not null)
                {
                    // A revised row's versions resolve their offers on the row's own turn, named after that turn + revising turn so IDs never collide (#129 Invariant 4).
                    var moved = built.Select(item => item.OfferId).OfType<string>().ToHashSet(StringComparer.Ordinal);
                    string RowId(string id) => $"{revision}-{id}";
                    revisionOffers.AddRange(turn.Offers.Where(offer => moved.Contains(offer.Id)).Select(offer => offer with { Id = RowId(offer.Id) }));
                    turn = turn with { Offers = turn.Offers.Where(offer => !moved.Contains(offer.Id)).ToArray() };
                    built = built.Select(item => item.OfferId is { } id ? item with { OfferId = RowId(id) } : item).ToList();
                }
                var chosenIndex = Mode == AgentMode.Claude
                    ? AgentAlternates.PickForClaudeMode(claudeCandidates, edited, target, sharedRoot, projectPath)
                    : built.FindIndex(item => item.Patch.Count > 0) is var firstFree and >= 0 ? firstFree : 0;
                var chosen = built[chosenIndex];
                var chosenUnbound = chosen.Patch.Count == 0;
                if (revision is null)
                {
                    var changeId = $"{turn.Id}-c{turn.Changes.Count + 1}";
                    var baseChange = AgentTurns.Change(edited, versions[chosenIndex].Project, changeId, cardLabel, "Agent edit");
                    var row = (baseChange ?? new AgentChange(changeId, cardLabel, "Agent edit", AgentChangeState.Applied, [])) with
                    {
                        Check = chosen.Check,
                        Review = Mode == AgentMode.Claude && !chosenUnbound ? AgentReviewState.Kept : AgentReviewState.NeedsYou,
                        Version = 1,
                        ClipId = target,
                        Alternates = built,
                        ChosenAlternate = chosen.Id,
                    };
                    turn = turn with { Changes = [.. turn.Changes, row] };
                }
                else
                {
                    revisionAlternates = built;
                    revisionChosenAlternate = chosen.Id;
                    revisionCheck = chosen.Check;
                }
                targets.Add(target);
                edited = versions[chosenIndex].Project;
                continue;
            }
            if (revision is not null && checks is { Count: > 0 }) revisionRanges.Add((target, checks));
            var checkpoints = new List<(ClipAutopilotOperation Operation, ClipProject Project)>();
            Action<ClipAutopilotOperation, ClipProject>? capture = checks is { Count: > 0 }
                ? (operation, project) => checkpoints.Add((operation, project)) : null;
            var review = single.Review(edited, sharedRoot, recordingTranscript: transcript, preparedMusic: result.PreparedMusic, styleKit: turn.Request.StyleKit, checkpoint: capture,
                ids: ids);
            var label = (index < labels.Count ? AgentChatPrompt.String(labels[index]) : null) ?? intents[index].Reason;
            var previous = edited;
            var effectPrefix = $"{target[..Math.Min(48, target.Length)]}-plan-fx-";
            foreach (var (operation, snapshot) in checkpoints)
            {
                var reviewKey = operation.Id.StartsWith(effectPrefix, StringComparison.Ordinal) ? "effect-" + operation.Id[effectPrefix.Length..] : operation.Id;
                var changeLabel = operation.Reason.Length == 0 ? label : operation.Reason;
                var firstPartCheck = reviewKey == "clip" ? checks?.Keys.Order(StringComparer.Ordinal).FirstOrDefault(key => key.StartsWith("part-", StringComparison.Ordinal)) : null;
                if (revision is not null)
                {
                    if (reviewKey != "clip" && revisionCheck is null && previous != snapshot)
                        revisionCheck = checks?.GetValueOrDefault(reviewKey);
                }
                else turn = firstPartCheck is not null && checks is not null
                    ? AppendPartReviewChanges(previous, snapshot, target, changeLabel, checks, turn)
                    : AppendReviewChange(previous, snapshot, changeLabel, checks?.GetValueOrDefault(reviewKey), turn);
                previous = snapshot;
            }
            if (revision is null)
            {
                turn = AppendReviewChange(previous, review.Project, label, null, turn);
                if (turn.Changes.Count > previousChangeCount)
                    turn = turn with { Changes = turn.Changes.Select((change, row) => row < previousChangeCount ? change : change with { ClipId = target }).ToArray() };
            }
            targets.Add(target);
            using var rewrites = review.Pending.Select(operation => operation.Action).OfType<ClipAutopilotAction.Rewrite>().GetEnumerator();
            foreach (var action in fields["pricedActions"] as JsonArray ?? [])
            {
                if (action?["timelineIndex"]?.GetValue<int>() != index || AgentChatPrompt.String(action["kind"]) is not { } kind) continue;
                var offerFields = new JsonObject { ["kind"] = kind == "generateIllustration" ? "illustration" : kind,
                    ["target"] = target, ["brief"] = action["prompt"]?.DeepClone(), ["quote"] = action["price"]?.DeepClone() };
                if (kind == "rewrite")
                {
                    var words = ProjectClock.Build(review.Project).Words;
                    if (!rewrites.MoveNext() || rewrites.Current is not { Words: { Start: >= 0, Count: > 0 and <= 500 } span } rewrite || span.End >= words.Count)
                        throw new HarnessException("The rewrite words are no longer available for an offer.");
                    offerFields["kind"] = "revoice";
                    offerFields["brief"] = rewrite.Text;
                    offerFields["words"] = new JsonArray([.. words.Skip(span.Start).Take(span.Count).Select(word => JsonValue.Create(word.Id))]);
                }
                try { turn = turn with { Offers = [.. turn.Offers, AgentOfferCatalog.Make($"{turn.Id}-o{turn.Offers.Count + 1}", offerFields, review.Project)] }; }
                catch (HarnessException) when (kind != "rewrite") { }
            }
            edited = review.Project;
        }
        fields["clipIds"] = new JsonArray([.. targets.Select(target => JsonValue.Create(target))]);
        var existingClips = basis.Edits.Clips.Select(clip => clip.Id).ToHashSet(StringComparer.Ordinal);
        turn = AgentClipReference.WithClipReferences(turn, targets.Where(id => !existingClips.Contains(id)), edited);
        if (Mode == AgentMode.Claude && !turn.Changes.Any(change => change.State == AgentChangeState.Applied && change.HasAlternates && change.Patch.Count == 0))
            turn = turn with { WasKept = true };
        if (revision is null)
        {
            fields["changes"] = ChangeList(turn.Changes.Skip(priorChanges));
            return (edited, turn);
        }
        if (edited == basis && revisionOffers.Count == 0) return (live, turn);
        var revisionChosenUnbound = revisionAlternates is not null &&
            revisionAlternates.FirstOrDefault(item => item.Id == revisionChosenAlternate)?.Patch.Count == 0;
        var revised = AgentTurns.Revise(live, edited, revision, turn.Id, $"{revision}-{turn.Id}",
            AgentChatPrompt.String(labels.FirstOrDefault()) ?? proposal.Timelines[0].Reason, "Revise agent edit", ReviewCheck,
            Mode == AgentMode.Claude && !revisionChosenUnbound ? AgentReviewState.Applied : AgentReviewState.NeedsYou, replacingChangeId,
            revisionAlternates, revisionChosenAlternate, PinnedTurnIds, offers: revisionOffers);
        if (run.Checked is { } prior && live.Edits.Clips.Any(clip => clip.Id == prior.ClipId) &&
            !revised.Edits.Clips.Any(clip => clip.Id == prior.ClipId) &&
            targets.FirstOrDefault(target => revised.Edits.Clips.Any(clip => clip.Id == target)) is { } replacement)
        {
            run.Checked = (prior.Project, replacement, prior.Targets);
            turn = turn with { Check = null };
        }
        var changes = revised.AgentThread?.Turns.FirstOrDefault(item => item.Id == revision)?.Changes ?? [];
        if (replacingChangeId is not null) changes = changes.Where(change => change.Id == replacingChangeId).ToArray();
        fields["changes"] = ChangeList(changes);
        if (revisionOffers.Count > 0) fields["offers"] = new JsonArray(revisionOffers.Select(QuoteResult).ToArray());
        if (Mode == AgentMode.Claude && !revisionChosenUnbound) return (replacingChangeId is null ? AgentTurns.Keep(revised, revision, automatic: true, pinned: PinnedTurnIds)
            : revisionAlternates is { Count: > 1 } ? AgentTurns.KeepVersions(revised, revision, replacingChangeId, PinnedTurnIds)
            : AgentTurns.KeepChange(revised, revision, replacingChangeId, automatic: true, pinned: PinnedTurnIds), turn);
        run.Claims.AddRange(AgentChatMatch.Kinds(changes, [live, revised]));
        return (revised, turn);

        string? ReviewCheck(ClipProject checkpoint)
        {
            foreach (var (clipId, checks) in revisionRanges)
            {
                if (edited.Edits.Clips.FirstOrDefault(candidate => candidate.Id == clipId) is not { } clip) continue;
                var prior = checkpoint.Edits.Clips.FirstOrDefault(candidate => candidate.Id == clipId);
                if (prior is null && checks.TryGetValue("clip", out var clipCheck)) return clipCheck;
                var priorParts = prior?.PlayParts.ToArray() ?? [];
                var parts = clip.PlayParts;
                var survivingIds = priorParts.Select(part => part.Id).Intersect(parts.Select(part => part.Id)).ToHashSet();
                for (var index = 0; index < parts.Count; index++)
                {
                    if (!checks.TryGetValue(PartKey(index), out var partCheck)) continue;
                    var priorIndex = Array.IndexOf(priorParts, parts[index]);
                    if (priorIndex < 0) return partCheck;
                    var priorPredecessors = priorParts.Take(priorIndex).Select(part => part.Id).Intersect(survivingIds).ToHashSet();
                    var newPredecessors = parts.Take(index).Select(part => part.Id).Intersect(survivingIds);
                    if (!priorPredecessors.SetEquals(newPredecessors)) return partCheck;
                }
            }
            return revisionCheck;
        }
    }

    private AgentOffer BuildAlternateOffer(string offerId, ClipAutopilotOperation pending, ClipProject versionProject, string target)
    {
        var offerFields = new JsonObject { ["target"] = target };
        switch (pending.Action)
        {
            case ClipAutopilotAction.Rewrite rewrite:
                var words = ProjectClock.Build(versionProject).Words;
                if (rewrite.Words is not { Start: >= 0, Count: > 0 and <= 500 } span || span.End >= words.Count)
                    throw new HarnessException("The rewrite words are no longer available for an offer.");
                offerFields["kind"] = "revoice";
                offerFields["brief"] = rewrite.Text;
                offerFields["quote"] = RevoiceCeilingQuote(versionProject, words, span, rewrite.Text, sharedRoot);
                offerFields["words"] = new JsonArray([.. words.Skip(span.Start).Take(span.Count).Select(word => JsonValue.Create(word.Id))]);
                return AgentOfferCatalog.Make(offerId, offerFields, versionProject);
            case ClipAutopilotAction.Music music:
                offerFields["kind"] = "generateMusic";
                offerFields["brief"] = music.Cue.Picked.Prompt;
                offerFields["quote"] = HarnessProposal.MusicPrice(versionProject, sharedRoot, target);
                return AgentOfferCatalog.Make(offerId, offerFields, versionProject, musicShape: music.Cue.Picked.TimelineShape);
            default:
                throw new HarnessException(AgentAlternates.TasteOnly);
        }
    }

    /// <summary>Truthful single-click ceiling for an inline voice rewrite take run: <see cref="VoiceLabPricing.MaximumCandidates"/>
    /// TTS takes (with up to <see cref="VoiceLabPatchConstants.SEAM_SEARCH_WORDS"/> bridge words on each side) plus Scribe QA per
    /// candidate, rounded up to $0.01 (#129 §2.2).</summary>
    internal static string? RevoiceCeilingQuote(ClipProject project, IReadOnlyList<TimedWord> words, WordSpan span, string replacementText, string sharedRoot)
    {
        var cut = project.Edits.CutWordIds.ToHashSet(StringComparer.Ordinal);
        string TextOf(TimedWord word) => project.Edits.Corrections.GetValueOrDefault(word.Id) ?? word.Text;
        var left = new List<string>(VoiceLabPatchConstants.SEAM_SEARCH_WORDS);
        for (var i = span.Start - 1; i >= 0 && left.Count < VoiceLabPatchConstants.SEAM_SEARCH_WORDS; i--)
            if (words[i].Kind == WordKind.Word && !cut.Contains(words[i].Id)) left.Add(TextOf(words[i]));
        left.Reverse();
        var right = new List<string>(VoiceLabPatchConstants.SEAM_SEARCH_WORDS);
        for (var i = span.End + 1; i < words.Count && right.Count < VoiceLabPatchConstants.SEAM_SEARCH_WORDS; i++)
            if (words[i].Kind == WordKind.Word && !cut.Contains(words[i].Id)) right.Add(TextOf(words[i]));
        var script = string.Join(' ', left.Append(replacementText).Concat(right).Where(part => part.Length > 0));
        var characters = Math.Max(1, script.EnumerateRunes().Count());
        var catalog = VoiceLabPrices.Load(sharedRoot);
        var tts = VoiceLabPricing.Estimate(VoiceLabPricedOperation.ElevenLabsTextToSpeech, "eleven_multilingual_v2",
            characters, VoiceLabPricing.MaximumCandidates, null, catalog);
        var qa = VoiceLabPricing.Estimate(VoiceLabPricedOperation.ElevenLabsSpeechToText, ElevenLabsScribe.ModelId,
            VoiceLabTakeProcessing.MaximumQaSeconds, 1, null, catalog);
        if (tts.Usd is not { } ttsUsd || qa.Usd is not { } qaUsd) return null;
        var total = ttsUsd + qaUsd * VoiceLabPricing.MaximumCandidates;
        var centsUp = Math.Ceiling(total * 100m) / 100m;
        return centsUp.ToString("0.00", CultureInfo.InvariantCulture);
    }

    private static JsonArray ChangeList(IEnumerable<AgentChange> changes) => new([.. changes.Select(change => new JsonObject
    {
        ["id"] = change.Id, ["label"] = change.Label, ["paths"] = new JsonArray([.. change.Patch.Select(patch => JsonValue.Create(patch.Path))])
    })]);

    private static JsonObject QuoteResult(AgentOffer offer) => new() { ["offerId"] = offer.Id, ["quote"] = offer.QuoteUSD };

    private static AgentCheck? ReadCheck(JsonNode? value) => value is JsonObject fields && fields["ok"] is JsonValue ok && ok.TryGetValue<bool>(out var flag)
        ? new(flag, (fields["lines"] as JsonArray ?? []).Select(line => AgentChatPrompt.String(line is JsonObject entry ? entry["text"] : line)).OfType<string>().ToArray()) : null;

    private async Task<JsonObject> DigestAsync(Run run, CancellationToken ct)
    {
        var snapshot = Project;
        var clip = run.Scope.TargetClipId ?? OpenClipId;
        var listing = await ReadAsync(HarnessTool.ReadClips, EmptyArguments);
        // Cancelled while the listing was read: nothing more is read from the chat, whose page may be gone (r23 C4).
        ct.ThrowIfCancellationRequested();
        var digest = new JsonObject { ["mode"] = JsonSerializer.SerializeToNode(Mode, Wire.AgentMode), ["openClip"] = clip, ["playhead"] = LiveContext.Playhead,
            ["capLeft"] = LiveContext.CapLeft?.ToString(CultureInfo.InvariantCulture) };
        void Add(string name, JsonNode? value)
        {
            var proposed = digest.DeepClone().AsObject();
            proposed[name] = value;
            if (Encoding.UTF8.GetByteCount(AgentChatPrompt.Text(proposed)) <= 3_000) digest = proposed;
        }
        void AddRows(string name, IEnumerable<JsonNode?> rows)
        {
            foreach (var row in rows)
            {
                var kept = (digest[name] as JsonArray)?.DeepClone().AsArray() ?? [];
                kept.Add(row?.DeepClone());
                Add(name, kept);
            }
        }
        AddRows("selection", (LiveContext.Selection ?? []).Select(item => JsonSerializer.SerializeToNode(item, Wire.AgentContext)));
        Add("style", snapshot.ClipStyle is { } style ? JsonSerializer.SerializeToNode(style, Wire.ClipStyle) : null);
        if (clip is not null && await ReadAsync(HarnessTool.ReadDecisions, JsonSerializer.SerializeToElement(new JsonObject { ["clipId"] = clip }, Wire.JsonObject)) is { } decisions)
            Add("openClipDecisions", decisions);
        AddRows("recordings", listing?["recordings"] as JsonArray ?? []);
        AddRows("clips", (listing?["clips"] as JsonArray ?? []).OrderByDescending(row => AgentChatPrompt.String(row?["id"]) == clip));
        var turns = (snapshot.AgentThread?.Turns ?? []).Where(turn => turn.State != AgentTurnState.Queued).ToArray();
        AddRows("pending", turns.Where(turn => turn.IsPending).Select(turn => new JsonObject
            { ["id"] = turn.Id, ["changes"] = new JsonArray([.. turn.Changes.Select(change => JsonValue.Create(change.Label))]) }));
        AddRows("handEdits", turns.TakeLast(2).SelectMany(turn => turn.Events).Where(item => item.Kind == AgentEventKind.Hand)
            .Select(item => new JsonObject { ["name"] = item.UndoName, ["target"] = item.Target }));
        return digest;

        async Task<JsonNode?> ReadAsync(HarnessTool tool, JsonElement arguments)
        {
            try { return (await HarnessTools.Call(tool, arguments, snapshot, sharedRoot, ct: ct)).Fields; }
            catch (HarnessException) { return null; }
        }
    }

    /// <summary>The one rule for whether a turn's request text never went out (r17 R1, r18 V1). A turn this session admitted
    /// counts until its request crosses the connector gate, whatever its state; one that crossed it never counts. A turn from
    /// before this session (a reopened file) counts when it was stopped or failed with no reply, no steps and no changes, even
    /// if it went out before a quit (r19 W3).</summary>
    internal bool NeverSent(AgentTurn turn)
    {
        lock (gate)
        {
            if (unsentTurnIds.Contains(turn.Id)) return true;
            if (reachedConnectorTurnIds.Contains(turn.Id)) return false;
        }
        return turn.State is AgentTurnState.Stopped or AgentTurnState.Failed && turn.Summary.Length == 0 && turn.Steps.Count == 0 &&
            turn.Changes.Count == 0;
    }

    // The thread the agent sees: every turn but the current one and queued rows. A turn whose request never went out (NeverSent)
    // gives no text: with no events it is left out, and with events it is only {id, events}, so a hand edit logged on it still
    // reaches the agent (r17 R1, r18 V1). Its events never decide that its text goes out. Both prompt builders read it. Only the
    // last 30 turns go; before them, {creatorAddresses} carries the web addresses the creator wrote in the turns left out.
    internal JsonArray History(string currentId)
    {
        var turns = (Project.AgentThread?.Turns ?? [])
            .Where(turn => turn.Id != currentId && turn.State != AgentTurnState.Queued && (!NeverSent(turn) || turn.Events.Count > 0))
            .ToArray();
        // The creator's own addresses outlive the window: the turns it leaves out pass on only the addresses they wrote.
        var earlier = turns.SkipLast(30).Where(turn => turn.Kind == AgentTurnKind.Agent && !NeverSent(turn) && turn.Request.WrittenByCreator);
        var addresses = ContextDemoChatLink.Addresses(string.Join("\n", earlier.Select(turn => turn.Request.Text))).TakeLast(20).ToArray();
        var carried = addresses.Length == 0 ? [] : new JsonNode[] { new JsonObject { ["creatorAddresses"] = new JsonArray([.. addresses.Select(address => (JsonNode)address)]) } };
        turns = turns.TakeLast(30).ToArray();
        return new([.. carried, .. turns.Select((turn, index) =>
        {
            if (NeverSent(turn)) return (JsonNode)new JsonObject { ["id"] = turn.Id, ["events"] = HistoryEvents(turn) };
            var fields = new JsonObject { ["id"] = turn.Id, ["user"] = turn.Request.Text, ["summary"] = turn.Summary };
            if (index >= turns.Length - 6)
            {
                fields["state"] = JsonSerializer.SerializeToNode(turn.State, Wire.AgentTurnState);
                fields["changes"] = new JsonArray([.. turn.Changes.Select(change => new JsonObject
                    { ["label"] = change.Label, ["state"] = JsonSerializer.SerializeToNode(change.State, Wire.AgentChangeState) })]);
                fields["offers"] = JsonSerializer.SerializeToNode(turn.Offers, Wire.IReadOnlyListAgentOffer);
                fields["events"] = HistoryEvents(turn);
            }
            return (JsonNode)fields;
        })]);
    }

    private static JsonArray HistoryEvents(AgentTurn turn) => new([.. turn.Events.Select(item => new JsonObject
        { ["kind"] = JsonSerializer.SerializeToNode(item.Kind, Wire.AgentEventKind), ["name"] = item.UndoName, ["target"] = item.Target })]);
}

internal static class AgentChatMatch
{
    private static readonly (string Name, string[] Mentions, string[] Paths)[] Categories =
    [
        ("music", ["music", "soundtrack", "track"], ["music"]),
        ("captions", ["caption", "subtitles"], ["caption"]),
        ("look", ["look", "grade", "color", "colour"], ["look", "grade"]),
        ("punch-in", ["punch-in", "punch in", "zoom"], ["effects", "frame", "zoom"]),
        ("title", ["title", "headline"], ["title"])
    ];
    private static readonly string[] Negations = ["no ", "not ", "didn't", "couldn't", "can't", "offered", "suggested", "can add"];
    private static readonly string[] Claims = ["added", "set ", "applied", "changed", "updated", "picked", "selected", "removed"];

    /// <summary>The categories an effect of an unknown kind may be.</summary>
    private static readonly string[] EffectCategories = ["title", "look", "punch-in"];

    /// <summary>The categories the changes show, as on the Mac. A path names its own (music, captions, a zoom's keyframes),
    /// and a change inside an effect counts as that effect (review 2 of the finished picture, finding J): its kind comes from
    /// the patch's own value or, by its id, from <paramref name="projects"/>, the project before or after the change. An
    /// effect whose kind can't be found counts as every effect category, so a truthful summary never costs a second
    /// request.</summary>
    internal static IEnumerable<string> Kinds(IReadOnlyList<AgentChange> changes, IReadOnlyList<ClipProject>? projects = null)
    {
        var patches = changes.Where(change => change.State == AgentChangeState.Applied).SelectMany(change => change.Patch).ToArray();
        var found = new HashSet<string>(StringComparer.Ordinal);
        var paths = new List<string>();
        foreach (var patch in patches)
        {
            if (AgentPatchPath.Tokens(patch.Path) is not [{ Name: "clipEffects", Member: false }, { Member: true, Name: var id }, ..])
            {
                paths.Add(patch.Path.ToLowerInvariant());
                continue;
            }
            var kind = Kind(patch.Before) ?? Kind(patch.After) ?? (projects ?? [])
                .Select(project => project.ClipEffects.FirstOrDefault(effect => Id(effect) == id)).Select(Kind).FirstOrDefault(value => value is not null);
            if (kind is null) found.UnionWith(EffectCategories);
            else if (kind switch { "title" => "title", "colourLook" => "look", _ => null } is { } category) found.Add(category);
        }
        return Categories.Where(category => found.Contains(category.Name) || paths.Any(path => category.Paths.Any(path.Contains)))
            .Select(category => category.Name);
        static string? Kind(JsonElement value) => value.ValueKind == JsonValueKind.Object && value.TryGetProperty("kind", out var kind) &&
            kind.ValueKind == JsonValueKind.String ? kind.GetString() : null;
        static string? Id(JsonElement value) => value.ValueKind == JsonValueKind.Object && value.TryGetProperty("id", out var id) &&
            id.ValueKind == JsonValueKind.String ? id.GetString() : null;
    }

    internal static string? Missing(string summary, IReadOnlyList<AgentChange> changes, IReadOnlyList<string> revised,
        IReadOnlyList<ClipProject>? projects = null)
    {
        var existing = Kinds(changes, projects).Concat(revised).ToHashSet(StringComparer.Ordinal);
        var clauses = summary.ToLowerInvariant().Split('.', ';', '!', '?', '\n');
        return Categories.FirstOrDefault(category => !existing.Contains(category.Name) &&
            clauses.Any(clause => !Negations.Any(clause.Contains) && Claims.Any(clause.Contains) && category.Mentions.Any(clause.Contains))).Name;
    }
}
