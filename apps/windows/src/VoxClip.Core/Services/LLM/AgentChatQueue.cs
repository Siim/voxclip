#pragma warning disable CS1591
using System.Text.Json;
using VoxClip.Core.Domain.Editing;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Services.LLM;

public abstract record AgentChatScope
{
    public sealed record Clip(string ClipId) : AgentChatScope;
    public sealed record WholeProject : AgentChatScope;

    public string? TargetClipId => this is Clip clip ? clip.ClipId : null;

    public static AgentChatScope Resolve(AgentRequest request, ClipProject project, string? defaultClipId = null)
    {
        if (request.StyleKit is not null) return new WholeProject();
        var aim = request.Aim ?? AgentAim.Clip(defaultClipId);
        return aim.Kind switch
        {
            AgentAimKind.Clip or AgentAimKind.Moment or AgentAimKind.Range =>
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

public interface IAgentSpendHold
{
    decimal Held { get; }
    void Capture(decimal actual);
    void Release();
}

public interface IAgentSpendBudget
{
    decimal Cap { get; }
    decimal Remaining { get; }
    IAgentSpendHold? Reserve(decimal amount);
}

public sealed class AgentSpendPool : IAgentSpendBudget
{
    private readonly object gate = new();
    private decimal cap;
    private decimal addedApproval;
    private decimal spent;
    private decimal reserved;

    public AgentSpendPool(decimal cap)
    {
        this.cap = Math.Max(0m, cap);
    }

    public decimal Cap { get { lock (gate) return cap; } }
    public decimal Spent { get { lock (gate) return spent; } }
    public decimal Reserved { get { lock (gate) return reserved; } }
    public decimal Remaining { get { lock (gate) return Math.Max(0m, cap + addedApproval - spent - reserved); } }

    public void SetCap(decimal value) { lock (gate) cap = Math.Max(0m, value); }
    public void AddApproval(decimal amount) { if (amount > 0m) lock (gate) addedApproval += amount; }

    public IAgentSpendHold? Reserve(decimal amount)
    {
        if (amount < 0m) return null;
        if (amount == 0m) return new Hold(this, 0m);
        lock (gate)
        {
            if (amount > Math.Max(0m, cap + addedApproval - spent - reserved)) return null;
            reserved += amount;
            return new Hold(this, amount);
        }
    }

    private void Settle(decimal released, decimal charged)
    {
        lock (gate)
        {
            reserved = Math.Max(0m, reserved - released);
            spent += charged;
        }
    }

    private void ReleaseReserved(decimal amount)
    {
        lock (gate) reserved = Math.Max(0m, reserved - amount);
    }

    private sealed class Hold(AgentSpendPool pool, decimal initial) : IAgentSpendHold
    {
        private readonly object holdGate = new();
        private decimal held = initial;

        public decimal Held { get { lock (holdGate) return held; } }

        public void Capture(decimal actual)
        {
            var safeActual = Math.Max(0m, actual);
            decimal taken;
            lock (holdGate)
            {
                taken = Math.Min(held, safeActual);
                held -= taken;
            }
            pool.Settle(taken, safeActual);
        }

        public void Release()
        {
            decimal remaining;
            lock (holdGate)
            {
                remaining = held;
                held = 0m;
            }
            if (remaining > 0m) pool.ReleaseReserved(remaining);
        }
    }
}

public sealed class AgentChatScheduler(int maxConcurrent = AgentChatScheduler.DefaultMaxConcurrent, IAgentSpendBudget? spendBudget = null)
{
    public const int DefaultMaxConcurrent = 3;

    public abstract record QueuePlacement
    {
        public sealed record UpNext : QueuePlacement;
        public sealed record Queued : QueuePlacement;
        public sealed record WaitingForCap(decimal ShortfallUsd, decimal RemainingUsd, decimal CapUsd) : QueuePlacement;
    }

    public sealed record Entry(string Id, AgentChatScope Scope, decimal HoldUsd = 0m, bool IsResume = false);
    public sealed record QueuedItem(Entry Entry, QueuePlacement Placement);

    private readonly int maxConcurrent = Math.Max(1, maxConcurrent);
    private readonly List<Entry> running = [];
    private readonly List<Entry> paused = [];
    private readonly List<Entry> queued = [];
    private readonly Dictionary<string, IAgentSpendHold> holds = new(StringComparer.Ordinal);

    /// While set, nothing is promoted, so no hold is taken for an entry the session cannot launch yet
    /// (spending approval pending, or a queue waiting for explicit Resume).
    public bool HoldsPromotion { get; set; }

    /// Extra reply quotes held for running entries, as when the creator steers a paid turn.
    private readonly Dictionary<string, List<IAgentSpendHold>> stepHolds = new(StringComparer.Ordinal);

    /// Holds one more reply's quote for a running entry, as when the creator steers a paid turn. False
    /// when the cap can't cover it; nothing is held then.
    public bool AddStepHold(string id, decimal usd)
    {
        if (usd <= 0m || spendBudget is null) return true;
        if (!running.Any(entry => entry.Id == id) || spendBudget.Reserve(usd) is not { } hold) return false;
        if (!stepHolds.TryGetValue(id, out var list)) stepHolds[id] = list = [];
        list.Add(hold);
        return true;
    }

    /// The video cap and what is left of it, when a spend budget applies.
    public (decimal CapUsd, decimal RemainingUsd)? SpendState => spendBudget is null ? null : (spendBudget.Cap, spendBudget.Remaining);

    private void ReleaseHolds(string id)
    {
        if (holds.Remove(id, out var hold)) hold.Release();
        if (stepHolds.Remove(id, out var extra)) foreach (var item in extra) item.Release();
    }
    private bool inMutation;

    public IReadOnlyList<Entry> Running => running;
    public IReadOnlyList<Entry> Paused => paused;
    public IReadOnlyList<Entry> Queued => queued;

    public decimal HeldUsd(string id) => holds.TryGetValue(id, out var hold) ? hold.Held : 0m;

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
        queued.Add(entry with { HoldUsd = Math.Max(0m, entry.HoldUsd) });
        return Schedule();
    }

    public void EnqueueWithoutScheduling(Entry entry) =>
        queued.Add(entry with { HoldUsd = Math.Max(0m, entry.HoldUsd) });

    public IReadOnlyList<Entry> EnqueueFront(Entry entry)
    {
        queued.Insert(0, entry with { HoldUsd = Math.Max(0m, entry.HoldUsd) });
        return Schedule();
    }

    public void EnqueueFrontWithoutScheduling(Entry entry) =>
        queued.Insert(0, entry with { HoldUsd = Math.Max(0m, entry.HoldUsd) });

    /// Raises a running entry's hold when its billing turns out to be metered at launch. False when the
    /// cap can't cover the new amount: the entry goes back to the front of the queue holding nothing and
    /// waits for the cap like any other request.
    public bool RaiseHold(string id, decimal amount)
    {
        var index = running.FindIndex(entry => entry.Id == id);
        if (index < 0) return false;
        var existing = running[index];
        if (amount <= existing.HoldUsd) return true;
        var previous = inMutation;
        inMutation = true;
        try
        {
            var raised = existing with { HoldUsd = amount };
            running[index] = raised;
            if (holds.Remove(id, out var hold)) hold.Release();
            if (TryAcquireHold(raised)) return true;
            RequeueFront(id);
            return false;
        }
        finally { inMutation = previous; }
    }

    public void RequeueFront(string id)
    {
        var previous = inMutation;
        inMutation = true;
        try
        {
            var index = running.FindIndex(entry => entry.Id == id);
            if (index >= 0)
            {
                var entry = running[index];
                running.RemoveAt(index);
                ReleaseHolds(id);
                queued.Insert(0, entry);
                return;
            }
            var pausedIndex = paused.FindIndex(entry => entry.Id == id);
            if (pausedIndex >= 0)
            {
                var entry = paused[pausedIndex];
                paused.RemoveAt(pausedIndex);
                ReleaseHolds(id);
                queued.Insert(0, entry);
            }
        }
        finally { inMutation = previous; }
    }

    public IReadOnlyList<Entry> ClearQueued()
    {
        var removed = queued.ToArray();
        queued.Clear();
        return removed;
    }

    public (bool Removed, IReadOnlyList<Entry> Started) RemoveQueued(string id)
    {
        var index = queued.FindIndex(entry => entry.Id == id && !entry.IsResume);
        if (index < 0) return (false, []);
        queued.RemoveAt(index);
        return (true, Schedule());
    }

    public bool RemoveQueuedWithoutScheduling(string id)
    {
        var index = queued.FindIndex(entry => entry.Id == id && !entry.IsResume);
        if (index < 0) return false;
        queued.RemoveAt(index);
        return true;
    }

    public void UpdateQueuedEntry(string id, AgentChatScope scope, decimal holdUsd)
    {
        var index = queued.FindIndex(entry => entry.Id == id);
        if (index < 0) return;
        queued[index] = queued[index] with { Scope = scope, HoldUsd = Math.Max(0m, holdUsd) };
    }

    /// Pauses a running entry on a question. Its first hold and its steer holds pay for what it spent as one pool and
    /// the rest of each is released, so a paused turn never counts the same money as both charged and reserved.
    public IReadOnlyList<Entry> Pause(string id, decimal chargedUsd = 0m)
    {
        var previous = inMutation;
        inMutation = true;
        try
        {
            Settle(id, chargedUsd);
            var index = running.FindIndex(entry => entry.Id == id);
            if (index < 0) return [];
            var entry = running[index];
            running.RemoveAt(index);
            paused.Add(entry);
        }
        finally { inMutation = previous; }
        return Schedule();
    }

    /// Queues a paused entry first in line to resume. It held nothing while paused, so it takes a fresh hold of
    /// `holdUsd` (the answer's reply quote; by default its original quote) when it starts.
    public IReadOnlyList<Entry> Resume(string id, decimal? holdUsd = null)
    {
        var index = paused.FindIndex(entry => entry.Id == id);
        if (index < 0) return [];
        var entry = paused[index] with { IsResume = true, HoldUsd = Math.Max(0m, holdUsd ?? paused[index].HoldUsd) };
        paused.RemoveAt(index);
        queued.Insert(0, entry);
        return Schedule();
    }

    public IReadOnlyList<Entry> Finish(string id, decimal chargedUsd = 0m)
    {
        var previous = inMutation;
        inMutation = true;
        try
        {
            RemoveActive(id);
            Settle(id, chargedUsd);
        }
        finally { inMutation = previous; }
        return Schedule();
    }

    /// Charges what the entry spent and releases only the unused rest of its hold.
    private void Settle(string id, decimal chargedUsd)
    {
        var taken = new List<IAgentSpendHold>();
        if (holds.Remove(id, out var hold)) taken.Add(hold);
        if (stepHolds.Remove(id, out var extra)) taken.AddRange(extra);
        if (taken.Count > 0)
        {
            // Capture charges the whole amount once; the other holds just free what they reserved.
            if (chargedUsd > 0m) taken[0].Capture(chargedUsd);
            foreach (var item in taken) item.Release();
        }
        else if (chargedUsd > 0m && spendBudget?.Reserve(0m) is { } charge)
        {
            charge.Capture(chargedUsd);
            charge.Release();
        }
    }

    public IReadOnlyList<Entry> Stop(string id)
    {
        var previous = inMutation;
        inMutation = true;
        try
        {
            RemoveActive(id);
            ReleaseHolds(id);
        }
        finally { inMutation = previous; }
        return Schedule();
    }

    public void StopWithoutScheduling(string id)
    {
        var previous = inMutation;
        inMutation = true;
        try
        {
            RemoveActive(id);
            ReleaseHolds(id);
        }
        finally { inMutation = previous; }
    }

    public void Close()
    {
        var previous = inMutation;
        inMutation = true;
        try
        {
            running.Clear();
            paused.Clear();
            queued.Clear();
            var activeHolds = holds.Values.Concat(stepHolds.Values.SelectMany(list => list)).ToArray();
            holds.Clear();
            stepHolds.Clear();
            foreach (var hold in activeHolds) hold.Release();
        }
        finally { inMutation = previous; }
    }

    public IReadOnlyList<Entry> Schedule()
    {
        if (inMutation || HoldsPromotion) return [];
        inMutation = true;
        try
        {
            var started = new List<Entry>();
            var progressed = true;
            while (progressed)
            {
                progressed = false;
                if (running.Count >= maxConcurrent) break;
                if (running.Any(entry => entry.Scope is AgentChatScope.WholeProject) || paused.Any(entry => entry.Scope is AgentChatScope.WholeProject))
                    break;
                var seenClips = new HashSet<string>(StringComparer.Ordinal);
                var candidateIndex = -1;
                for (var index = 0; index < queued.Count; index++)
                {
                    var entry = queued[index];
                    if (entry.Scope is AgentChatScope.WholeProject)
                    {
                        if (running.Count == 0 && paused.Count == 0 && index == 0 && TryAcquireHold(entry))
                            candidateIndex = index;
                        break;
                    }
                    if (entry.Scope is AgentChatScope.Clip clip)
                    {
                        var blocked = running.Any(item => item.Scope is AgentChatScope.Clip c && c.ClipId == clip.ClipId)
                            || paused.Any(item => item.Scope is AgentChatScope.Clip c && c.ClipId == clip.ClipId)
                            || seenClips.Contains(clip.ClipId);
                        seenClips.Add(clip.ClipId);
                        if (!blocked && TryAcquireHold(entry))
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
        finally { inMutation = false; }
    }

    public IReadOnlyList<QueuedItem> QueuedItems()
    {
        var activeWholeProject = running.Any(entry => entry.Scope is AgentChatScope.WholeProject)
            || paused.Any(entry => entry.Scope is AgentChatScope.WholeProject);
        var seenWholeProject = false;
        var seenClips = new HashSet<string>(StringComparer.Ordinal);
        var assignedUpNext = false;
        var items = new List<QueuedItem>(queued.Count);

        for (var index = 0; index < queued.Count; index++)
        {
            var entry = queued[index];
            bool scopeReady;
            if (entry.Scope is AgentChatScope.WholeProject)
            {
                scopeReady = !activeWholeProject && !seenWholeProject && running.Count == 0 && paused.Count == 0 && index == 0;
                seenWholeProject = true;
            }
            else if (entry.Scope is AgentChatScope.Clip clip)
            {
                scopeReady = !activeWholeProject && !seenWholeProject
                    && !running.Any(item => item.Scope is AgentChatScope.Clip c && c.ClipId == clip.ClipId)
                    && !paused.Any(item => item.Scope is AgentChatScope.Clip c && c.ClipId == clip.ClipId)
                    && !seenClips.Contains(clip.ClipId);
                seenClips.Add(clip.ClipId);
            }
            else
            {
                scopeReady = false;
            }

            QueuePlacement placement;
            if (scopeReady && entry.HoldUsd > 0m && !holds.ContainsKey(entry.Id) &&
                spendBudget is { } budget && entry.HoldUsd > budget.Remaining)
            {
                placement = new QueuePlacement.WaitingForCap(RoundUpCents(entry.HoldUsd - budget.Remaining), budget.Remaining, budget.Cap);
            }
            else if (!assignedUpNext)
            {
                placement = new QueuePlacement.UpNext();
                assignedUpNext = true;
            }
            else
            {
                placement = new QueuePlacement.Queued();
            }
            items.Add(new(entry, placement));
        }
        return items;
    }

    private void RemoveActive(string id)
    {
        var index = running.FindIndex(entry => entry.Id == id);
        if (index >= 0) { running.RemoveAt(index); return; }
        index = paused.FindIndex(entry => entry.Id == id);
        if (index >= 0) paused.RemoveAt(index);
    }

    /// True when the cap can hold `usd` more right now.
    public bool CanHold(decimal usd) => usd <= 0m || spendBudget is null || usd <= spendBudget.Remaining;

    private bool TryAcquireHold(Entry entry)
    {
        if (entry.HoldUsd <= 0m || spendBudget is null) return true;
        // Only a hold that still covers the quote funds the entry; an empty or spent one never does.
        if (holds.TryGetValue(entry.Id, out var existing))
        {
            if (existing.Held >= entry.HoldUsd) return true;
            holds.Remove(entry.Id);
            existing.Release();
        }
        var hold = spendBudget.Reserve(entry.HoldUsd);
        if (hold is null) return false;
        holds[entry.Id] = hold;
        return true;
    }

    public static decimal RoundUpCents(decimal amount) =>
        amount <= 0m ? 0m : Math.Ceiling(amount * 100m) / 100m;
}
