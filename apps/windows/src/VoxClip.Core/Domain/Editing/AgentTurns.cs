#pragma warning disable CS1591
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;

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

    public static Project KeepEffect(Project project, AgentEffectCard card, DateTimeOffset? at = null, IReadOnlySet<string>? pinned = null)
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
        return Finish(project, history with { Turns = turns }, at ?? DateTimeOffset.UtcNow, pinned);
    }

    public static Project UpdateEffect(Project project, JsonElement effect, AgentEffectCard card, IReadOnlySet<string>? pinned = null)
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
        return Finish(next, history with { Turns = turns }, pinned: pinned);
    }

    public static Project UndoEffects(Project project, IReadOnlyList<AgentEffectCard> cards, DateTimeOffset? at = null, IReadOnlySet<string>? pinned = null)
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
            project = Undo(project, plan, at: at, pinned: pinned);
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

    public static AgentChange? Change(Project before, Project after, string id, string label, string undoName, string? turnId = null)
    {
        var patch = Diff(before, after);
        var turn = turnId is not null
            ? before.AgentThread?.Turns.FirstOrDefault(item => item.Id == turnId)
            : before.AgentThread?.Turns.LastOrDefault(item => item.State != AgentTurnState.Queued);
        if (turn is { State: AgentTurnState.Running } && LatestHandOrder(turn) is { } order)
            id += HandOrderMarker + UtcTimestamp.Format(order);
        return patch.Count == 0 ? null : new(id, label, undoName, AgentChangeState.Applied, patch);
    }

    /// <summary>A resumed turn's row as it goes out again (#112): its new state and stamp replace the saved row through the
    /// same bounded pass as a recorded turn, so a row the thread can't hold is refused and the saved checkpoint stays.</summary>
    public static Project Resume(AgentTurn turn, Project project, IReadOnlySet<string>? pinned = null)
    {
        if (project.AgentThread is not { } thread) throw new AgentTurnException(AgentTurnError.NotPending);
        var turns = thread.Turns.ToArray();
        var index = Array.FindIndex(turns, existing => existing.Id == turn.Id);
        if (index < 0) throw new AgentTurnException(AgentTurnError.NotPending);
        turns[index] = turn;
        return Finish(project, thread with { Turns = turns }, pinned: pinned);
    }

    /// <summary>Records a turn checkpoint. Retention never evicts or prunes a <paramref name="pinned"/> row, as a turn that is
    /// resuming. A new queued row goes before the queued row <paramref name="queuedBefore"/> when that one is saved, so the
    /// file keeps the queue's order (#112).</summary>
    public static Project Record(AgentTurn turn, Project project, string threadId, IReadOnlySet<string>? pinned = null,
        string? queuedBefore = null)
    {
        var thread = project.AgentThread ?? new(threadId, AgentMode.Propose, []);
        if (thread.Id != threadId) throw new AgentTurnException(AgentTurnError.WrongProject);
        turn = turn with { Summary = string.Concat(turn.Summary.EnumerateRunes().Take(600)), Steps = turn.Steps.TakeLast(24).ToArray() };
        var turns = thread.Turns.ToList();
        var index = turns.FindIndex(existing => existing.Id == turn.Id);
        if (index < 0)
        {
            if (turn.State == AgentTurnState.Queued)
            {
                var before = queuedBefore is null ? -1
                    : turns.FindIndex(existing => existing.Id == queuedBefore && existing.State == AgentTurnState.Queued);
                if (before < 0) turns.Add(turn);
                else turns.Insert(before, turn);
            }
            else
            {
                var insertAt = turns.FindIndex(existing => existing.State == AgentTurnState.Queued);
                if (insertAt < 0) turns.Add(turn);
                else turns.Insert(insertAt, turn);
            }
        }
        else
        {
            var previousState = turns[index].State;
            if (previousState is not (AgentTurnState.Running or AgentTurnState.Queued)) throw new AgentTurnException(AgentTurnError.NotPending);
            // A turn only moves forward: a late queued snapshot never replaces one that started.
            if (previousState == AgentTurnState.Running && turn.State == AgentTurnState.Queued) throw new AgentTurnException(AgentTurnError.NotPending);
            if (previousState == AgentTurnState.Queued && turn.State != AgentTurnState.Queued)
            {
                turns.RemoveAt(index);
                var insertAt = turns.FindIndex(existing => existing.State == AgentTurnState.Queued);
                if (insertAt < 0) turns.Add(turn);
                else turns.Insert(insertAt, turn);
            }
            else
            {
                turns[index] = turn;
            }
        }
        return Finish(project, thread with { Turns = turns }, pinned: pinned);
    }

    /// Removes a turn that started but did nothing yet (no changes, offers or events), as when a CLI
    /// couldn't reach VoxClip's tools. Any other turn stays.
    public static Project RemoveUnstarted(Project project, string turnId, IReadOnlySet<string>? pinned = null)
    {
        if (project.AgentThread is not { } thread) return project;
        var turns = thread.Turns.ToList();
        var index = turns.FindIndex(existing => existing.Id == turnId &&
            existing.State is AgentTurnState.Running or AgentTurnState.Queued &&
            existing.Changes.Count == 0 && existing.Offers.Count == 0 && existing.Events.Count == 0);
        if (index < 0) return project;
        turns.RemoveAt(index);
        return Finish(project, thread with { Turns = turns }, pinned: pinned);
    }

    /// <summary>Whether the thread has somewhere durable for a paid receipt (#112): a history row that isn't a queued request,
    /// or room for the kept receipt row a charge adds. Without it a priced action is disabled with the full-chat reason,
    /// before any charge. Byte room for receipts is follow-up #132.</summary>
    public static bool HasReceiptRoom(Project project)
    {
        var turns = project.AgentThread?.Turns ?? [];
        return turns.Any(turn => turn.State != AgentTurnState.Queued) || turns.Count < AgentThreadWire.MaxTurns;
    }

    /// <summary>Settles a turn whose run ended without a saved terminal state, because its terminal save failed or a CLI
    /// couldn't reach VoxClip's tools (#112). A truly empty reservation goes. Any other row keeps its last saved checkpoint,
    /// with its steps, changes and paid events, and takes a terminal state, so no saved row is left running without a live
    /// run.</summary>
    public static Project SettleUnsaved(Project project, string turnId, bool stopped, DateTimeOffset at, IReadOnlySet<string>? pinned = null)
    {
        if (project.AgentThread is not { } thread) return project;
        var turns = thread.Turns.ToList();
        var index = turns.FindIndex(existing => existing.Id == turnId && existing.State is AgentTurnState.Running or AgentTurnState.Queued);
        if (index < 0) return project;
        var turn = turns[index];
        if (turn.Steps.Count == 0 && turn.Changes.Count == 0 && turn.Offers.Count == 0 && turn.Events.Count == 0) turns.RemoveAt(index);
        else
        {
            var state = stopped ? AgentTurnState.Stopped : turn.Changes.Count == 0 ? AgentTurnState.Failed : AgentTurnState.Partial;
            turns[index] = turn with { State = state, CompletedAt = turn.CompletedAt ?? at };
            // The smallest terminal change that fits (#112): when the time it ended doesn't fit the thread, the row settles
            // without it rather than being left running.
            try { return Finish(project, thread with { Turns = turns }, pinned: pinned); }
            catch (AgentTurnException error) when (error.Error == AgentTurnError.ThreadFull)
            {
                turns[index] = turn with { State = state };
            }
        }
        return Finish(project, thread with { Turns = turns }, pinned: pinned);
    }

    public static Project RemoveQueued(Project project, string turnId, IReadOnlySet<string>? pinned = null)
    {
        if (project.AgentThread is not { } thread) return project;
        var turns = thread.Turns.ToList();
        var index = turns.FindIndex(existing => existing.Id == turnId && existing.State == AgentTurnState.Queued);
        if (index < 0) return project;
        var removed = turns[index];
        turns.RemoveAt(index);
        // A paid receipt never leaves with a queued request: it moves to the history (#112).
        FileReceipts(turns, [.. removed.Events.Where(entry => entry.Kind == AgentEventKind.Bought)], sourceTurnId: null);
        return Finish(project, thread with { Turns = turns }, pinned: pinned);
    }

    /// <summary>Records a paid charge that has no offer row, as a learning request (#113). The receipt goes on its source
    /// turn while that turn is in the history, else on the latest history row, never on a queued request that × can remove
    /// (#112). With no history row, a kept receipt row holds it, so a reopened editor still counts the charge against the
    /// cap.</summary>
    public static Project RecordCharge(Project project, AgentEvent receipt, string? sourceTurnId, AgentMode mode = AgentMode.Propose, string? receiptRowId = null)
    {
        var thread = project.AgentThread ?? new AgentThread($"agent-{project.Id}", mode, []);
        var turns = thread.Turns.ToList();
        FileReceipts(turns, [receipt], sourceTurnId, receiptRowId);
        return project with { AgentThread = thread with { Turns = turns } };
    }

    private static void FileReceipts(List<AgentTurn> turns, IReadOnlyList<AgentEvent> receipts, string? sourceTurnId, string? receiptRowId = null)
    {
        if (receipts.Count == 0) return;
        var index = sourceTurnId is null ? -1 : turns.FindLastIndex(turn => turn.Id == sourceTurnId && turn.State != AgentTurnState.Queued);
        if (index < 0) index = turns.FindLastIndex(turn => turn.State != AgentTurnState.Queued);
        if (index < 0 && turns.Count >= AgentThreadWire.MaxTurns) index = turns.Count - 1;
        if (index >= 0)
        {
            turns[index] = turns[index] with { Events = [.. turns[index].Events, .. receipts] };
            return;
        }
        var first = receipts[0];
        var label = first.UndoName.StartsWith("Bought: ", StringComparison.Ordinal) ? first.UndoName["Bought: ".Length..] : first.UndoName;
        if (label.LastIndexOf(" · $", StringComparison.Ordinal) is var price and >= 0) label = label[..price];
        var availableId = turns.Any(turn => turn.Id == receiptRowId) ? null : receiptRowId;
        var row = new AgentTurn(availableId ?? $"run-{Guid.NewGuid():N}", AgentTurnKind.Run, first.At, new(label, []), "", "", "", [],
            AgentTurnState.Kept, [], [], [.. receipts]) { CompletedAt = first.At };
        var queued = turns.FindIndex(turn => turn.State == AgentTurnState.Queued);
        turns.Insert(queued < 0 ? turns.Count : queued, row);
    }

    /// <summary><paramref name="automatic"/> is Claude mode's own keep: it records no creator decision (#113).</summary>
    public static Project Keep(Project project, string turnId, DateTimeOffset? at = null, bool automatic = false, IReadOnlySet<string>? pinned = null)
    {
        var thread = Thread(project);
        var index = Index(thread, turnId);
        var turns = thread.Turns.ToArray();
        if (!turns[index].IsPending) throw new AgentTurnException(AgentTurnError.NotPending);
        if (HasUnboundChosenAlternate(turns[index]))
            throw new AgentTurnException(AgentTurnError.Unavailable, "Generate a version before keeping this change.");
        turns[index] = MarkKept(turns[index]);
        return Finish(project, thread with { Turns = turns }, Decided(at, automatic), pinned);
    }

    public static Project KeepAll(Project project, DateTimeOffset? at = null, IReadOnlySet<string>? pinned = null)
    {
        if (project.AgentThread is not { } thread) return project;
        var changed = false;
        var turns = thread.Turns.Select(turn =>
        {
            if (!turn.IsPending || HasUnboundChosenAlternate(turn)) return turn;
            changed = true;
            return MarkKept(turn);
        }).ToArray();
        return changed ? Finish(project, thread with { Turns = turns }, at ?? DateTimeOffset.UtcNow, pinned) : project;
    }

    public static Project KeepSafe(Project project, DateTimeOffset? at = null, IReadOnlySet<string>? pinned = null)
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
        return changed ? Finish(project, thread with { Turns = turns }, at ?? DateTimeOffset.UtcNow, pinned) : project;
    }

    /// <summary><paramref name="automatic"/> is Claude mode's own keep: it records no creator decision (#113).</summary>
    public static Project KeepChange(Project project, string turnId, string changeId, DateTimeOffset? at = null, bool automatic = false, IReadOnlySet<string>? pinned = null)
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
            return ChooseAlternate(project, turnId, changeId, chosen, at: at, automatic: automatic, pinned: pinned);
        turn = AgentClipReference.KeepAddedClips(ref project, turn, change);
        changes[changeIndex] = change with { Review = AgentReviewState.Kept, Version = change.ReviewVersion };
        turns[turnIndex] = ResolveKeptClipChanges(turn with { Changes = changes });
        return Finish(project, thread with { Turns = turns }, Decided(at, automatic), pinned);
    }

    /// <summary>Claude mode keeps the version it chose for one row and leaves that row's other versions one click away under
    /// Done. The turn's other rows keep their own review state.</summary>
    public static Project KeepVersions(Project project, string turnId, string changeId, IReadOnlySet<string>? pinned = null)
    {
        var thread = Thread(project);
        var turns = thread.Turns.ToArray();
        var turnIndex = Index(thread, turnId);
        var turn = turns[turnIndex];
        var changes = turn.Changes.ToArray();
        var changeIndex = Array.FindIndex(changes, change => change.Id == changeId && change.State == AgentChangeState.Applied);
        if (changeIndex < 0) throw new AgentTurnException(AgentTurnError.UnknownChange);
        var change = changes[changeIndex];
        if (IsChosenAlternateUnbound(change, turn))
            throw new AgentTurnException(AgentTurnError.Unavailable, "Generate a version before keeping this change.");
        turn = AgentClipReference.KeepAddedClips(ref project, turn, change);
        changes[changeIndex] = change with { Review = AgentReviewState.Kept, Version = change.ReviewVersion };
        turns[turnIndex] = ResolveKeptClipChanges(turn with { Changes = changes });
        return Finish(project, thread with { Turns = turns }, pinned: pinned);
    }

    /// <summary>Why a version can't be bound while its turn can still publish.</summary>
    public const string WaitForTurn = "Wait for this turn to finish.";
    /// <summary>Why a late bind is refused when its offer was withdrawn (via Keep, Undo or Revise).</summary>
    public const string WithdrawnTake = "This version was withdrawn, so its take wasn't placed. The take and its receipt are kept.";
    /// <summary>Why binding requires a bought offer first.</summary>
    public const string GenerateBeforeBinding = "Generate this version's take before using it here.";

    public sealed record AlternateBasisResult(Project Basis, string TurnId, string ChangeId, string AlternateId, AgentOffer Offer);

    /// <summary>Returns the basis snapshot on which a paid alternate should be built, without any sibling version's applied edits (#129 Invariant 2).</summary>
    public static AlternateBasisResult AlternateBasis(Project project, string offerId, string? publishingTurnId = null)
    {
        var (turn, change, alternate, offer) = FindAlternateByOffer(project, offerId, publishingTurnId);
        if (change.Patch.Count == 0) return new(project, turn.Id, change.Id, alternate.Id, offer);
        var prepared = PrepareUndo(project, turn.Id, change.Id);
        if (prepared.Plan.RequiresConfirmation) throw new AgentTurnException(AgentTurnError.ConfirmationRequired);
        return new(ProjectFrom(prepared.Document), turn.Id, change.Id, alternate.Id, offer);
    }

    /// <summary>Binds a generated take or music bed to the alternate matching <paramref name="offerId"/> (#129 Invariants 2, 4, 5).</summary>
    public static Project BindAlternateByOffer(Project project, Project basis, Project placed, string offerId,
        string? publishingTurnId = null, IReadOnlySet<string>? pinned = null)
    {
        if (project.AgentThread is not { } thread) throw new AgentTurnException(AgentTurnError.Unavailable, WithdrawnTake);
        var (turnIndex, changeIndex, alternateIndex) = LocateAlternateByOffer(thread, offerId);
        if (turnIndex < 0) throw new AgentTurnException(AgentTurnError.Unavailable, WithdrawnTake);
        var turns = thread.Turns.ToArray();
        var turn = turns[turnIndex];
        if (publishingTurnId is not null && publishingTurnId == turn.Id)
            throw new AgentTurnException(AgentTurnError.Unavailable, WaitForTurn);
        var offer = turn.Offers.FirstOrDefault(item => item.Id == offerId)
            ?? throw new AgentTurnException(AgentTurnError.Unavailable, WithdrawnTake);
        if (offer.State != AgentOfferState.Bought)
            throw new AgentTurnException(AgentTurnError.Unavailable, GenerateBeforeBinding);

        var patch = Diff(basis, placed);
        if (patch.Count == 0) throw new AgentTurnException(AgentTurnError.InvalidPatch, "/");
        ValidateAlternateOfferPatch(patch, offer, basis, placed);

        var changes = turn.Changes.ToArray();
        var change = changes[changeIndex];
        var alternates = change.Alternates!.ToArray();
        var alternate = alternates[alternateIndex];

        JsonObject liveBasisWire;
        if (change.Patch.Count == 0)
        {
            liveBasisWire = Document(project);
        }
        else
        {
            var prepared = PrepareUndo(project, turn.Id, change.Id);
            if (prepared.Plan.RequiresConfirmation) throw new AgentTurnException(AgentTurnError.ConfirmationRequired);
            liveBasisWire = prepared.Document;
        }

        var mergedProject = MergeVoiceLabPools(placed, project);
        foreach (var item in patch) AgentPatchPath.Apply(item, liveBasisWire, reverse: false);
        var liveWithPatch = MergeVoiceLabPools(placed, ProjectFrom(liveBasisWire));
        try
        {
            VoiceLabProject.Validate(liveWithPatch);
            MusicProject.Validate(liveWithPatch);
        }
        catch (Exception)
        {
            throw new AgentTurnException(AgentTurnError.Conflict, patch[0].Path);
        }

        Project next;
        if (alternate.Id == change.ChosenAlternate)
        {
            var later = turns.Skip(turnIndex + 1).SelectMany(item => item.Changes)
                .Where(item => item.State == AgentChangeState.Applied).SelectMany(item => item.Patch).ToArray();
            var conflict = Diff(project, liveWithPatch).FirstOrDefault(item => later.Any(other => AgentPatchPath.Overlaps(item, other)));
            if (conflict is not null) throw new AgentTurnException(AgentTurnError.Conflict, conflict.Path);
            next = liveWithPatch;
            change = change with { Patch = patch };
        }
        else
        {
            next = mergedProject;
        }

        alternates[alternateIndex] = alternate with { Patch = patch };
        changes[changeIndex] = change with { Alternates = alternates };
        turns[turnIndex] = turn with { Changes = changes };
        return Finish(next, thread with { Turns = turns }, pinned: pinned);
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
        if (alternate.Patch.Count == 0)
            throw alternate.OfferId is not null
                ? new AgentTurnException(AgentTurnError.Unavailable, "Generate to hear this version first.")
                : new AgentTurnException(AgentTurnError.UnknownChange);
        if (alternate.Id == change.ChosenAlternate && change.Patch.Count > 0) return project;
        JsonObject wire;
        if (change.Patch.Count == 0)
        {
            wire = Document(project);
        }
        else
        {
            var prepared = PrepareUndo(project, turnId, changeId);
            if (prepared.Plan.RequiresConfirmation) throw new AgentTurnException(AgentTurnError.ConfirmationRequired);
            wire = prepared.Document;
        }
        foreach (var patch in alternate.Patch) AgentPatchPath.Apply(patch, wire, reverse: false);
        return ProjectFrom(wire);
    }

    /// <summary>Why a revision is refused when its aimed change was kept, chosen or undone while the turn ran (#114 T4).</summary>
    public const string StaleRevision = "stale: the aimed change was kept or undone while this turn ran. Nothing changed.";

    /// <summary>Keeps one version of a change. A creator's choice records <c>decidedAt</c>; <paramref name="automatic"/> is Claude
    /// mode's own keep, which records none (#113).</summary>
    public static Project ChooseAlternate(Project project, string turnId, string changeId, string alternateId,
        DateTimeOffset? at = null, bool automatic = false, IReadOnlySet<string>? pinned = null)
    {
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
        if (chosen.Patch.Count == 0)
            throw chosen.OfferId is not null
                ? new AgentTurnException(AgentTurnError.Unavailable, "Generate this version before keeping it.")
                : new AgentTurnException(AgentTurnError.UnknownChange);
        if (chosen.OfferId is { } chosenOfferId && turn.Offers.FirstOrDefault(item => item.Id == chosenOfferId)?.State != AgentOfferState.Bought)
            throw new AgentTurnException(AgentTurnError.Unavailable, "Generate this version before keeping it.");

        var next = project;
        if (chosen.Id != change.ChosenAlternate || change.Patch.Count == 0)
        {
            JsonObject wire;
            if (change.Patch.Count == 0)
            {
                wire = Document(project);
            }
            else
            {
                var prepared = PrepareUndo(project, turnId, changeId);
                if (prepared.Plan.RequiresConfirmation) throw new AgentTurnException(AgentTurnError.ConfirmationRequired);
                wire = prepared.Document;
            }
            foreach (var patch in chosen.Patch) AgentPatchPath.Apply(patch, wire, reverse: false);
            next = ProjectFrom(wire);
            var later = turns.Skip(turnIndex + 1).SelectMany(item => item.Changes)
                .Where(item => item.State == AgentChangeState.Applied).SelectMany(item => item.Patch).ToArray();
            var conflict = Diff(project, next).FirstOrDefault(item => later.Any(other => AgentPatchPath.Overlaps(item, other)));
            if (conflict is not null) throw new AgentTurnException(AgentTurnError.Conflict, conflict.Path);
        }

        var withdrawnOffers = alternates!.Where(item => item.Id != chosen.Id).Select(item => item.OfferId).OfType<string>().ToHashSet(StringComparer.Ordinal);
        if (withdrawnOffers.Count > 0)
            turn = turn with { Offers = DeclineOffers(turn.Offers, withdrawnOffers) };

        var updated = change with
        {
            Patch = chosen.Patch,
            Check = chosen.Check,
            Review = AgentReviewState.Kept,
            Version = change.ReviewVersion,
            Alternates = null,
            ChosenAlternate = null,
        };
        turn = AgentClipReference.KeepAddedClips(ref next, turn, updated);
        changes[changeIndex] = updated;
        turns[turnIndex] = ResolveKeptClipChanges(turn with { Changes = changes });
        return Finish(next, thread with { Turns = turns }, Decided(at, automatic), pinned);
    }

    /// <summary>A restored snapshot's queued rows are the chat's (#112): the snapshot's own are replaced by
    /// <paramref name="rows"/>, the saved rows of the requests the chat still holds queued or held, in its order. Undo never
    /// brings back a request that ran or was removed, and never drops one that still waits. <paramref name="fallback"/> gives a
    /// snapshot without a chat its thread back.</summary>
    public static Project ReplacingQueuedRows(Project project, IReadOnlyList<AgentTurn> rows, AgentThread? fallback)
    {
        var thread = project.AgentThread ?? (rows.Count > 0 && fallback is not null ? fallback with { Turns = [] } : null);
        if (thread is null) return project;
        var keptIds = rows.Where(row => row.State == AgentTurnState.Queued).Select(row => row.Id).ToHashSet(StringComparer.Ordinal);
        var droppedReceipts = thread.Turns
            .Where(turn => turn.State == AgentTurnState.Queued && !keptIds.Contains(turn.Id))
            .SelectMany(turn => turn.Events.Where(entry => entry.Kind == AgentEventKind.Bought))
            .ToArray();
        var kept = thread.Turns.Where(turn => turn.State != AgentTurnState.Queued).ToList();
        var present = kept.Select(turn => turn.Id).ToHashSet(StringComparer.Ordinal);
        kept.AddRange(rows.Where(row => row.State == AgentTurnState.Queued && !present.Contains(row.Id)));
        // A legacy queued row can hold a receipt. Dropping the row on Undo must not drop the spend (MERGE4).
        var filed = kept.SelectMany(turn => turn.Events).Where(entry => entry.Kind == AgentEventKind.Bought).ToHashSet();
        FileReceipts(kept, [.. droppedReceipts.Where(entry => !filed.Contains(entry))], sourceTurnId: null);
        return project with { AgentThread = thread with { Turns = kept } };
    }

    /// <summary>A running turn with no live session behind it is stopped: on load, and when Undo or Redo restores a snapshot,
    /// which never brings back a live turn. <paramref name="liveTurnIds"/> are the turns a session runs right now, if any
    /// (#114 round 7, #112).</summary>
    public static Project RecoveringAfterRelaunch(Project project, IReadOnlySet<string>? liveTurnIds = null) => project.AgentThread is { } thread
        ? project with { AgentThread = thread with { Turns = thread.Turns.Select(turn => turn.State == AgentTurnState.Running && liveTurnIds?.Contains(turn.Id) != true
            ? turn with { State = AgentTurnState.Stopped } : turn).ToArray() } } : project;

    public static Project LogHandEdit(Project before, Project after, string undoName, string target, DateTimeOffset at, IReadOnlySet<string>? pinned = null)
    {
        if (before.AgentThread is not { Turns.Count: > 0 } thread) return after;
        var watched = thread.Turns.SelectMany(turn => turn.Changes).Where(change => change.State == AgentChangeState.Applied).SelectMany(change => change.Patch).ToArray();
        if (watched.Length == 0) return after;
        var all = Diff(before, after);
        var patch = WithClipsAndScenes(all.Select(item => AgentPatchPath.HandFields(item, watched)).OfType<AgentPatch>().ToArray(), all,
            [.. before.Scenes, .. after.Scenes]);
        if (patch.Length == 0) return after;
        var turns = thread.Turns.ToArray();
        // Hand edits belong to the history, never to a queued request: removing that request must not take them along.
        var last = Array.FindLastIndex(turns, turn => turn.State != AgentTurnState.Queued);
        if (last < 0) return after;
        if (UtcTimestamp.TryRound(at, out var rounded))
            at = LatestHandOrder(turns[last]) is { } order && rounded <= order ? order.AddMilliseconds(1) : rounded;
        turns[last] = turns[last] with { Events = [.. turns[last].Events, new(AgentEventKind.Hand, undoName, target, at, patch)] };
        return Finish(after, thread with { Turns = turns }, pinned: pinned);
    }

    /// <summary>A clip and everything of its own go and come back together: removing a clip removes its graphics, music,
    /// effects, controls, motion, caption translations and whole-clip voice in the same step, so a hand edit that logs a
    /// whole clip, or a whole scene, logs every whole entry of that clip the same edit added or removed, and Undo beside it
    /// brings them all back, as on the Mac (lead, review of the scene engine; review 5, cause 4).</summary>
    internal static AgentPatch[] WithClipsAndScenes(AgentPatch[] kept, IReadOnlyList<AgentPatch> all, IReadOnlyList<JsonElement> scenes)
    {
        string? ClipId(AgentPatch item)
        {
            if (AgentPatchPath.Tokens(item.Path) is not { } tokens) return null;
            if (tokens is [{ Name: "edits", Member: false }, { Name: "clips", Member: false }, { Member: true } clip]) return clip.Name;
            if (tokens is [{ Name: "scenes", Member: false }, { Member: true } scene])
                return scenes.Where(entry => entry.GetProperty("id").GetString() == scene.Name).Select(entry => entry.GetProperty("clipId").GetString()).FirstOrDefault();
            return null;
        }
        string? OwnerClipId(AgentPatch item)
        {
            if (ClipId(item) is { } id) return id;
            if (AgentPatchPath.Tokens(item.Path) is not { } tokens) return null;
            var entry = item.BeforeMissing == true ? item.After : item.Before;
            string? Field(string name) => entry.ValueKind == JsonValueKind.Object && entry.TryGetProperty(name, out var value) &&
                value.ValueKind == JsonValueKind.String ? value.GetString() : null;
            return tokens switch
            {
                [{ Name: "clipControls", Member: false }, { Member: true } controls] => controls.Name,
                [{ Name: "music" or "clipEffects" or "captionTranslations", Member: false }, { Member: true }] => Field("clipId"),
                [{ Name: "voiceLab", Member: false }, { Name: "wholeClipRevoices", Member: false }, { Member: true }] => Field("clipId"),
                [{ Name: "motionCues", Member: false }, { Member: true }] => Field("clipID"),
                _ => null,
            };
        }
        var clips = kept.Select(ClipId).OfType<string>().ToHashSet(StringComparer.Ordinal);
        if (clips.Count == 0) return kept;
        var paths = kept.Select(item => item.Path).ToHashSet(StringComparer.Ordinal);
        return [.. kept, .. all.Where(item => !paths.Contains(item.Path) && OwnerClipId(item) is { } id && clips.Contains(id))];
    }

    public static UndoPlan PlanUndo(Project project, string turnId, string? changeId = null) => PrepareUndo(project, turnId, changeId).Plan;

    public static Project Undo(Project project, UndoPlan plan, bool confirmed = false, DateTimeOffset? at = null, IReadOnlySet<string>? pinned = null)
    {
        var prepared = PrepareUndo(project, plan.TurnId, plan.ChangeId);
        if (!prepared.Plan.Matches(plan)) throw new AgentTurnException(AgentTurnError.StalePlan);
        if (plan.RequiresConfirmation && !confirmed) throw new AgentTurnException(AgentTurnError.ConfirmationRequired);
        return Finish(ProjectFrom(prepared.Document), prepared.Thread, at ?? DateTimeOffset.UtcNow, pinned);
    }

    public static Project UndoHandEdit(Project project, string turnId, int eventIndex, AgentEvent expected, IReadOnlySet<string>? pinned = null)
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
        return Finish(ProjectFrom(wire), thread with { Turns = turns }, pinned: pinned);
    }

    public static Project Redo(Project project, string turnId, string changeId, DateTimeOffset? at = null, IReadOnlySet<string>? pinned = null)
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
        // A page's data comes back only with the files and layers it was written on (review 5, cause 4): an earlier change
        // of the same page undone with this one, or after it, is redone first, as a dependent row's base is.
        var earlier = turns.Take(turnIndex + 1).SelectMany((turn, offset) =>
        {
            var rows = EditOrder(turn).Where(item => item.Change).Select(item => turn.Changes[item.Index]);
            return offset == turnIndex ? rows.TakeWhile(row => row.Id != changeId) : rows;
        }).ToArray();
        var page = earlier.LastOrDefault(row => row.State == AgentChangeState.Undone &&
            (row.DecidedAt is not { } undone || change.DecidedAt is not { } decided || undone >= decided) &&
            row.Patch.Any(patch => change.Patch.Any(other => AgentPatchPath.SamePage(patch, other))));
        if (page is not null) throw new AgentTurnException(AgentTurnError.Unavailable, $"Redo \u201C{page.Label}\u201D first: this change was made on it.");
        var wire = Document(project);
        foreach (var patch in change.Patch) AgentPatchPath.Apply(patch, wire, reverse: false);
        changes[changeIndex] = change with { State = AgentChangeState.Applied };
        turns[turnIndex] = RefreshState(turns[turnIndex] with { Changes = changes });
        return Finish(ProjectFrom(wire), thread with { Turns = turns }, at ?? DateTimeOffset.UtcNow, pinned);
    }

    public static Project Revise(Project project, Project proposed, string turnId, string revisionId, string changeId, string label,
        string undoName, Func<Project, string?>? checkFromBasis = null, AgentReviewState reviewIfChecked = AgentReviewState.Applied,
        string? replacingChangeId = null, IReadOnlyList<AgentChangeAlternate>? alternates = null, string? chosenAlternate = null,
        IReadOnlySet<string>? pinned = null, IReadOnlyList<AgentOffer>? offers = null)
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
        var newOffers = offers ?? [];
        var revised = Change(basis, proposed, replacingChangeId ?? changeId, label, undoName);
        if (revised is null && alternates is { Count: > 1 } && alternates.Any(alt => alt.OfferId is not null))
            revised = new AgentChange(replacingChangeId ?? changeId, label, undoName, AgentChangeState.Applied, []);
        var originalOffers = turns[index].Offers;
        if (oldChange is not null && revised is { Patch.Count: > 0 } &&
            !AgentChangeContext.RevisionStaysOnChange(oldChange, revised, basis, project, proposed, originalOffers))
            throw new AgentTurnException(AgentTurnError.OutsideAim);
        // Every stored version (free patches and paid offers alike) must pass the original row's item rule (#129 Invariant 1).
        if (oldChange is not null && alternates is { Count: > 1 })
        {
            foreach (var alternate in alternates)
            {
                if (alternate.Id != chosenAlternate && alternate.Patch.Count > 0)
                {
                    var wire = (JsonObject)prepared.Document.DeepClone();
                    foreach (var patch in alternate.Patch) AgentPatchPath.Apply(patch, wire, reverse: false);
                    var versionProject = ProjectFrom(wire);
                    if (Change(basis, versionProject, oldChange.Id, label, undoName) is { } versionChange &&
                        !AgentChangeContext.RevisionStaysOnChange(oldChange, versionChange, basis, project, versionProject, originalOffers))
                        throw new AgentTurnException(AgentTurnError.OutsideAim);
                }
                if (alternate.OfferId is { } altOfferId)
                {
                    var altOffer = newOffers.FirstOrDefault(item => item.Id == altOfferId)
                        ?? throw new AgentTurnException(AgentTurnError.OutsideAim);
                    if (!AgentChangeContext.RevisionOfferStaysOnChange(oldChange, originalOffers, altOffer, basis, project))
                        throw new AgentTurnException(AgentTurnError.OutsideAim);
                }
            }
        }
        var version = oldChange?.ReviewVersion ?? turns[index].Changes.Select(change => change.ReviewVersion).DefaultIfEmpty(1).Max();
        var chosenIsUnbound = chosenAlternate is not null &&
            alternates?.FirstOrDefault(item => item.Id == chosenAlternate)?.Patch.Count == 0;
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
                Review = chosenIsUnbound ? AgentReviewState.NeedsYou
                    : alternates is { Count: > 1 } || check is not null ? reviewIfChecked : AgentReviewState.Applied };
        }
        var later = turns.Skip(index + 1).SelectMany(turn => turn.Changes).Where(change => change.State == AgentChangeState.Applied).SelectMany(change => change.Patch).ToArray();
        var conflict = Diff(project, proposed).FirstOrDefault(item => later.Any(other => AgentPatchPath.Overlaps(item, other)));
        if (conflict is not null) throw new AgentTurnException(AgentTurnError.Conflict, conflict.Path);
        if (oldChange is not null && revised is null) return project;
        var original = turns[index];
        var replacedChanges = oldChange is not null ? [oldChange] : original.Changes;
        var withdrawnOfferIds = replacedChanges.SelectMany(change => change.Alternates ?? [])
            .Select(alt => alt.OfferId).OfType<string>().ToHashSet(StringComparer.Ordinal);
        var updatedOffers = withdrawnOfferIds.Count > 0 ? DeclineOffers(original.Offers, withdrawnOfferIds) : original.Offers;
        if (newOffers.Count > 0)
        {
            var existingOfferIds = updatedOffers.Select(item => item.Id).ToHashSet(StringComparer.Ordinal);
            if (newOffers.Any(item => !existingOfferIds.Add(item.Id)))
                throw new AgentTurnException(AgentTurnError.Conflict, "/agentThread/offers");
            updatedOffers = [.. updatedOffers, .. newOffers];
        }
        turns[index] = original with { Changes = oldChange is null ? (revised is null ? [] : [revised]) :
            original.Changes.Select(change => change.Id == replacingChangeId ? revised! :
                original.ReviewState(change) == AgentReviewState.Kept && change.Review != AgentReviewState.Kept
                    ? change with { Review = AgentReviewState.Kept } : change).ToArray(),
            Offers = updatedOffers,
            WasKept = oldChange is null && !chosenIsUnbound ? original.WasKept : null, RevisionOf = revisionId, State = AgentTurnState.Pending };
        return Finish(proposed, thread with { Turns = turns }, pinned: pinned);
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
        if (selected.Any(item => item.Item.Patch.Count == 0 && !item.Item.HasAlternates))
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
                var offers = turn.Offers;
                if (remaining.Length == 0 && change.Alternates is { Count: > 0 })
                {
                    var undoneOfferIds = change.Alternates.Select(alt => alt.OfferId).OfType<string>().ToHashSet(StringComparer.Ordinal);
                    if (undoneOfferIds.Count > 0) offers = DeclineOffers(offers, undoneOfferIds);
                }
                turns[action.Turn] = turn with { Changes = changes, Offers = offers, WasKept = turn.State == AgentTurnState.Kept ? true : turn.WasKept };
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

    private static AgentThread StampDecisions(AgentThread thread, AgentThread? before, DateTimeOffset? at)
    {
        var previous = new Dictionary<(string, string), AgentReviewState>();
        foreach (var turn in before?.Turns ?? [])
            foreach (var change in turn.Changes) previous[(turn.Id, change.Id)] = turn.ReviewState(change);
        AgentTurn[]? turns = null;
        for (var turnIndex = 0; turnIndex < thread.Turns.Count; turnIndex++)
        {
            var turn = thread.Turns[turnIndex];
            AgentChange[]? changes = null;
            for (var changeIndex = 0; changeIndex < turn.Changes.Count; changeIndex++)
            {
                var change = turn.Changes[changeIndex];
                var now = turn.ReviewState(change);
                AgentChange? next = null;
                if (now is not (AgentReviewState.Kept or AgentReviewState.Undone)) { if (change.DecidedAt is not null) next = change with { DecidedAt = null }; }
                else if (at is { } time && (!previous.TryGetValue((turn.Id, change.Id), out var was) || was != now)) next = change with { DecidedAt = time };
                if (next is null) continue;
                changes ??= [.. turn.Changes];
                changes[changeIndex] = next;
            }
            if (changes is null) continue;
            turns ??= [.. thread.Turns];
            turns[turnIndex] = turn with { Changes = changes };
        }
        return turns is null ? thread : thread with { Turns = turns };
    }

    private static DateTimeOffset? Decided(DateTimeOffset? at, bool automatic) => automatic ? null : at ?? DateTimeOffset.UtcNow;

    /// <summary>
    /// Writes the thread back through <see cref="RetainCheckpoints"/>. A change the creator moves into Keep or Undo records
    /// <c>DecidedAt</c>; one that leaves them (redo, revise) drops it.
    /// </summary>
    private static Project Finish(Project project, AgentThread source, DateTimeOffset? decidedAt = null, IReadOnlySet<string>? pinned = null)
    {
        var result = ProjectSerialization.ForWriting(project with
        {
            AgentThread = RetainCheckpoints(StampDecisions(source, project.AgentThread, decidedAt), pinned),
        });
        _ = ProjectSerialization.Serialize(result);
        return result;
    }

    /// <summary>
    /// The one retention pass every save goes through. <paramref name="pinned"/> rows (those the live session is running or
    /// resuming) are exempt from every pass: count eviction, kept-checkpoint pruning and byte-limit step clearing. When the
    /// thread can't fit without touching one, the save is refused as a full thread.
    /// </summary>
    public static AgentThread RetainCheckpoints(AgentThread source, IReadOnlySet<string>? pinned = null)
    {
        bool Retained(AgentTurn turn) => turn.IsPending || turn.State is AgentTurnState.Running or AgentTurnState.Queued ||
            pinned?.Contains(turn.Id) == true;
        var turns = source.Turns.ToList();
        // Count eviction never takes a row that holds a purchase, so its receipt can't vanish (#112; the ledger is #132).
        while (turns.Count > AgentThreadWire.MaxTurns)
        {
            var index = turns.FindIndex(turn => !Retained(turn) && !turn.Events.Any(item => item.Kind == AgentEventKind.Bought));
            if (index < 0) throw new AgentTurnException(AgentTurnError.ThreadFull);
            turns.RemoveAt(index);
        }
        // Pinned kept rows still count toward the checkpoint limit; the oldest unpinned ones give way.
        var kept = turns.Index().Where(item => item.Item.State == AgentTurnState.Kept || item.Item.WasKept == true).ToArray();
        var prunable = kept.Where(item => pinned?.Contains(item.Item.Id) != true).ToArray();
        var keepCount = Math.Max(0, AgentThreadWire.MaxKeptCheckpoints - (kept.Length - prunable.Length));
        foreach (var (index, turn) in prunable.SkipLast(keepCount)) turns[index] = Prune(turn);
        var thread = source with { Turns = turns };
        for (var index = 0; index < turns.Count && AgentThreadWire.Size(thread) > AgentThreadWire.MaxBytes; index++)
        {
            if (pinned?.Contains(turns[index].Id) == true) continue;
            var turn = turns[index] with { Steps = [] };
            turns[index] = !Retained(turn) ? Prune(turn) : turn;
        }
        if (AgentThreadWire.Size(thread) > AgentThreadWire.MaxBytes) throw new AgentTurnException(AgentTurnError.ThreadFull);
        return thread with { Turns = turns.AsReadOnly() };
    }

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
                Scenes = roots.Contains("scenes") ? rebased.Scenes : snapshot.Scenes,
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

    private static bool IsChosenAlternateUnbound(AgentChange change, AgentTurn turn)
    {
        if (change.State != AgentChangeState.Applied || !change.HasAlternates) return false;
        var chosen = change.Alternates?.FirstOrDefault(item => item.Id == change.ChosenAlternate);
        if (chosen is null || chosen.Patch.Count == 0) return true;
        return chosen.OfferId is { } offerId && turn.Offers.FirstOrDefault(item => item.Id == offerId)?.State != AgentOfferState.Bought;
    }

    private static bool HasUnboundChosenAlternate(AgentTurn turn) =>
        turn.Changes.Any(change => IsChosenAlternateUnbound(change, turn));

    private static IReadOnlyList<AgentOffer> DeclineOffers(IReadOnlyList<AgentOffer> offers, HashSet<string> ids) =>
        offers.Select(offer => ids.Contains(offer.Id) && offer.State == AgentOfferState.Offered
            ? offer with { State = AgentOfferState.Declined } : offer).ToArray();

    private static (int TurnIndex, int ChangeIndex, int AlternateIndex) LocateAlternateByOffer(AgentThread thread, string offerId)
    {
        for (var t = 0; t < thread.Turns.Count; t++)
        {
            var changes = thread.Turns[t].Changes;
            for (var c = 0; c < changes.Count; c++)
            {
                var change = changes[c];
                if (change.State != AgentChangeState.Applied || change.Alternates is not { } alternates) continue;
                for (var a = 0; a < alternates.Count; a++)
                    if (alternates[a].OfferId == offerId) return (t, c, a);
            }
        }
        return (-1, -1, -1);
    }

    private static (AgentTurn Turn, AgentChange Change, AgentChangeAlternate Alternate, AgentOffer Offer) FindAlternateByOffer(
        Project project, string offerId, string? publishingTurnId)
    {
        if (project.AgentThread is not { } thread) throw new AgentTurnException(AgentTurnError.Unavailable, WithdrawnTake);
        var (turnIndex, changeIndex, alternateIndex) = LocateAlternateByOffer(thread, offerId);
        if (turnIndex < 0) throw new AgentTurnException(AgentTurnError.Unavailable, WithdrawnTake);
        var turn = thread.Turns[turnIndex];
        if (publishingTurnId is not null && publishingTurnId == turn.Id)
            throw new AgentTurnException(AgentTurnError.Unavailable, WaitForTurn);
        var offer = turn.Offers.FirstOrDefault(item => item.Id == offerId)
            ?? throw new AgentTurnException(AgentTurnError.Unavailable, WithdrawnTake);
        var change = turn.Changes[changeIndex];
        return (turn, change, change.Alternates![alternateIndex], offer);
    }

    private static void ValidateAlternateOfferPatch(IReadOnlyList<AgentPatch> patch, AgentOffer offer, Project basis, Project placed)
    {
        if (offer.Target is not { Length: > 0 } target)
            throw new AgentTurnException(AgentTurnError.InvalidPatch, patch[0].Path);

        if (offer.Kind == AgentOfferKind.GenerateMusic)
        {
            foreach (var item in patch)
            {
                if (AgentPatchPath.Tokens(item.Path) is not [{ Name: "music", Member: false }, var second, ..])
                    throw new AgentTurnException(AgentTurnError.InvalidPatch, item.Path);
                if (!second.Member)
                    throw new AgentTurnException(AgentTurnError.InvalidPatch, item.Path);
                var trackId = second.Name;
                var clipId = placed.Music.FirstOrDefault(m => m.Id == trackId)?.ClipId
                    ?? basis.Music.FirstOrDefault(m => m.Id == trackId)?.ClipId
                    ?? (item.After.ValueKind == JsonValueKind.Object && item.After.TryGetProperty("clipId", out var ac) && ac.ValueKind == JsonValueKind.String ? ac.GetString() : null)
                    ?? (item.Before.ValueKind == JsonValueKind.Object && item.Before.TryGetProperty("clipId", out var bc) && bc.ValueKind == JsonValueKind.String ? bc.GetString() : null);
                if (clipId != target) throw new AgentTurnException(AgentTurnError.InvalidPatch, item.Path);
            }
            return;
        }

        if (offer.Kind == AgentOfferKind.Revoice)
        {
            var clip = basis.Edits.Clips.FirstOrDefault(c => c.Id == target)
                ?? throw new AgentTurnException(AgentTurnError.InvalidPatch, patch[0].Path);
            var clock = ProjectClock.Build(basis);
            var words = clock.Words;
            var targetWordIds = new HashSet<string>(StringComparer.Ordinal);
            foreach (var (start, end) in clip.PlayPartIndices(words) ?? [])
                for (var i = start; i <= end && i < words.Count; i++) targetWordIds.Add(words[i].Id);
            var targetPauseIds = clock.Pauses(basis.Edits.PauseThresholdSeconds)
                .Where(p => p.AfterIndex >= 0 && p.AfterIndex + 1 < words.Count &&
                    (targetWordIds.Contains(words[p.AfterIndex].Id) || targetWordIds.Contains(words[p.AfterIndex + 1].Id)))
                .Select(p => p.Id).ToHashSet(StringComparer.Ordinal);

            foreach (var item in patch)
            {
                var tokens = AgentPatchPath.Tokens(item.Path);
                if (tokens is null || tokens.Length == 0) throw new AgentTurnException(AgentTurnError.InvalidPatch, item.Path);
                if (tokens[0] is { Name: "voiceLab", Member: false } && tokens.Length >= 2)
                {
                    if (tokens[1] is { Name: "segments", Member: false })
                    {
                        if (tokens.Length >= 3 && tokens[2].Member)
                        {
                            var segId = tokens[2].Name;
                            var seg = placed.VoiceLab.Segments.FirstOrDefault(s => s.Id == segId)
                                ?? basis.VoiceLab.Segments.FirstOrDefault(s => s.Id == segId);
                            if (seg is null || !targetWordIds.Contains(seg.Replace.FirstWordId) || !targetWordIds.Contains(seg.Replace.LastWordId))
                                throw new AgentTurnException(AgentTurnError.InvalidPatch, item.Path);
                        }
                        continue;
                    }
                    if (tokens.Length == 2 && tokens[1] is { Name: "cleanAudio", Member: false } &&
                        item.Before.ValueKind == JsonValueKind.Null &&
                        item.After.ValueKind == JsonValueKind.Object && item.After.TryGetProperty("mode", out var modeProp) &&
                        modeProp.ValueKind == JsonValueKind.String && modeProp.GetString() == "off")
                        continue;
                    throw new AgentTurnException(AgentTurnError.InvalidPatch, item.Path);
                }
                if (tokens[0] is { Name: "edits", Member: false })
                {
                    if (item.Path == "/edits/cutWordIds" && AgentPatchPath.CutDelta(item) is { } cutWords && cutWords.All(targetWordIds.Contains))
                        continue;
                    if (item.Path == "/edits/cutPauseIds" && AgentPatchPath.CutDelta(item) is { } cutPauses && cutPauses.All(targetPauseIds.Contains))
                        continue;
                    if (tokens.Length == 3 && !tokens[1].Member && tokens[1].Name is "cutEdges" or "corrections" &&
                        !tokens[2].Member && targetWordIds.Contains(tokens[2].Name))
                        continue;
                }
                throw new AgentTurnException(AgentTurnError.InvalidPatch, item.Path);
            }
            return;
        }

        throw new AgentTurnException(AgentTurnError.Unavailable, WithdrawnTake);
    }

    private static Project MergeVoiceLabPools(Project placed, Project live)
    {
        var liveVl = live.VoiceLab;
        var placedVl = placed.VoiceLab;

        IReadOnlyList<VoiceLabAsset>? assets = liveVl.Assets;
        if (placedVl.Assets is { Count: > 0 } incomingAssets)
        {
            var list = (assets ?? []).ToList();
            var byId = list.ToDictionary(item => item.Id, StringComparer.Ordinal);
            foreach (var asset in incomingAssets)
            {
                if (byId.TryGetValue(asset.Id, out var existing))
                {
                    if (existing != asset) throw new AgentTurnException(AgentTurnError.Conflict, $"/voiceLab/assets[id={asset.Id}]");
                }
                else
                {
                    list.Add(asset);
                    byId[asset.Id] = asset;
                }
            }
            assets = list;
        }

        IReadOnlyList<VoiceLabVoiceReference>? voices = liveVl.Voices;
        if (placedVl.Voices is { Count: > 0 } incomingVoices)
        {
            var list = (voices ?? []).ToList();
            var byId = list.ToDictionary(item => item.Id, StringComparer.Ordinal);
            foreach (var voice in incomingVoices)
            {
                if (byId.TryGetValue(voice.Id, out var existing))
                {
                    if (existing.Provider != voice.Provider || existing.VoiceId != voice.VoiceId ||
                        existing.ConsentRecordId != voice.ConsentRecordId || existing.DisplayName != voice.DisplayName)
                        throw new AgentTurnException(AgentTurnError.Conflict, $"/voiceLab/voices[id={voice.Id}]");
                }
                else
                {
                    list.Add(voice);
                    byId[voice.Id] = voice;
                }
            }
            voices = list;
        }

        IReadOnlyList<VoiceLabVideoAsset>? videoAssets = liveVl.VideoAssets;
        if (placedVl.VideoAssets is { Count: > 0 } incomingVideos)
        {
            var list = (videoAssets ?? []).ToList();
            var byId = list.ToDictionary(item => item.Id, StringComparer.Ordinal);
            foreach (var video in incomingVideos)
            {
                if (byId.TryGetValue(video.Id, out var existing))
                {
                    if (existing != video) throw new AgentTurnException(AgentTurnError.Conflict, $"/voiceLab/videoAssets[id={video.Id}]");
                }
                else
                {
                    list.Add(video);
                    byId[video.Id] = video;
                }
            }
            videoAssets = list;
        }

        IReadOnlyDictionary<string, IReadOnlyList<VoiceLabRateSample>>? rates = liveVl.SpeakingRateSamples;
        if (placedVl.SpeakingRateSamples is { Count: > 0 } incomingRates)
        {
            var merged = rates is null
                ? new Dictionary<string, IReadOnlyList<VoiceLabRateSample>>(StringComparer.Ordinal)
                : new Dictionary<string, IReadOnlyList<VoiceLabRateSample>>(rates, StringComparer.Ordinal);
            foreach (var (key, samples) in incomingRates)
            {
                var list = merged.TryGetValue(key, out var existingList) ? existingList.ToList() : new List<VoiceLabRateSample>();
                var byId = list.ToDictionary(item => item.Id, StringComparer.Ordinal);
                foreach (var sample in samples)
                {
                    if (byId.TryGetValue(sample.Id, out var existing))
                    {
                        if (existing != sample) throw new AgentTurnException(AgentTurnError.Conflict, $"/voiceLab/speakingRateSamples/{key}");
                    }
                    else
                    {
                        list.Add(sample);
                        byId[sample.Id] = sample;
                    }
                }
                if (list.Count > 10) list = list.Skip(list.Count - 10).ToList();
                merged[key] = list;
            }
            rates = merged;
        }

        return live with
        {
            VoiceLab = liveVl with
            {
                Assets = assets,
                Voices = voices,
                VideoAssets = videoAssets,
                SpeakingRateSamples = rates,
            }
        };
    }
}
