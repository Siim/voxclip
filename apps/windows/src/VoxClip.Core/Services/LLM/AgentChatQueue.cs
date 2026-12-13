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
            foreach (var patch in change.Patch)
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

    public sealed record Entry(string Id, AgentChatScope Scope, bool IsResume = false);
    public sealed record QueuedItem(Entry Entry, QueuePlacement Placement);

    private readonly int maxConcurrent = Math.Max(1, maxConcurrent);
    private readonly List<Entry> running = [];
    private readonly List<Entry> paused = [];
    private readonly List<Entry> queued = [];
    // The order each entry was first queued in, so a check sent back to the queue returns to its own place.
    private readonly Dictionary<string, int> arrival = new(StringComparer.Ordinal);
    private int nextArrival;

    /// While set, nothing is promoted: the session can't launch an entry yet (spending approval pending, or a queue
    /// waiting for explicit Resume).
    public bool HoldsPromotion { get; set; }

    public IReadOnlyList<Entry> Running => running;
    public IReadOnlyList<Entry> Paused => paused;
    public IReadOnlyList<Entry> Queued => queued;

    public IReadOnlyList<string> ActiveClips(string excludingId)
    {
        var result = new List<string>();
        foreach (var entry in running.Concat(paused))
            if (entry.Id != excludingId && entry.Scope is AgentChatScope.Clip clip && !result.Contains(clip.ClipId, StringComparer.Ordinal))
                result.Add(clip.ClipId);
        return result;
    }

    public bool HasOtherActive(string excludingId) => running.Concat(paused).Any(entry => entry.Id != excludingId);

    public Entry? ActiveOwner(string clipId, string excludingId) =>
        running.Concat(paused).FirstOrDefault(entry => entry.Id != excludingId && entry.Scope is AgentChatScope.Clip clip && clip.ClipId == clipId);

    public IReadOnlyList<Entry> Enqueue(Entry entry)
    {
        EnqueueWithoutScheduling(entry);
        return Schedule();
    }

    public void EnqueueWithoutScheduling(Entry entry)
    {
        arrival.TryAdd(entry.Id, nextArrival++);
        queued.Add(entry);
    }

    public IReadOnlyList<Entry> EnqueueFront(Entry entry)
    {
        queued.Insert(0, entry);
        return Schedule();
    }

    public void EnqueueFrontWithoutScheduling(Entry entry) => queued.Insert(0, entry);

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
            return;
        }
        var pausedIndex = paused.FindIndex(entry => entry.Id == id);
        if (pausedIndex >= 0)
        {
            var entry = paused[pausedIndex];
            paused.RemoveAt(pausedIndex);
            queued.Insert(RequeuePlace(id), entry);
        }
    }

    private int RequeuePlace(string id)
    {
        if (!arrival.TryGetValue(id, out var mine)) return 0;
        var place = queued.FindIndex(entry => arrival.TryGetValue(entry.Id, out var other) && other > mine);
        return place < 0 ? queued.Count : place;
    }

    public IReadOnlyList<Entry> ClearQueued()
    {
        var removed = queued.ToArray();
        foreach (var entry in removed) arrival.Remove(entry.Id);
        queued.Clear();
        return removed;
    }

    public (bool Removed, IReadOnlyList<Entry> Started) RemoveQueued(string id)
    {
        var index = queued.FindIndex(entry => entry.Id == id && !entry.IsResume);
        if (index < 0) return (false, []);
        arrival.Remove(queued[index].Id);
        queued.RemoveAt(index);
        return (true, Schedule());
    }

    /// <summary>Removes a queued resume (a held Continue), which <see cref="RemoveQueued"/> never touches.</summary>
    public bool RemoveQueuedResume(string id)
    {
        var index = queued.FindIndex(entry => entry.Id == id && entry.IsResume);
        if (index < 0) return false;
        arrival.Remove(queued[index].Id);
        queued.RemoveAt(index);
        return true;
    }

    public bool RemoveQueuedWithoutScheduling(string id)
    {
        var index = queued.FindIndex(entry => entry.Id == id && !entry.IsResume);
        if (index < 0) return false;
        arrival.Remove(queued[index].Id);
        queued.RemoveAt(index);
        return true;
    }

    public void UpdateQueuedEntry(string id, AgentChatScope scope)
    {
        var index = queued.FindIndex(entry => entry.Id == id);
        if (index < 0) return;
        queued[index] = queued[index] with { Scope = scope };
    }

    /// Pauses a running entry on a question. It keeps its slot until it is answered or stopped.
    public void Pause(string id)
    {
        var index = running.FindIndex(entry => entry.Id == id);
        if (index < 0) return;
        var entry = running[index];
        running.RemoveAt(index);
        paused.Add(entry);
    }

    /// Resumes a paused entry at once in the slot it kept; an answer never queues.
    public Entry? Resume(string id)
    {
        var index = paused.FindIndex(entry => entry.Id == id);
        if (index < 0) return null;
        var entry = paused[index] with { IsResume = true };
        paused.RemoveAt(index);
        running.Add(entry);
        return entry;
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
        paused.Clear();
        queued.Clear();
        arrival.Clear();
    }

    public IReadOnlyList<Entry> Schedule()
    {
        if (HoldsPromotion) return [];
        var started = new List<Entry>();
        var progressed = true;
        while (progressed)
        {
            progressed = false;
            // A turn paused on a question keeps its slot.
            if (running.Count + paused.Count >= maxConcurrent) break;
            if (running.Any(entry => entry.Scope is AgentChatScope.WholeProject) || paused.Any(entry => entry.Scope is AgentChatScope.WholeProject))
                break;
            var seenClips = new HashSet<string>(StringComparer.Ordinal);
            var candidateIndex = -1;
            for (var index = 0; index < queued.Count; index++)
            {
                var entry = queued[index];
                if (entry.Scope is AgentChatScope.WholeProject)
                {
                    if (running.Count == 0 && paused.Count == 0 && index == 0)
                        candidateIndex = index;
                    break;
                }
                if (entry.Scope is AgentChatScope.Clip clip)
                {
                    var blocked = running.Any(item => item.Scope is AgentChatScope.Clip c && c.ClipId == clip.ClipId)
                        || paused.Any(item => item.Scope is AgentChatScope.Clip c && c.ClipId == clip.ClipId)
                        || seenClips.Contains(clip.ClipId);
                    seenClips.Add(clip.ClipId);
                    if (!blocked)
                    {
                        candidateIndex = index;
                        break;
                    }
                }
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
        arrival.Remove(id);
        var index = running.FindIndex(entry => entry.Id == id);
        if (index >= 0) { running.RemoveAt(index); return; }
        index = paused.FindIndex(entry => entry.Id == id);
        if (index >= 0) paused.RemoveAt(index);
    }
}
