#pragma warning disable CS1591
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Domain.Editing;

public enum AgentTurnError { WrongProject, UnknownTurn, UnknownChange, NotPending, Unavailable, InvalidPatch, Conflict, ConfirmationRequired, StalePlan, ThreadFull, OutsideAim }
public sealed class AgentTurnException(AgentTurnError error, string? detail = null) : InvalidOperationException(detail ?? error.ToString())
{
    public AgentTurnError Error { get; } = error;
}

public static class AgentTurns
{
    /// <summary>Revise's reason when no single clip owns an older change row (<see cref="RevisionClipId"/> is null).</summary>
    public const string OlderRevisionReason = "This older change can't be revised. Undo it and ask again.";

    /// <summary>The clip a revision of <paramref name="change"/> targets: its own clip, the one clip its paths name, the only clip,
    /// or for an older row the one clip whose parts contain every word and pause its cuts touch. Null when no clip or several do.</summary>
    public static string? RevisionClipId(AgentChange change, Project project)
    {
        if (change.ClipId is not null) return change.ClipId;
        var named = change.Patch.Select(patch => AgentPatchPath.Tokens(patch.Path) switch
        {
            [{ Name: "edits" }, { Name: "clips" }, { Member: true } clip, ..] => clip.Name,
            [{ Name: "clipControls" }, { Member: true } clip, ..] => clip.Name,
            _ => null,
        }).OfType<string>().Distinct(StringComparer.Ordinal).ToArray();
        if (named.Length == 1) return named[0];
        var clips = project.Edits.Clips;
        var members = change.Patch.SelectMany(patch => AgentPatchPath.CutDelta(patch) ?? []).ToHashSet(StringComparer.Ordinal);
        // A cut belongs only to a clip that contains it, even when that is the last clip left.
        if (clips.Count == 1 && members.Count == 0) return clips[0].Id;
        if (named.Length > 0 || members.Count == 0) return null;
        var clock = ProjectClock.Build(project);
        var words = clock.Words;
        var pauses = clock.Pauses(project.Edits.PauseThresholdSeconds);
        var positions = new Dictionary<string, int>(StringComparer.Ordinal);
        for (var position = 0; position < words.Count; position++) positions.TryAdd(words[position].Id, position);
        var owners = clips.Where(clip =>
        {
            var ranges = clip.PlayPartIndices(words) ?? [];
            return members.All(member =>
            {
                if (positions.TryGetValue(member, out var index)) return ranges.Any(range => range.Start <= index && index <= range.End);
                var pause = pauses.FirstOrDefault(item => item.Id == member);
                return pause is not null && ranges.Any(range => words[range.Start].Start <= pause.Start && pause.End <= words[range.End].End);
            });
        }).ToArray();
        return owners.Length == 1 ? owners[0].Id : null;
    }

    internal static string EffectKeepName(string path) => $"Keep effect: {path}";

    public static Project KeepEffect(Project project, AgentEffectCard card, DateTimeOffset? at = null)
    {
        var live = AgentEffectCard.Actionable(project, card) ?? throw new AgentTurnException(AgentTurnError.UnknownChange);
        var history = Thread(project);
        var turns = history.Turns.ToArray();
        var index = Index(history, live.TurnId);
        var turn = turns[index];
        if (live.State != AgentEffectCardState.Preview || !turn.IsPending)
            throw new AgentTurnException(AgentTurnError.NotPending);
        turns[index] = ResolveKeptClipChanges(turn with
        {
            Events = [.. turn.Events, .. live.PatchPaths.Select(path => new AgentEvent(AgentEventKind.Keep, EffectKeepName(path), live.Title, at ?? DateTimeOffset.UtcNow))]
        });
        return Finish(project, history with { Turns = turns });
    }

    public static Project UpdateEffect(Project project, JsonElement effect, AgentEffectCard card)
    {
        var live = AgentEffectCard.Actionable(project, card) ?? throw new AgentTurnException(AgentTurnError.UnknownChange);
        if (live.Effect is null || !effect.TryGetProperty("id", out var idProp) || idProp.ValueKind != JsonValueKind.String ||
            idProp.GetString() != live.Effect.Id || !ClipEffects.IsValidEntry(effect, project.Id))
            throw new AgentTurnException(AgentTurnError.UnknownChange);
        var history = Thread(project);
        var turns = history.Turns.ToArray();
        var turnIndex = Index(history, live.TurnId);
        var turn = turns[turnIndex];
        var changes = turn.Changes.ToArray();
        var changeIndex = Array.FindIndex(changes, change => change.Id == live.ChangeId && change.State == AgentChangeState.Applied);
        if (changeIndex < 0) throw new AgentTurnException(AgentTurnError.UnknownChange);
        var patches = changes[changeIndex].Patch.ToArray();
        var patchIndex = Array.FindIndex(patches, patch => patch.Path == live.Path && patch.BeforeMissing == true);
        if (patchIndex < 0) throw new AgentTurnException(AgentTurnError.UnknownChange);
        var next = ClipEffects.Adding([effect], project);
        patches[patchIndex] = patches[patchIndex] with { After = effect.Clone() };
        changes[changeIndex] = changes[changeIndex] with { Patch = patches };
        turns[turnIndex] = turn with { Changes = changes };
        return Finish(next, history with { Turns = turns });
    }

    public static Project UndoEffects(Project project, IReadOnlyList<AgentEffectCard> cards)
    {
        foreach (var card in cards.Reverse())
        {
            var live = AgentEffectCard.Actionable(project, card) ?? throw new AgentTurnException(AgentTurnError.UnknownChange);
            var history = Thread(project);
            var turns = history.Turns.ToArray();
            var turnIndex = Index(history, live.TurnId);
            var turn = turns[turnIndex];
            var changes = turn.Changes.ToList();
            var changeIndex = changes.FindIndex(change => change.Id == live.ChangeId);
            var original = changes[changeIndex];
            var changeId = original.Id;
            var paths = live.PatchPaths.ToHashSet(StringComparer.Ordinal);
            var patches = original.Patch.Where(patch => paths.Contains(patch.Path)).ToArray();
            if (patches.Length == 0) throw new AgentTurnException(AgentTurnError.UnknownChange);
            if (original.Patch.Count > patches.Length)
            {
                var marker = changeId.LastIndexOf(HandOrderMarker, StringComparison.Ordinal);
                changeId = marker < 0 ? $"{changeId}:{live.Path}" : $"{changeId[..marker]}:{live.Path}{changeId[marker..]}";
                changes[changeIndex] = original with { Patch = original.Patch.Where(patch => !paths.Contains(patch.Path)).ToArray() };
                changes.Insert(changeIndex + 1, original with { Id = changeId, Label = live.Title, Patch = patches });
                turns[turnIndex] = turn with { Changes = changes.ToArray() };
                project = project with { AgentThread = history with { Turns = turns } };
            }
            var plan = PlanUndo(project, live.TurnId, changeId);
            if (plan.RequiresConfirmation)
                throw new AgentTurnException(AgentTurnError.ConfirmationRequired, "A later change depends on this effect. Undo that change first.");
            project = Undo(project, plan);
        }
        return project;
    }

    public const string PrunedReason = "This turn is too old to undo from the chat. Undo its changes by hand, or use File › Revert To.";
    public sealed record Dependency(string TurnId, string? ChangeId, string UndoName, string? Target);

    public sealed class UndoPlan
    {
        public string TurnId { get; }
        public string? ChangeId { get; }
        public IReadOnlyList<Dependency> Dependants { get; }
        public IReadOnlyList<string> ConflictingPaths { get; }
        public bool RequiresConfirmation => Dependants.Count > 0 || ConflictingPaths.Count > 0;
        internal string ProjectId { get; }
        internal IReadOnlyList<AgentPatch> Checkpoint { get; }
        private readonly IReadOnlyDictionary<string, JsonElement?> liveValues;

        internal UndoPlan(string turnId, string? changeId, Dependency[] dependants, string[] conflictingPaths, string projectId,
            IReadOnlyList<AgentPatch> checkpoint, IReadOnlyDictionary<string, JsonElement?> liveValues)
        {
            TurnId = turnId;
            ChangeId = changeId;
            Dependants = Array.AsReadOnly(dependants);
            ConflictingPaths = Array.AsReadOnly(conflictingPaths);
            ProjectId = projectId;
            Checkpoint = checkpoint;
            this.liveValues = liveValues;
        }

        public string ConflictValue(string path) => AgentChangeContext.Display(liveValues.GetValueOrDefault(path) ?? default);

        public bool Matches(UndoPlan other) => ProjectId == other.ProjectId && TurnId == other.TurnId && ChangeId == other.ChangeId &&
            Dependants.SequenceEqual(other.Dependants) &&
            liveValues.All(pair => pair.Value is { } value && other.liveValues.GetValueOrDefault(pair.Key) is { } otherValue
                ? JsonElement.DeepEquals(value, otherValue) : pair.Value is null && other.liveValues.GetValueOrDefault(pair.Key) is null) &&
            ConflictingPaths.SequenceEqual(other.ConflictingPaths) && Checkpoint.Count == other.Checkpoint.Count &&
            Checkpoint.Zip(other.Checkpoint).All(pair =>
                (pair.First with { Before = default, After = default }) == (pair.Second with { Before = default, After = default }) &&
                JsonElement.DeepEquals(pair.First.Before, pair.Second.Before) && JsonElement.DeepEquals(pair.First.After, pair.Second.After));
    }

    public static AgentChange? Change(Project before, Project after, string id, string label, string undoName)
    {
        var patch = Diff(before, after);
        if (before.AgentThread?.Turns.LastOrDefault() is { State: AgentTurnState.Running } turn && LatestHandOrder(turn) is { } order)
            id += HandOrderMarker + UtcTimestamp.Format(order);
        return patch.Count == 0 ? null : new(id, label, undoName, AgentChangeState.Applied, patch);
    }

    public static Project Record(AgentTurn turn, Project project, string threadId)
    {
        var thread = project.AgentThread ?? new(threadId, AgentMode.Propose, []);
        if (thread.Id != threadId) throw new AgentTurnException(AgentTurnError.WrongProject);
        turn = turn with { Summary = string.Concat(turn.Summary.EnumerateRunes().Take(600)), Steps = turn.Steps.TakeLast(24).ToArray() };
        var turns = thread.Turns.ToList();
        var index = turns.FindIndex(existing => existing.Id == turn.Id);
        if (index < 0) turns.Add(turn);
        else
        {
            if (index != turns.Count - 1 || turns[index].State != AgentTurnState.Running) throw new AgentTurnException(AgentTurnError.NotPending);
            turns[index] = turn;
        }
        return Finish(project, thread with { Turns = turns });
    }

    public static Project Keep(Project project, string turnId)
    {
        var thread = Thread(project);
        var index = Index(thread, turnId);
        var turns = thread.Turns.ToArray();
        if (!turns[index].IsPending) throw new AgentTurnException(AgentTurnError.NotPending);
        turns[index] = MarkKept(turns[index]);
        return Finish(project, thread with { Turns = turns });
    }

    public static Project KeepAll(Project project) => project.AgentThread is { } thread
        ? Finish(project, thread with { Turns = thread.Turns.Select(turn => turn.IsPending ? MarkKept(turn) : turn).ToArray() }) : project;

    public static Project KeepSafe(Project project)
    {
        if (project.AgentThread is not { } thread) return project;
        var changed = false;
        var turns = thread.Turns.Select(turn =>
        {
            if (!turn.IsPending) return turn;
            var changes = turn.Changes.Select(change =>
            {
                if (change.Check is not null || change.HasAlternates || turn.ReviewState(change) != AgentReviewState.Applied) return change;
                changed = true;
                turn = AgentClipReference.KeepAddedClips(ref project, turn, change);
                return change with { Review = AgentReviewState.Kept, Version = change.ReviewVersion };
            }).ToArray();
            return ResolveKeptClipChanges(turn with { Changes = changes });
        }).ToArray();
        return changed ? Finish(project, thread with { Turns = turns }) : project;
    }

    public static Project KeepChange(Project project, string turnId, string changeId)
    {
        var thread = Thread(project);
        var turns = thread.Turns.ToArray();
        var turnIndex = Index(thread, turnId);
        var turn = turns[turnIndex];
        var changes = turn.Changes.ToArray();
        var changeIndex = Array.FindIndex(changes, change => change.Id == changeId);
        if (changeIndex < 0 || !turn.IsPending || turn.ReviewState(changes[changeIndex]) is not (AgentReviewState.NeedsYou or AgentReviewState.Applied)) return project;
        var change = changes[changeIndex];
        if (change.HasAlternates && change.ChosenAlternate is { } chosen)
            return ChooseAlternate(project, turnId, changeId, chosen);
        turn = AgentClipReference.KeepAddedClips(ref project, turn, change);
        changes[changeIndex] = change with { Review = AgentReviewState.Kept, Version = change.ReviewVersion };
        turns[turnIndex] = ResolveKeptClipChanges(turn with { Changes = changes });
        return Finish(project, thread with { Turns = turns });
    }

    /// <summary>Claude mode keeps the version it chose for one row and leaves that row's other versions one click away under
    /// Done. The turn's other rows keep their own review state.</summary>
    public static Project KeepVersions(Project project, string turnId, string changeId)
    {
        var thread = Thread(project);
        var turns = thread.Turns.ToArray();
        var turnIndex = Index(thread, turnId);
        var turn = turns[turnIndex];
        var changes = turn.Changes.ToArray();
        var changeIndex = Array.FindIndex(changes, change => change.Id == changeId && change.State == AgentChangeState.Applied);
        if (changeIndex < 0) throw new AgentTurnException(AgentTurnError.UnknownChange);
        var change = changes[changeIndex];
        turn = AgentClipReference.KeepAddedClips(ref project, turn, change);
        changes[changeIndex] = change with { Review = AgentReviewState.Kept, Version = change.ReviewVersion };
        turns[turnIndex] = ResolveKeptClipChanges(turn with { Changes = changes });
        return Finish(project, thread with { Turns = turns });
    }

    public static Project PreviewAlternate(Project project, string turnId, string changeId, string alternateId)
    {
        var thread = Thread(project);
        var turnIndex = Index(thread, turnId);
        var turn = thread.Turns[turnIndex];
        var change = turn.Changes.FirstOrDefault(item => item.Id == changeId && item.State == AgentChangeState.Applied)
            ?? throw new AgentTurnException(AgentTurnError.UnknownChange);
        var alternate = change.Alternates?.FirstOrDefault(item => item.Id == alternateId)
            ?? throw new AgentTurnException(AgentTurnError.UnknownChange);
        if (alternate.Id == change.ChosenAlternate) return project;
        if (alternate.OfferId is { } offerId && alternate.Patch.Count == 0 &&
            turn.Offers.FirstOrDefault(offer => offer.Id == offerId)?.State != AgentOfferState.Bought)
            throw new AgentTurnException(AgentTurnError.Unavailable, "Generate to hear this version first.");
        var prepared = PrepareUndo(project, turnId, changeId);
        if (prepared.Plan.RequiresConfirmation) throw new AgentTurnException(AgentTurnError.ConfirmationRequired);
        var wire = prepared.Document;
        foreach (var patch in alternate.Patch) AgentPatchPath.Apply(patch, wire, reverse: false);
        return ProjectFrom(wire);
    }

    /// <summary>Why a version can't be chosen while its turn can still publish (<c>AgentChatSession.PublishingTurnId</c>).</summary>
    public const string WaitForTurn = "Wait for this turn to finish.";
    public const string WithdrawnTake = "This version was withdrawn, so its take wasn't placed. The take and its receipt are kept.";

    public const string GenerateBeforeBinding = "Generate this version's take before using it here.";

    /// <summary>Use Takes on a version's tagged Rewrite session (#114 S3). <paramref name="placed"/> is <paramref name="project"/>
    /// after Rewrite placed the bought take. Its diff against the version's basis (this change undone) becomes that version's
    /// patch, which preview, Keep and per-change Undo then use. A version that isn't playing leaves the timeline as it is and
    /// keeps the take's assets for later; the playing version plays the take in this same step. A withdrawn version binds
    /// nothing: its receipt and asset stay on the offer (S8).</summary>
    public static Project BindAlternateTake(Project project, Project placed, string turnId, string changeId, string alternateId,
        string? publishingTurnId = null)
    {
        if (publishingTurnId is not null && publishingTurnId == turnId)
            throw new AgentTurnException(AgentTurnError.Unavailable, WaitForTurn);
        var thread = Thread(project);
        var turns = thread.Turns.ToArray();
        var turnIndex = Index(thread, turnId);
        var turn = turns[turnIndex];
        var changes = turn.Changes.ToArray();
        var changeIndex = Array.FindIndex(changes, item => item.Id == changeId && item.State == AgentChangeState.Applied);
        var alternates = changeIndex < 0 ? null : changes[changeIndex].Alternates?.ToArray();
        var alternateIndex = alternates is null ? -1 : Array.FindIndex(alternates, item => item.Id == alternateId);
        if (alternateIndex < 0) throw new AgentTurnException(AgentTurnError.Unavailable, WithdrawnTake);
        var change = changes[changeIndex];
        if (alternates![alternateIndex].OfferId is { } offerId &&
            turn.Offers.FirstOrDefault(offer => offer.Id == offerId)?.State != AgentOfferState.Bought)
            throw new AgentTurnException(AgentTurnError.Unavailable, GenerateBeforeBinding);
        var prepared = PrepareUndo(project, turnId, changeId);
        if (prepared.Plan.RequiresConfirmation) throw new AgentTurnException(AgentTurnError.ConfirmationRequired);
        var patch = Diff(ProjectFrom(prepared.Document), placed);
        Project next;
        if (alternateId == change.ChosenAlternate)
        {
            var later = turns.Skip(turnIndex + 1).SelectMany(item => item.Changes)
                .Where(item => item.State == AgentChangeState.Applied).SelectMany(item => item.Patch).ToArray();
            var conflict = Diff(project, placed).FirstOrDefault(item => later.Any(other => AgentPatchPath.Overlaps(item, other)));
            if (conflict is not null) throw new AgentTurnException(AgentTurnError.Conflict, conflict.Path);
            next = placed;
            change = change with { Patch = patch };
        }
        else
        {
            // The timeline stays as it plays; what patches don't track (the take's assets and voice) comes from the placed project.
            var wire = Document(placed);
            var live = Document(project);
            foreach (var root in AgentPatchPath.Roots.Where(root => root != "voiceLab")) Copy(live, wire, root);
            var voice = wire["voiceLab"]!.AsObject();
            var liveVoice = live["voiceLab"]!.AsObject();
            foreach (var key in AgentPatchPath.VoiceUses) Copy(liveVoice, voice, key);
            next = ProjectFrom(wire);
        }
        alternates[alternateIndex] = alternates[alternateIndex] with { Patch = patch };
        changes[changeIndex] = change with { Alternates = alternates };
        turns[turnIndex] = turn with { Changes = changes };
        return Finish(next, thread with { Turns = turns });

        static void Copy(JsonObject from, JsonObject to, string key)
        {
            if (from.TryGetPropertyValue(key, out var value)) to[key] = value?.DeepClone();
            else to.Remove(key);
        }
    }

    public static Project ChooseAlternate(Project project, string turnId, string changeId, string alternateId, string? publishingTurnId = null)
    {
        if (publishingTurnId is not null && publishingTurnId == turnId)
            throw new AgentTurnException(AgentTurnError.Unavailable, WaitForTurn);
        var thread = Thread(project);
        var turns = thread.Turns.ToArray();
        var turnIndex = Index(thread, turnId);
        var turn = turns[turnIndex];
        var changes = turn.Changes.ToArray();
        var changeIndex = Array.FindIndex(changes, item => item.Id == changeId && item.State == AgentChangeState.Applied);
        if (changeIndex < 0) throw new AgentTurnException(AgentTurnError.UnknownChange);
        var change = changes[changeIndex];
        var alternates = change.Alternates;
        var chosen = alternates?.FirstOrDefault(item => item.Id == alternateId)
            ?? throw new AgentTurnException(AgentTurnError.UnknownChange);
        if (chosen.OfferId is { } chosenOfferId &&
            turn.Offers.FirstOrDefault(offer => offer.Id == chosenOfferId)?.State != AgentOfferState.Bought)
            throw new AgentTurnException(AgentTurnError.Unavailable, "Generate this version before keeping it.");

        var next = project;
        if (chosen.Id != change.ChosenAlternate)
        {
            var prepared = PrepareUndo(project, turnId, changeId);
            if (prepared.Plan.RequiresConfirmation) throw new AgentTurnException(AgentTurnError.ConfirmationRequired);
            var wire = prepared.Document;
            foreach (var patch in chosen.Patch) AgentPatchPath.Apply(patch, wire, reverse: false);
            next = ProjectFrom(wire);
            var later = turns.Skip(turnIndex + 1).SelectMany(item => item.Changes)
                .Where(item => item.State == AgentChangeState.Applied).SelectMany(item => item.Patch).ToArray();
            var conflict = Diff(project, next).FirstOrDefault(item => later.Any(other => AgentPatchPath.Overlaps(item, other)));
            if (conflict is not null) throw new AgentTurnException(AgentTurnError.Conflict, conflict.Path);
        }

        var withdrawnOfferIds = alternates!
            .Where(item => item.Id != chosen.Id && item.OfferId is not null)
            .Select(item => item.OfferId!)
            .ToHashSet(StringComparer.Ordinal);
        var updatedOffers = withdrawnOfferIds.Count == 0 ? turn.Offers
            : turn.Offers.Select(offer => withdrawnOfferIds.Contains(offer.Id) && offer.State == AgentOfferState.Offered
                ? offer with { State = AgentOfferState.Declined } : offer).ToArray();

        var updated = change with
        {
            Patch = chosen.Patch,
            Check = chosen.Check,
            Review = AgentReviewState.Kept,
            Version = change.ReviewVersion,
            Alternates = null,
            ChosenAlternate = null,
        };
        turn = AgentClipReference.KeepAddedClips(ref next, turn with { Offers = updatedOffers }, updated);
        changes[changeIndex] = updated;
        turns[turnIndex] = ResolveKeptClipChanges(turn with { Changes = changes });
        return Finish(next, thread with { Turns = turns });
    }

    public static Project RecoveringAfterRelaunch(Project project) => project.AgentThread is { } thread
        ? project with { AgentThread = thread with { Turns = thread.Turns.Select(turn => turn.State == AgentTurnState.Running
            ? turn with { State = AgentTurnState.Stopped } : turn).ToArray() } } : project;

    public static Project LogHandEdit(Project before, Project after, string undoName, string target, DateTimeOffset at)
    {
        if (before.AgentThread is not { Turns.Count: > 0 } thread) return after;
        var watched = thread.Turns.SelectMany(turn => turn.Changes).Where(change => change.State == AgentChangeState.Applied).SelectMany(change => change.Patch).ToArray();
        if (watched.Length == 0) return after;
        var patch = Diff(before, after).Select(item => AgentPatchPath.HandFields(item, watched)).OfType<AgentPatch>().ToArray();
        if (patch.Length == 0) return after;
        var turns = thread.Turns.ToArray();
        if (UtcTimestamp.TryRound(at, out var rounded))
            at = LatestHandOrder(turns[^1]) is { } order && rounded <= order ? order.AddMilliseconds(1) : rounded;
        turns[^1] = turns[^1] with { Events = [.. turns[^1].Events, new(AgentEventKind.Hand, undoName, target, at, patch)] };
        return Finish(after, thread with { Turns = turns });
    }

    public static UndoPlan PlanUndo(Project project, string turnId, string? changeId = null) => PrepareUndo(project, turnId, changeId).Plan;

    public static Project Undo(Project project, UndoPlan plan, bool confirmed = false)
    {
        var prepared = PrepareUndo(project, plan.TurnId, plan.ChangeId);
        if (!prepared.Plan.Matches(plan)) throw new AgentTurnException(AgentTurnError.StalePlan);
        if (plan.RequiresConfirmation && !confirmed) throw new AgentTurnException(AgentTurnError.ConfirmationRequired);
        return Finish(ProjectFrom(prepared.Document), prepared.Thread);
    }

    public static Project UndoHandEdit(Project project, string turnId, int eventIndex, AgentEvent expected)
    {
        var thread = Thread(project);
        var turnIndex = Index(thread, turnId);
        var turns = thread.Turns.ToArray();
        var turn = turns[turnIndex];
        if (eventIndex < 0 || eventIndex >= turn.Events.Count || turn.Events[eventIndex] != expected || expected.Kind != AgentEventKind.Hand)
            throw new AgentTurnException(AgentTurnError.UnknownChange);
        if (expected.Patch is not { Count: > 0 } patch) throw new AgentTurnException(AgentTurnError.Unavailable, PrunedReason);

        for (var index = turnIndex; index < turns.Length; index++)
        {
            var laterTurn = turns[index];
            var order = EditOrder(laterTurn);
            if (index == turnIndex) order = order.SkipWhile(item => item.Change || item.Index != eventIndex).Skip(1);
            foreach (var (isChange, itemIndex) in order)
            {
                var later = !isChange ? laterTurn.Events[itemIndex].Patch
                    : laterTurn.Changes[itemIndex] is { State: AgentChangeState.Applied } change ? change.Patch : null;
                if (later is not null && later.Any(item => patch.Any(other => AgentPatchPath.Overlaps(item, other))))
                    throw new AgentTurnException(AgentTurnError.Conflict);
            }
        }

        var wire = Document(project);
        foreach (var item in patch.Reverse()) AgentPatchPath.Apply(item, wire, reverse: true);
        turns[turnIndex] = turn with { Events = turn.Events.Where((_, index) => index != eventIndex).ToArray() };
        return Finish(ProjectFrom(wire), thread with { Turns = turns });
    }

    public static Project Redo(Project project, string turnId, string changeId)
    {
        var thread = Thread(project);
        var turnIndex = Index(thread, turnId);
        var turns = thread.Turns.ToArray();
        var changes = turns[turnIndex].Changes.ToList();
        var changeIndex = changes.FindIndex(change => change.Id == changeId);
        if (changeIndex < 0) throw new AgentTurnException(AgentTurnError.UnknownChange);
        var change = changes[changeIndex];
        if (change.Patch.Count == 0) throw new AgentTurnException(AgentTurnError.Unavailable, PrunedReason);
        if (change.State != AgentChangeState.Undone) throw new AgentTurnException(AgentTurnError.UnknownChange);
        var wire = Document(project);
        foreach (var patch in change.Patch) AgentPatchPath.Apply(patch, wire, reverse: false);
        changes[changeIndex] = change with { State = AgentChangeState.Applied };
        turns[turnIndex] = RefreshState(turns[turnIndex] with { Changes = changes });
        return Finish(ProjectFrom(wire), thread with { Turns = turns });
    }

    public static Project Revise(Project project, Project proposed, string turnId, string revisionId, string changeId, string label,
        string undoName, Func<Project, string?>? checkFromBasis = null, AgentReviewState reviewIfChecked = AgentReviewState.Applied,
        string? replacingChangeId = null, IReadOnlyList<AgentChangeAlternate>? alternates = null, string? chosenAlternate = null,
        IReadOnlyList<AgentOffer>? offers = null)
    {
        var thread = Thread(project);
        var index = Index(thread, turnId);
        var turns = thread.Turns.ToArray();
        if (replacingChangeId is null && !turns[index].IsPending) throw new AgentTurnException(AgentTurnError.NotPending);
        var oldChange = replacingChangeId is null ? null : turns[index].Changes.FirstOrDefault(change => change.Id == replacingChangeId)
            ?? throw new AgentTurnException(AgentTurnError.UnknownChange);
        var prepared = PrepareUndo(project, turnId, replacingChangeId);
        if (prepared.Plan.RequiresConfirmation) throw new AgentTurnException(AgentTurnError.ConfirmationRequired);
        var basis = ProjectFrom(prepared.Document);
        var revised = Change(basis, proposed, replacingChangeId ?? changeId, label, undoName);
        if (oldChange is not null && revised is not null && !AgentChangeContext.RevisionStaysOnChange(oldChange, revised, basis, project, proposed))
            throw new AgentTurnException(AgentTurnError.OutsideAim);
        // Every stored version must pass the same item rule a lone revised proposal gets, since choosing one later
        // applies its patch over this basis (preview and Keep do the same).
        if (oldChange is not null && alternates is { Count: > 1 })
        {
            foreach (var alternate in alternates.Where(item => item.Id != chosenAlternate && item.Patch.Count > 0))
            {
                var wire = (JsonObject)prepared.Document.DeepClone();
                foreach (var patch in alternate.Patch) AgentPatchPath.Apply(patch, wire, reverse: false);
                var versionProject = ProjectFrom(wire);
                if (Change(basis, versionProject, oldChange.Id, label, undoName) is { } versionChange &&
                    !AgentChangeContext.RevisionStaysOnChange(oldChange, versionChange, basis, project, versionProject))
                    throw new AgentTurnException(AgentTurnError.OutsideAim);
            }
        }
        // A revision made only of offers (quotes) replaces the set: the row holds the new versions and no patch until one of
        // them is bought.
        if (revised is null && oldChange is not null && alternates?.Any(item => item.OfferId is not null) == true)
            revised = new AgentChange(oldChange.Id, label, undoName, AgentChangeState.Applied, []);
        var version = oldChange?.ReviewVersion ?? turns[index].Changes.Select(change => change.ReviewVersion).DefaultIfEmpty(1).Max();
        if (revised is not null)
        {
            revised = revised with
            {
                PreviousLabel = oldChange?.Label,
                ClipId = oldChange?.ClipId,
                Alternates = alternates,
                ChosenAlternate = chosenAlternate,
            };
            var check = checkFromBasis?.Invoke(basis);
            revised = revised with { Version = Math.Min(version, int.MaxValue - 1) + 1, Check = check,
                Review = alternates is { Count: > 1 } || check is not null ? reviewIfChecked : AgentReviewState.Applied };
        }
        var later = turns.Skip(index + 1).SelectMany(turn => turn.Changes).Where(change => change.State == AgentChangeState.Applied).SelectMany(change => change.Patch).ToArray();
        var conflict = Diff(project, proposed).FirstOrDefault(item => later.Any(other => AgentPatchPath.Overlaps(item, other)));
        if (conflict is not null) throw new AgentTurnException(AgentTurnError.Conflict, conflict.Path);
        if (oldChange is not null && revised is null) return project;
        var original = turns[index];
        var oldOfferIds = (oldChange?.Alternates ?? []).Select(item => item.OfferId).OfType<string>().ToHashSet(StringComparer.Ordinal);
        var updatedOffers = oldOfferIds.Count == 0 ? original.Offers
            : original.Offers.Select(offer => oldOfferIds.Contains(offer.Id) && offer.State == AgentOfferState.Offered
                ? offer with { State = AgentOfferState.Declined } : offer).ToArray();
        // The new versions' offers live on the row's own turn, where preview, choose and withdraw look for them.
        if (offers is { Count: > 0 }) updatedOffers = [.. updatedOffers, .. offers];
        turns[index] = original with { Offers = updatedOffers, Changes = oldChange is null ? (revised is null ? [] : [revised]) :
            original.Changes.Select(change => change.Id == replacingChangeId ? revised! :
                original.ReviewState(change) == AgentReviewState.Kept && change.Review != AgentReviewState.Kept
                    ? change with { Review = AgentReviewState.Kept } : change).ToArray(),
            WasKept = oldChange is null ? original.WasKept : null, RevisionOf = revisionId, State = AgentTurnState.Pending };
        return Finish(proposed, thread with { Turns = turns });
    }

    private sealed record UndoAction(int Turn, int Index, bool Change, IReadOnlyList<AgentPatch> Patch, Dependency? Dependency);

    private const string HandOrderMarker = "~hand@";

    private static DateTimeOffset? HandOrder(string changeId)
    {
        var marker = changeId.LastIndexOf(HandOrderMarker, StringComparison.Ordinal);
        return marker >= 0 && UtcTimestamp.TryParse(changeId[(marker + HandOrderMarker.Length)..], out var order) ? order : null;
    }

    private static DateTimeOffset? LatestHandOrder(AgentTurn turn) => turn.Changes.Select(change => HandOrder(change.Id))
        .Concat(turn.Events.Where(item => item.Kind == AgentEventKind.Hand).Select(item => (DateTimeOffset?)item.At)).Max();

    private static IEnumerable<(bool Change, int Index)> EditOrder(AgentTurn turn) => turn.Changes.Index()
        .Select(item => (Change: true, item.Index, Order: HandOrder(item.Item.Id)))
        .Concat(turn.Events.Index().Where(item => item.Item.Kind == AgentEventKind.Hand)
            .Select(item => (Change: false, item.Index, Order: (DateTimeOffset?)item.Item.At)))
        .OrderBy(item => item.Order).ThenBy(item => item.Change).Select(item => (item.Change, item.Index));

    private static (UndoPlan Plan, JsonObject Document, AgentThread Thread) PrepareUndo(Project project, string turnId, string? changeId)
    {
        var thread = Thread(project);
        var start = Index(thread, turnId);
        var target = thread.Turns[start];
        var pendingOnly = changeId is null && target.IsPending;
        var selected = target.Changes.Index().Where(item => item.Item.State == AgentChangeState.Applied && (changeId is null || item.Item.Id == changeId)
            && (!pendingOnly || !target.IsIndividuallyKept(item.Item))).ToArray();
        if (selected.Length == 0) throw new AgentTurnException(AgentTurnError.UnknownChange);
        if (selected.Any(item => item.Item.Patch.Count == 0 && !IsUnboughtPaidAlternate(item.Item)))
            throw new AgentTurnException(AgentTurnError.Unavailable, PrunedReason);
        IReadOnlyList<AgentPatch> TargetPatch(AgentChange change) => pendingOnly
            ? change.Patch.Where(patch => !target.IsIndividuallyKept(patch)).ToArray() : change.Patch;
        var paths = selected.SelectMany(item => TargetPatch(item.Item)).ToList();
        var actions = new List<UndoAction>();
        for (var turnIndex = start; turnIndex < thread.Turns.Count; turnIndex++)
        {
            var turn = thread.Turns[turnIndex];
            var started = turnIndex != start;
            foreach (var (isChange, index) in EditOrder(turn))
            {
                if (isChange)
                {
                    var change = turn.Changes[index];
                    if (pendingOnly && turnIndex == start && turn.ReviewState(change) == AgentReviewState.Kept)
                    {
                        if (actions.SelectMany(action => action.Patch).Any(patch => change.Patch.Any(kept => AgentPatchPath.Overlaps(patch, kept))))
                            throw new AgentTurnException(AgentTurnError.Unavailable, "This undo would take back a kept change.");
                        continue;
                    }
                    var own = turnIndex == start && selected.Any(item => item.Index == index);
                    started |= own;
                    if (!started || change.State != AgentChangeState.Applied || (!own && !change.Patch.Any(item => paths.Any(other => AgentPatchPath.Overlaps(item, other))))) continue;
                    actions.Add(new(turnIndex, index, true, own ? TargetPatch(change) : change.Patch, own ? null : new(turn.Id, change.Id, change.UndoName, null)));
                    if (!own) paths.AddRange(change.Patch);
                    continue;
                }
                var item = turn.Events[index];
                if (!started || item.Patch is null) continue;
                var relevant = item.Patch.Select(patch => AgentPatchPath.HandFields(patch, paths)).OfType<AgentPatch>().ToArray();
                if (relevant.Length == 0) continue;
                actions.Add(new(turnIndex, index, false, relevant, new(turn.Id, null, item.UndoName, item.Target)));
                paths.AddRange(relevant);
            }
        }
        var wire = Document(project);
        var conflicts = new List<string>();
        var turns = thread.Turns.ToArray();
        foreach (var action in actions.AsEnumerable().Reverse())
        {
            foreach (var patch in action.Patch.Reverse())
            {
                try { AgentPatchPath.Apply(patch, wire, reverse: true); }
                catch (AgentTurnException exception) when (exception.Error == AgentTurnError.Conflict)
                {
                    AgentPatchPath.Apply(patch, wire, reverse: true, force: true);
                    if (!conflicts.Contains(patch.Path, StringComparer.Ordinal)) conflicts.Add(patch.Path);
                }
            }
            var turn = turns[action.Turn];
            if (action.Change)
            {
                var changes = turn.Changes.ToArray();
                var change = changes[action.Index];
                var remaining = change.Patch.Except(action.Patch).ToArray();
                changes[action.Index] = remaining.Length == 0 ? change with { State = AgentChangeState.Undone } : change with { Patch = remaining };
                turns[action.Turn] = turn with { Changes = changes, WasKept = turn.State == AgentTurnState.Kept ? true : turn.WasKept };
            }
            else
            {
                var events = turn.Events.ToList();
                var remaining = events[action.Index].Patch!.Select(patch => AgentPatchPath.HandFields(patch, action.Patch, remainder: true)).OfType<AgentPatch>().ToArray();
                if (remaining.Length == 0) events.RemoveAt(action.Index);
                else events[action.Index] = events[action.Index] with { Patch = remaining };
                turns[action.Turn] = turn with { Events = events };
            }
        }
        foreach (var index in actions.Where(action => action.Change).Select(action => action.Turn).Distinct()) turns[index] = RefreshState(turns[index]);
        var liveWire = conflicts.Count == 0 ? wire : Document(project);
        return (new UndoPlan(turnId, changeId, actions.Select(action => action.Dependency).OfType<Dependency>().ToArray(), conflicts.ToArray(),
            project.Id, actions.SelectMany(action => action.Patch).ToArray(),
            conflicts.ToDictionary(path => path, path => AgentPatchPath.ValueAt(path, liveWire), StringComparer.Ordinal)), wire, thread with { Turns = turns });
    }

    private static AgentTurn MarkKept(AgentTurn turn) => turn with { WasKept = true, State = turn.State == AgentTurnState.Partial ? turn.State : AgentTurnState.Kept };

    internal static AgentTurn ResolveKeptClipChanges(AgentTurn turn) => turn.IsPending && turn.Changes.Count != 0 &&
        turn.Changes.All(change => change.State != AgentChangeState.Applied || turn.IsIndividuallyKept(change)) ? MarkKept(turn) : turn;

    private static AgentTurn RefreshState(AgentTurn turn)
    {
        var applied = turn.Changes.Count(change => change.State == AgentChangeState.Applied);
        return ResolveKeptClipChanges(turn with { State = applied == 0 ? AgentTurnState.Undone : applied != turn.Changes.Count ? AgentTurnState.Partial :
            turn.WasKept == true ? AgentTurnState.Kept : AgentTurnState.Pending });
    }

    private static AgentThread Thread(Project project) => project.AgentThread ?? throw new AgentTurnException(AgentTurnError.UnknownTurn);

    private static int Index(AgentThread thread, string id)
    {
        foreach (var (index, turn) in thread.Turns.Index()) if (turn.Id == id) return index;
        throw new AgentTurnException(AgentTurnError.UnknownTurn);
    }

    private static Project Finish(Project project, AgentThread source)
    {
        var result = ProjectSerialization.ForWriting(project with { AgentThread = RetainCheckpoints(source) });
        _ = ProjectSerialization.Serialize(result);
        return result;
    }

    public static AgentThread RetainCheckpoints(AgentThread source)
    {
        var turns = source.Turns.ToList();
        while (turns.Count > AgentThreadWire.MaxTurns)
        {
            var index = turns.FindIndex(turn => !turn.IsPending && turn.State != AgentTurnState.Running);
            if (index < 0) throw new AgentTurnException(AgentTurnError.ThreadFull);
            turns.RemoveAt(index);
        }
        var kept = turns.Index().Where(item => item.Item.State == AgentTurnState.Kept || item.Item.WasKept == true).ToArray();
        foreach (var (index, turn) in kept.SkipLast(AgentThreadWire.MaxKeptCheckpoints)) turns[index] = Prune(turn);
        var thread = source with { Turns = turns };
        for (var index = 0; index < turns.Count && AgentThreadWire.Size(thread) > AgentThreadWire.MaxBytes; index++)
        {
            var turn = turns[index] with { Steps = [] };
            turns[index] = !turn.IsPending && turn.State != AgentTurnState.Running ? Prune(turn) : turn;
        }
        if (AgentThreadWire.Size(thread) > AgentThreadWire.MaxBytes) throw new AgentTurnException(AgentTurnError.ThreadFull);
        return thread with { Turns = turns.AsReadOnly() };
    }

    private static bool IsUnboughtPaidAlternate(AgentChange change) =>
        change.Alternates is { Count: > 1 } list && list.All(item => item.OfferId is not null);

    private static AgentTurn Prune(AgentTurn turn) => turn with { Changes = turn.Changes.Select(change => change with { Patch = [], Alternates = null, ChosenAlternate = null }).ToArray(),
        Events = turn.Events.Select(item => item with { Patch = null }).ToArray() };

    public static Func<Project, Project> HistoryRebase(Project before, Project after)
    {
        var patches = Diff(before, after);
        return snapshot =>
        {
            if (patches.Count == 0) return snapshot;
            var wire = Document(snapshot);
            var roots = new HashSet<string>(StringComparer.Ordinal);
            foreach (var patch in patches)
            {
                try { AgentPatchPath.Apply(patch, wire, reverse: false, force: true, rebaseOrder: true); }
                catch (AgentTurnException error) when (error.Error == AgentTurnError.Conflict) { continue; }
                roots.Add(patch.Path.Split('/')[1]);
            }
            if (roots.Count == 0) return snapshot;
            var rebased = ProjectFrom(wire);
            return snapshot with
            {
                Edits = roots.Contains("edits") ? rebased.Edits : snapshot.Edits,
                Captions = roots.Contains("captions") ? rebased.Captions : snapshot.Captions,
                ClipStyle = roots.Contains("clipStyle") ? rebased.ClipStyle : snapshot.ClipStyle,
                StyleKit = roots.Contains("styleKit") ? rebased.StyleKit : snapshot.StyleKit,
                ClipControls = roots.Contains("clipControls") ? rebased.ClipControls : snapshot.ClipControls,
                ClipEffects = roots.Contains("clipEffects") ? rebased.ClipEffects : snapshot.ClipEffects,
                Music = roots.Contains("music") ? rebased.Music : snapshot.Music,
                MotionCues = roots.Contains("motionCues") ? rebased.MotionCues : snapshot.MotionCues,
                CaptionTranslations = roots.Contains("captionTranslations") ? rebased.CaptionTranslations : snapshot.CaptionTranslations,
                VoiceLab = roots.Contains("voiceLab") ? rebased.VoiceLab : snapshot.VoiceLab,
            };
        };
    }

    private static IReadOnlyList<AgentPatch> Diff(Project before, Project after)
    {
        if (before.Id != after.Id) throw new AgentTurnException(AgentTurnError.WrongProject);
        var old = Document(before);
        var next = Document(after);
        var patches = new List<AgentPatch>();
        foreach (var root in AgentPatchPath.Roots.Order(StringComparer.Ordinal))
        {
            if (root == "voiceLab")
            {
                var older = old[root]!.AsObject();
                var newer = next[root]!.AsObject();
                foreach (var key in AgentPatchPath.VoiceUses.Order(StringComparer.Ordinal))
                    AgentPatchPath.Diff(older[key], older.ContainsKey(key), newer[key], newer.ContainsKey(key), $"/{root}/{key}", patches);
            }
            else AgentPatchPath.Diff(old[root], old.ContainsKey(root), next[root], next.ContainsKey(root), $"/{root}", patches);
        }
        if (patches.FirstOrDefault(item => !AgentPatchPath.IsValid(item)) is { } invalid) throw new AgentTurnException(AgentTurnError.InvalidPatch, invalid.Path);
        return patches.AsReadOnly();
    }

    private static JsonObject Document(Project project)
    {
        if (project.SchemaVersion < 4) project = ContextDemoProject.UpgradeToV4(project);
        var wire = JsonSerializer.SerializeToNode(project with { AgentThread = null }, ProjectJsonContext.Default.Project)!.AsObject();
        foreach (var root in AgentPatchPath.OptionalCollections) if (!wire.ContainsKey(root)) wire[root] = new JsonArray();
        // No cut edges is an empty map, so a turn's first or last edge is a patch at /edits/cutEdges/<id>, never the whole map; the
        // file still omits an empty one.
        if (wire["edits"] is JsonObject edits && edits["cutEdges"] is null) edits["cutEdges"] = new JsonObject();
        return wire;
    }

    private static Project ProjectFrom(JsonObject document) => document.Deserialize(ProjectJsonContext.Default.Project)!;
}
