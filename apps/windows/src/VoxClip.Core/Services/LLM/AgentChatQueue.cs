#pragma warning disable CS1591
using System.Text.Json;
using VoxClip.Core.Domain.Editing;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Services.LLM;

public abstract record AgentChatScope
{
    public sealed record Clip(string ClipId) : AgentChatScope;
    public sealed record WholeProject : AgentChatScope;

    /// <summary>Whether work in the two scopes could touch the same clip: the whole project overlaps everything.</summary>
    public bool Overlaps(AgentChatScope other) => this is not Clip mine || other is not Clip theirs || mine.ClipId == theirs.ClipId;

    public string? TargetClipId => this is Clip clip ? clip.ClipId : null;

    public static AgentChatScope Resolve(AgentRequest request, ClipProject project, string? defaultClipId = null)
    {
        if (request.StyleKit is not null) return new WholeProject();
        var aim = request.Aim ?? AgentAim.Clip(defaultClipId);
        return aim.Kind switch
        {
            AgentAimKind.Clip or AgentAimKind.Moment or AgentAimKind.Range or AgentAimKind.Mark =>
                !string.IsNullOrEmpty(aim.ClipId) ? new Clip(aim.ClipId) : new WholeProject(),
            AgentAimKind.Words => new WholeProject(),
            AgentAimKind.Change => ResolveChangeScope(aim.TurnId, aim.ChangeId, project),
            _ => new WholeProject(),
        };
    }

    private static AgentChatScope ResolveChangeScope(string? turnId, string? changeId, ClipProject project)
    {
        if (turnId is null || project.AgentThread?.Turns.FirstOrDefault(turn => turn.Id == turnId) is not { } turn)
            return new WholeProject();
        var change = changeId is null ? null : turn.Changes.FirstOrDefault(item => item.Id == changeId);
        var clipIds = new HashSet<string>(StringComparer.Ordinal);
        if (change is not null)
        {
            // A change's scope covers every version of it (#114): choosing another version edits those paths too.
            foreach (var patch in change.Patch.Concat(change.Alternates?.SelectMany(alternate => alternate.Patch) ?? []))
            {
                var tokens = AgentPatchPath.Tokens(patch.Path);
                if (tokens is null || tokens.Length == 0 || tokens[0].Member) return new WholeProject();
                switch (tokens[0].Name)
                {
                    case "clipStyle":
                        if (tokens.Length >= 3 && !tokens[1].Member && tokens[1].Name == "captionPicks" && !tokens[2].Member && tokens[2].Name.Length > 0)
                            clipIds.Add(tokens[2].Name);
                        else return new WholeProject();
                        break;
                    case "edits":
                        if (tokens.Length >= 3 && !tokens[1].Member && tokens[1].Name == "clips" && tokens[2].Member && tokens[2].Name.Length > 0)
                            clipIds.Add(tokens[2].Name);
                        break;
                    case "clipControls":
                        if (tokens.Length >= 2 && tokens[1].Member && tokens[1].Name.Length > 0)
                            clipIds.Add(tokens[1].Name);
                        break;
                    case "clipEffects":
                        if (tokens.Length >= 2 && tokens[1].Member)
                        {
                            var id = tokens[1].Name;
                            string? clip = null;
                            foreach (var item in project.ClipEffects)
                            {
                                if (PatchString(item, "id") == id) { clip = PatchString(item, "clipId"); break; }
                            }
                            clip ??= PatchString(patch.After, "clipId") ?? PatchString(patch.Before, "clipId");
                            if (!string.IsNullOrEmpty(clip)) clipIds.Add(clip);
                        }
                        break;
                    case "motionCues":
                        if (tokens.Length >= 2 && tokens[1].Member)
                        {
                            var id = tokens[1].Name;
                            var clip = project.MotionCues.FirstOrDefault(item => item.Id == id)?.ClipID
                                ?? PatchString(patch.After, "clipID") ?? PatchString(patch.Before, "clipID");
                            if (!string.IsNullOrEmpty(clip)) clipIds.Add(clip);
                        }
                        break;
                    case "music":
                        if (tokens.Length >= 2 && tokens[1].Member)
                        {
                            var id = tokens[1].Name;
                            var clip = project.Music.FirstOrDefault(item => item.Id == id)?.ClipId
                                ?? PatchString(patch.After, "clipId") ?? PatchString(patch.Before, "clipId");
                            if (!string.IsNullOrEmpty(clip)) clipIds.Add(clip);
                        }
                        break;
                    default:
                        return new WholeProject();
                }
            }
        }
        if (clipIds.Count == 1) return new Clip(clipIds.First());
        if (clipIds.Count == 0 && !string.IsNullOrEmpty(turn.Request.Aim?.ClipId)) return new Clip(turn.Request.Aim.ClipId);
        return new WholeProject();
    }

    private static string? PatchString(JsonElement element, string name) =>
        element.ValueKind == JsonValueKind.Object && element.TryGetProperty(name, out var property) && property.ValueKind == JsonValueKind.String
            ? property.GetString() : null;
}

public sealed class AgentChatScheduler(int maxConcurrent = AgentChatScheduler.DefaultMaxConcurrent)
{
    public const int DefaultMaxConcurrent = 3;

    public abstract record QueuePlacement
    {
        public sealed record UpNext : QueuePlacement;
        public sealed record Queued : QueuePlacement;
    }

    /// <summary>One request's place. <paramref name="TurnId"/> is its turn's row once the request runs or resumes;
    /// <paramref name="SourceTurnId"/> is the turn whose change it is aimed at.</summary>
    public sealed record Entry(string Id, AgentChatScope Scope, bool IsResume = false, string? TurnId = null, string? SourceTurnId = null)
    {
        internal static Entry For(string id, AgentRequest request, AgentChatScope scope, bool isResume = false, string? turnId = null) =>
            new(id, scope, isResume, turnId, SourceOf(request));

        internal static string? SourceOf(AgentRequest request) => request.Aim is { Kind: AgentAimKind.Change } aim ? aim.TurnId : null;

        /// <summary>Whether the two can't run side by side: their scopes overlap, or one is aimed at a change the other's turn
        /// made, whatever clip that turn works on now. Deciding on a running turn's change would end its row under it.</summary>
        public bool Overlaps(Entry other) => Scope.Overlaps(other.Scope) || AimsAt(other) || other.AimsAt(this);
        private bool AimsAt(Entry other) => SourceTurnId is not null && SourceTurnId == other.TurnId;
    }
    public sealed record QueuedItem(Entry Entry, QueuePlacement Placement);

    private readonly int maxConcurrent = Math.Max(1, maxConcurrent);
    private readonly List<Entry> running = [];
    private readonly List<Entry> queued = [];
    // Each waiting entry's place in the one order every waiting row runs, saves and reopens in (r20 Z3): the session's
    // acceptance number, which a converted steer keeps from its steer. A check sent back to the queue returns to its own
    // place. An entry queued without a number takes the next one after every number seen.
    private readonly Dictionary<string, long> order = new(StringComparer.Ordinal);
    private long lastOrder;

    /// While set, nothing is promoted: the session can't launch an entry yet (spending approval pending, or a queue
    /// waiting for explicit Resume).
    public bool HoldsPromotion { get; set; }

    public IReadOnlyList<Entry> Running => running;
    public IReadOnlyList<Entry> Queued => queued;

    public IReadOnlyList<string> ActiveClips(string excludingId)
    {
        var result = new List<string>();
        foreach (var entry in running)
            if (entry.Id != excludingId && entry.Scope is AgentChatScope.Clip clip && !result.Contains(clip.ClipId, StringComparer.Ordinal))
                result.Add(clip.ClipId);
        return result;
    }

    public bool HasOtherActive(string excludingId) => running.Any(entry => entry.Id != excludingId);

    public Entry? ActiveOwner(string clipId, string excludingId) =>
        running.FirstOrDefault(entry => entry.Id != excludingId && entry.Scope is AgentChatScope.Clip clip && clip.ClipId == clipId);

    public IReadOnlyList<Entry> Enqueue(Entry entry, long? number = null)
    {
        EnqueueWithoutScheduling(entry, number);
        return Schedule();
    }

    /// <summary>Whether an entry with <paramref name="id"/> is queued or running. An ID names one request (r25 E7): a second
    /// entry under it is never created.</summary>
    public bool Holds(string id) => queued.Any(entry => entry.Id == id) || running.Any(entry => entry.Id == id);

    /// <summary>Whether <paramref name="entry"/> would be a second entry for its request. A resume continues the request
    /// whose run is still finishing, so only a queued entry under its ID makes it one.</summary>
    private bool IsSecond(Entry entry) => entry.IsResume ? queued.Any(other => other.Id == entry.Id) : Holds(entry.Id);

    /// <summary>Queues <paramref name="entry"/> at its place in acceptance order: ahead of the first waiting entry accepted
    /// after it, behind the held Continues at the front. An ID already queued or running is refused (r25 E7).</summary>
    public void EnqueueWithoutScheduling(Entry entry, long? number = null)
    {
        if (IsSecond(entry)) return;
        var mine = number ?? lastOrder + 1;
        lastOrder = Math.Max(lastOrder, mine);
        order[entry.Id] = mine;
        queued.Insert(PlaceOf(mine), entry);
    }

    private int PlaceOf(long number)
    {
        var place = queued.FindIndex(entry => order.TryGetValue(entry.Id, out var other) && other > number);
        return place < 0 ? queued.Count : place;
    }

    public IReadOnlyList<Entry> EnqueueFront(Entry entry)
    {
        if (IsSecond(entry)) return [];
        queued.Insert(0, entry);
        return Schedule();
    }

    public void EnqueueFrontWithoutScheduling(Entry entry)
    {
        if (!IsSecond(entry)) queued.Insert(0, entry);
    }

    /// <summary>
    /// Sends an active entry back to the queue ahead of everything queued after it, so checks held together keep the
    /// order they were sent in whichever returns first.
    /// </summary>
    public void RequeueFront(string id)
    {
        var index = running.FindIndex(entry => entry.Id == id);
        if (index >= 0)
        {
            var entry = running[index];
            running.RemoveAt(index);
            queued.Insert(RequeuePlace(id), entry);
        }
    }

    /// <summary><paramref name="entries"/> with those that have a place in acceptance order sorted by it, each in one of their
    /// own slots; the rest stay where they are (r18 S8). A check promoted past a blocked entry keeps its place in the saved
    /// order, and a converted steer takes its steer's place among every other waiting request (r20 Z3).</summary>
    public IReadOnlyList<Entry> InAcceptanceOrder(IReadOnlyList<Entry> entries)
    {
        var slots = Enumerable.Range(0, entries.Count).Where(index => order.ContainsKey(entries[index].Id)).ToArray();
        var arrived = slots.Select(index => entries[index]).OrderBy(entry => order[entry.Id]).ToArray();
        var ordered = entries.ToArray();
        for (var index = 0; index < slots.Length; index++) ordered[slots[index]] = arrived[index];
        return ordered;
    }

    private int RequeuePlace(string id) => order.TryGetValue(id, out var mine) ? PlaceOf(mine) : 0;

    public IReadOnlyList<Entry> ClearQueued()
    {
        var removed = queued.ToArray();
        foreach (var entry in removed) order.Remove(entry.Id);
        queued.Clear();
        return removed;
    }

    public (bool Removed, IReadOnlyList<Entry> Started) RemoveQueued(string id)
    {
        var index = queued.FindIndex(entry => entry.Id == id && !entry.IsResume);
        if (index < 0) return (false, []);
        order.Remove(queued[index].Id);
        queued.RemoveAt(index);
        return (true, Schedule());
    }

    /// <summary>Removes a queued resume (a held Continue), which <see cref="RemoveQueued"/> never touches.</summary>
    public bool RemoveQueuedResume(string id)
    {
        var index = queued.FindIndex(entry => entry.Id == id && entry.IsResume);
        if (index < 0) return false;
        order.Remove(queued[index].Id);
        queued.RemoveAt(index);
        return true;
    }

    public bool RemoveQueuedWithoutScheduling(string id)
    {
        var index = queued.FindIndex(entry => entry.Id == id && !entry.IsResume);
        if (index < 0) return false;
        order.Remove(queued[index].Id);
        queued.RemoveAt(index);
        return true;
    }

    public void UpdateQueuedEntry(string id, AgentChatScope scope)
    {
        var index = queued.FindIndex(entry => entry.Id == id);
        if (index < 0) return;
        queued[index] = queued[index] with { Scope = scope };
    }

    /// <summary>Names the turn a running entry's request became.</summary>
    internal void SetTurn(string id, string turnId)
    {
        var index = running.FindIndex(entry => entry.Id == id);
        if (index >= 0) running[index] = running[index] with { TurnId = turnId };
    }

    /// <summary>Moves a running entry to <paramref name="target"/>, its new scope and source, without promoting the queue. False
    /// when that overlaps another running entry.</summary>
    internal bool MoveRunning(Entry target)
    {
        var index = running.FindIndex(entry => entry.Id == target.Id);
        if (index < 0 || running.Any(entry => entry.Id != target.Id && entry.Overlaps(target))) return false;
        running[index] = target;
        return true;
    }

    /// <summary>Moves a running entry onto <paramref name="scope"/>, aimed at a change of <paramref name="sourceTurnId"/> when it is
    /// set, and promotes whatever that frees.</summary>
    public (bool Moved, IReadOnlyList<Entry> Started) RetargetRunning(string id, AgentChatScope scope, string? sourceTurnId = null)
    {
        if (running.FirstOrDefault(entry => entry.Id == id) is not { } current ||
            !MoveRunning(current with { Scope = scope, SourceTurnId = sourceTurnId })) return (false, []);
        return (true, Schedule());
    }

    public IReadOnlyList<Entry> Finish(string id)
    {
        RemoveActive(id);
        return Schedule();
    }

    public IReadOnlyList<Entry> Stop(string id)
    {
        RemoveActive(id);
        return Schedule();
    }

    public void StopWithoutScheduling(string id) => RemoveActive(id);

    public void Close()
    {
        running.Clear();
        queued.Clear();
        order.Clear();
    }

    public IReadOnlyList<Entry> Schedule()
    {
        if (HoldsPromotion) return [];
        var started = new List<Entry>();
        var progressed = true;
        while (progressed)
        {
            progressed = false;
            // A question ends its turn, so it holds no slot (#114).
            if (running.Count >= maxConcurrent) break;
            if (running.Any(entry => entry.Scope is AgentChatScope.WholeProject)) break;
            // Each request waits for whatever overlaps it: the running ones, and those waiting ahead of it.
            var ahead = new List<Entry>();
            var candidateIndex = -1;
            for (var index = 0; index < queued.Count; index++)
            {
                var entry = queued[index];
                if (entry.Scope is AgentChatScope.WholeProject)
                {
                    if (running.Count == 0 && index == 0)
                        candidateIndex = index;
                    break;
                }
                if (!running.Any(entry.Overlaps) && !ahead.Any(entry.Overlaps))
                {
                    candidateIndex = index;
                    break;
                }
                ahead.Add(entry);
            }
            if (candidateIndex >= 0)
            {
                var entry = queued[candidateIndex];
                queued.RemoveAt(candidateIndex);
                running.Add(entry);
                started.Add(entry);
                progressed = true;
            }
        }
        return started;
    }

    public IReadOnlyList<QueuedItem> QueuedItems() =>
        queued.Select((entry, index) => new QueuedItem(entry, index == 0 ? new QueuePlacement.UpNext() : new QueuePlacement.Queued())).ToArray();

    private void RemoveActive(string id)
    {
        // A request held again behind Run on keeps its place (r25 E1).
        if (!queued.Any(entry => entry.Id == id)) order.Remove(id);
        var index = running.FindIndex(entry => entry.Id == id);
        if (index >= 0) running.RemoveAt(index);
    }
}
