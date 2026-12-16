using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Music;
using VoxClip.Core.Services.Project;
using VoxClip.Media.Frames;

namespace VoxClip.App.ViewModels;

/// <summary>A run of project changes that undo as one step. While <see cref="OwnsEdits"/> is false (the run waits for Claude) the
/// creator's edits are their own steps; a run change after one of them starts a new step under the group's name.</summary>
internal sealed class EditorUndoGroup(string name)
{
    internal string Name { get; } = name;
    /// <summary>The history entry the group pushed; later changes merge into it while it is still on top.</summary>
    internal object? Top { get; set; }
    internal MakeItDeferredLook? DeferredLook { get; set; }
    internal bool OwnsEdits { get; set; } = true;
    /// <summary>An undo or redo landed while it was open.</summary>
    internal bool Interrupted { get; set; }
}

internal sealed class MakeItDeferredLook(string clipId, ClipColorState before)
{
    internal string ClipId { get; } = clipId;
    internal ClipColorState Before { get; } = before;
    internal Project? ReadyProject { get; set; }
    internal ClipColorState? After { get; set; }
    internal ClipAutopilotOperation? Operation { get; set; }
    internal Func<bool, bool>? UpdateReview { get; set; }
    internal bool HasUndoStep { get; set; }

    internal bool IsActive(MakeItSeriesLookHistory history) => !HasUndoStep || history.Active.Contains(this);

    internal bool CanReplay(Project snapshot) => HasColor(Before, snapshot);

    internal bool HasColor(ClipColorState color, Project snapshot) =>
        snapshot.Edits.Clips.Any(clip => clip.Id == ClipId && (clip.Origin == ClipOrigin.Manual || clip.Selected)) &&
        ClipControlsProject.Controls(ClipId, snapshot) is { } controls && ClipColorState.Of(controls) == color;
}

/// <summary>Snapshots taken after a streamed clip's undo step inherit its final colour, but not over a later hand edit.</summary>
internal sealed class MakeItSeriesMusic
{
    internal IReadOnlyDictionary<string, ProjectMusic> SavedTracks { get; }
    internal IReadOnlyDictionary<string, string> Offers { get; }
    private HashSet<string> moods = [];
    internal Dictionary<string, ProjectMusic> Beds { get; } = new(StringComparer.Ordinal);
    internal HashSet<string> Attempted { get; } = new(StringComparer.Ordinal);

    internal MakeItSeriesMusic(Project project, string? dataRoot, bool offerTracks, IReadOnlyList<MusicAssetStore.StoredTrack> stored)
    {
        var generatedMoods = stored.Where(item => item.Track.Source == MusicSource.Generated)
            .DistinctBy(item => item.Track.Asset.Sha256).ToDictionary(item => item.Track.Asset.Sha256, item => item.Mood);
        SavedTracks = (offerTracks ? project.Music : []).Where(track => HasFile(track, dataRoot)).Concat(stored.Select(item => item.Track))
            .DistinctBy(track => track.Id).ToDictionary(track => track.Id, StringComparer.Ordinal);
        static string Short(string text) => text.Length <= 60 ? text : text[..60];
        Offers = SavedTracks.ToDictionary(pair => pair.Key, pair =>
        {
            var track = pair.Value;
            var mood = generatedMoods.GetValueOrDefault(track.Asset.Sha256) ?? track.Title;
            return string.Create(CultureInfo.InvariantCulture, $"{Short(track.Title)} · {track.Asset.DurationSeconds} s · Mood: {Short(mood)}");
        }, StringComparer.Ordinal);
    }

    internal static bool HasFile(ProjectMusic track, string? dataRoot) =>
        dataRoot is not null && File.Exists(MusicRenderInput.PathFor(track.Asset, dataRoot));

    private static readonly HashSet<string> MoodFillers = new(StringComparer.Ordinal) { "a", "an", "and", "the", "with" };

    internal static string Key(string mood)
    {
        var words = Regex.Split(mood.ToLowerInvariant(), @"[^\p{L}\p{M}\p{N}]+").Where(word => word.Length > 0).ToArray();
        var meaningful = words.Where(word => !MoodFillers.Contains(word)).ToArray();
        return string.Join(' ', meaningful.Length == 0 ? words : meaningful);
    }
    internal static string? Mood(ClipAutopilotPlan plan) => plan.PickedMusic is { } pick ? Key(pick.Mood) : null;
    internal void Collect(IEnumerable<ClipAutopilotPlan?> plans) => moods = plans.Select(plan => plan is null ? null : Mood(plan)).OfType<string>().ToHashSet(StringComparer.Ordinal);
    internal bool CanGenerate(string mood) => moods.Contains(mood) && !Attempted.Contains(mood);
    internal void Remember(ProjectMusic track, string mood) => Beds.TryAdd(mood, track);
}

internal sealed class MakeItSeriesLookHistory
{
    internal Guid Id { get; } = Guid.NewGuid();
    internal List<MakeItDeferredLook> Active { get; } = [];
}

/// <summary>✦ Make it postable (design §6.7), twin of the Mac <c>EditorModel</c> Make it postable extension.</summary>
public sealed partial class EditorViewModel
{
    private EditorUndoGroup? undoGroup;
    private MakeItSeriesLookHistory? seriesLookHistory;
    /// <summary>The runs, the series and the services.</summary>
    public MakeItController MakeIt { get; } = new();
    /// <summary>A run or its review changed: the panel redraws.</summary>
    public event EventHandler? MakeItChanged;
    internal event EventHandler<IReadOnlyList<AgentChatActivity.Worker>>? MakeItWorkerActivityChanged;
    /// <summary>A run started: the page shows the Make it postable panel.</summary>
    public event EventHandler? MakeItShown;
    /// <summary>▶ on a review row: the page seeks to this source time and plays.</summary>
    public event EventHandler<double>? MakeItPlayRequested;
    /// <summary>Change on a row the page owns (captions, rename, a phrase): the page opens that control.</summary>
    public event EventHandler<(MakeItRun Run, MakeItRow Row)>? MakeItChangeRequested;
    /// <summary>The look row's "All looks in Picture ›": the page shows the clip's Picture tab (looks spec §9.6).</summary>
    public event EventHandler<string>? MakeItShowPictureRequested;
    /// <summary>A question's other answer for the next request, sent once.</summary>
    private string? makeItNote;

    /// <summary>The clip style Make it postable follows.</summary>
    public MakeItStyle MakeItStyle => MakeItStyle.From(project.ClipStyle);

    private void MakeItNotify() => MakeItChanged?.Invoke(this, EventArgs.Empty);
    private void MakeItShownRequest() => MakeItShown?.Invoke(this, EventArgs.Empty);

    // MARK: One undo step over a run

    internal void BeginUndoGroup(string name) => undoGroup = new(name);
    internal void EndUndoGroup() => undoGroup = null;
    internal string? UndoGroupName => undoGroup?.Name;

    /// <summary>Every recorded change goes through here: inside an owning group it joins the group's step while that step is on top.</summary>
    private void PushHistory(string? actionName = null, AgentThread? replacedThread = null, bool independent = false)
    {
        foreach (var entry in redo) entry.RewriteFinish?.ReleaseTakes();
        redo.Clear();
        if (!independent && replacedThread is null && undoGroup is { OwnsEdits: true } group)
        {
            if (group.Top is not null && undo.TryPeek(out var top) && ReferenceEquals(top, group.Top)) return;
            var entry = CaptureHistory(group.Name);
            group.Top = entry;
            undo.Push(entry);
            if (group.DeferredLook is { HasUndoStep: false } look)
            {
                look.HasUndoStep = true;
                seriesLookHistory?.Active.Add(look);
            }
            return;
        }
        undo.Push(CaptureHistory(actionName, replacedThread));
    }

    private static void RebaseHistory(Stack<History> history, Func<Project, Project> rebase)
    {
        var entries = history.ToArray();
        history.Clear();
        foreach (var entry in entries.Reverse())
        {
            var rebased = rebase(entry.Project);
            history.Push(ReferenceEquals(rebased, entry.Project) ? entry : entry with
            {
                Project = rebased,
                State = ReferenceEquals(rebased.Edits, entry.Project.Edits) ? entry.State : EditingEngine.FromProject(rebased),
            });
        }
    }

    internal bool ReplaceChatProject(Project next, string name)
    {
        if (name == "Chat proposal") return SaveChatProposal(next) is not null;
        // A change to the chat's waiting rows alone is those rows, never the chat's whole copy (r24 D1).
        if (OnlyQueuedRowsChanged(next)) return MergeChatRows(next);
        // While the chat can't write the project, its writes that need no recording still land (r25 E1): waiting rows,
        // receipts and a run's stop row.
        if (IsReadOnly || IsRelinking) return MergeChatRows(next);
        if (name != "Chat purchase") return CommitProject(next, name, joinsEarlierUndo: name == "Chat update", allowsUntranscribed: true, fromAgentChat: name == "Chat update") is not null;
        if (isLeaving || next.Id != project.Id || !ReferenceEquals(next.Edits, project.Edits)) return false;
        var modifiedAt = now();
        project = project with { AgentThread = next.AgentThread, ModifiedAt = modifiedAt > project.ModifiedAt ? modifiedAt : project.ModifiedAt.AddTicks(1) };
        Refresh(previewAffected: false, editsChanged: false);
        return true;
    }

    /// <summary>The chat's writes that need no recording, and so are always taken (r24 D1, r25 E1): its waiting rows (a
    /// request saved to wait, removed from the queue or put in order), its receipts, and a run's stop row. They go onto the
    /// editor's latest project, never the chat's whole copy, and nothing else in the project changes, so the preview stays as
    /// it is. A stop row replaces a row the editor still has running with the chat's stopped, failed or waiting one, adding no
    /// change. A charge that happened is never unrecorded: every receipt the editor or the chat has stays, once. False when
    /// the project is leaving or can't take the rows.</summary>
    internal bool MergeChatRows(Project next)
    {
        if (isLeaving || ChatRowsOnto(project, next) is not { } merged) return false;
        if (merged.AgentThread is { } thread && project.AgentThread?.Turns.SequenceEqual(thread.Turns) == true) return true;
        if (merged.AgentThread is { } grown)
        {
            // A new waiting row can take the thread past its bounds: the save's retention pass makes room, as the chat's own
            // save did.
            try { merged = merged with { AgentThread = AgentTurns.RetainCheckpoints(grown, AgentChatPinnedTurns) }; }
            catch (AgentTurnException) { return false; }
        }
        else return true;
        var changedAt = now();
        project = merged with { ModifiedAt = changedAt > project.ModifiedAt ? changedAt : project.ModifiedAt.AddTicks(1) };
        Refresh(previewAffected: false, editsChanged: false);
        return true;
    }

    /// <summary><paramref name="basis"/> with the chat rows of <paramref name="chat"/> that need no recording (r25 E1, r26
    /// F4): its waiting rows, its receipts and a run's stop row over a row <paramref name="basis"/> still has running. Null
    /// when a receipt either side has would be lost.</summary>
    private static Project? ChatRowsOnto(Project basis, Project chat)
    {
        var next = chat;
        var start = basis;
        if (basis.AgentThread is { } mine && next.AgentThread is { } theirs)
        {
            var byId = new Dictionary<string, AgentTurn>(StringComparer.Ordinal);
            foreach (var turn in theirs.Turns) byId.TryAdd(turn.Id, turn);
            basis = basis with
            {
                AgentThread = mine with
                {
                    Turns = [.. mine.Turns.Select(row =>
                    {
                        if (!byId.TryGetValue(row.Id, out var other)) return row;
                        if (row.State == AgentTurnState.Running && other.State is AgentTurnState.Stopped or AgentTurnState.Failed
                                or AgentTurnState.Queued && other.Changes.Count <= row.Changes.Count)
                            return other;
                        var added = other.Events.Where(item => item.Kind == AgentEventKind.Bought && !row.Events.Contains(item)).ToList();
                        return added.Count == 0 ? row : row with { Events = [.. row.Events, .. added] };
                    })],
                },
            };
        }
        var rows = next.AgentThread?.Turns.Where(turn => turn.State == AgentTurnState.Queued).ToList() ?? [];
        var merged = AgentTurns.ReplacingQueuedRows(basis, rows, next.AgentThread);
        // A receipt the chat filed on a row the editor doesn't have, or on a waiting row of its own that left, is filed
        // again here; then no receipt the editor had may be missing.
        var owed = Receipts(next);
        foreach (var item in Receipts(merged)) owed.Remove(item);
        foreach (var item in owed)
        {
            var live = next.AgentThread?.Turns.FirstOrDefault(row => row.Kind == AgentTurnKind.Run && row.State == AgentTurnState.Kept && row.Events.Contains(item));
            merged = AgentTurns.RecordCharge(merged, item, null, next.AgentThread?.Mode ?? AgentMode.Propose, live?.Id);
        }
        var lost = Receipts(start);
        foreach (var item in Receipts(merged)) lost.Remove(item);
        return lost.Count > 0 ? null : merged;
    }

    private static List<AgentEvent> Receipts(Project source) =>
        [.. (source.AgentThread?.Turns ?? []).SelectMany(turn => turn.Events).Where(item => item.Kind == AgentEventKind.Bought)];

    /// <summary>Whether <paramref name="next"/> differs from the project only in the chat's waiting rows (r23 C7). Compared
    /// as written, so the write pass's own normalization and the session's copies of unchanged parts aren't changes. While the
    /// project has no thread yet, a thread that holds only waiting rows is no thread beyond them, so the chat's first held
    /// request is a queue change too (r25 JJ2). Once a thread exists, a change to its mode or any other field is not (r26
    /// F3).</summary>
    private bool OnlyQueuedRowsChanged(Project next)
    {
        Project Settled(Project source) => source with
        {
            ModifiedAt = project.ModifiedAt,
            AgentThread = source.AgentThread is { } thread && (project.AgentThread is not null || thread.Turns.Any(turn => turn.State != AgentTurnState.Queued))
                ? thread with { Turns = [.. thread.Turns.Where(turn => turn.State != AgentTurnState.Queued)] }
                : null,
        };
        try { return ProjectSerialization.Serialize(Settled(next)) == ProjectSerialization.Serialize(Settled(project)); }
        catch (Exception) { return false; }
    }

    private Project LogHandEdit(Project next, string name, DateTimeOffset at)
    {
        if (next.AgentThread is null || !ReferenceEquals(project.AgentThread, next.AgentThread)) return next;
        try
        {
            return AgentTurns.LogHandEdit(project, next, name, next.Edits.Clips.FirstOrDefault(clip => clip.Id == next.Edits.ActiveClipId)?.Title ?? "Full Take", at,
                AgentChatPinnedTurns);
        }
        catch (AgentTurnException error) when (error.Error == AgentTurnError.ThreadFull)
        {
            // The edit still applies; only its chat history can't be kept while the chat is full. Said once, inline.
            if (Notice != AgentChatSession.ChatFullReason) Notice = AgentChatSession.ChatFullReason;
            return next;
        }
    }

    /// <summary>Replaces the project as one step named <paramref name="name"/> (or the open group's), rebuilding the edit state.</summary>
    internal bool ReplaceProject(Project next, string name, bool joinsEarlierUndo = false, bool allowsUntranscribed = false, bool rebasesHistory = false)
        => CommitProject(next, name, joinsEarlierUndo, allowsUntranscribed, rebasesHistory) is not null;

    internal Project? SaveChatProposal(Project next) => CommitProject(next, "Chat proposal", allowsUntranscribed: true, rebasesHistory: true, fromAgentChat: true);

    private Project? CommitProject(Project next, string name, bool joinsEarlierUndo = false, bool allowsUntranscribed = false, bool rebasesHistory = false, bool fromAgentChat = false)
    {
        if (isLeaving || IsReadOnly || (state is null && !allowsUntranscribed) || ReferenceEquals(next, project)) return null;
        var notesOnly = !ReferenceEquals(next.Notes, project.Notes) && next with { Notes = project.Notes } == project;
        next = CommittingCutEdges(project, next);
        next = ListenThroughEdits.AfterVoiceEdit(project, next);
        var previewAffected = !fromAgentChat || !AgentChatSession.ClipInputsMatch(project, next, project.Edits.ActiveClipId);
        var editsChanged = state is null || !ReferenceEquals(next.Edits, project.Edits) || !ReferenceEquals(next.Transcript, project.Transcript)
            || !ReferenceEquals(next.Media, project.Media) || (previewAffected && !ReferenceEquals(next.VoiceLab, project.VoiceLab));
        var transcriptLayoutAffected = previewAffected || state is null || !ReferenceEquals(next.Transcript, project.Transcript)
            || !ReferenceEquals(next.Media, project.Media) || next.Edits.ActiveClipId != project.Edits.ActiveClipId;
        var nextState = editsChanged ? EditingEngine.FromProject(next) : state;
        if (nextState is null && (!allowsUntranscribed || state is not null)) return null;
        var modifiedAt = now();
        next = LogHandEdit(next, name, modifiedAt);
        if (name == "Make it postable")
            next = AgentClipReference.RecordProposal(next, project, name, ClaudeModeOn ? AgentMode.Claude : AgentMode.Propose);
        if (previewAffected) CaptionDrag.Cancel();
        if (rebasesHistory)
        {
            if (undo.Count > 0 || redo.Count > 0)
            {
                var rebase = AgentTurns.HistoryRebase(project, next);
                RebaseHistory(undo, rebase);
                RebaseHistory(redo, rebase);
            }
            if (undoGroup is not null) undoGroup.Interrupted = true;
        }
        else if (!joinsEarlierUndo) PushHistory(name, ReferenceEquals(next.AgentThread, project.AgentThread) ? null : next.AgentThread, independent: notesOnly);
        state = nextState;
        var switchedProject = next.Id != project.Id;
        var saved = next with { ModifiedAt = modifiedAt > project.ModifiedAt ? modifiedAt : project.ModifiedAt.AddTicks(1) };
        project = saved;
        if (switchedProject) DetachClaudeSpendBudget();
        Refresh(previewAffected: previewAffected, editsChanged: editsChanged, transcriptLayoutAffected: transcriptLayoutAffected);
        return saved;
    }

    // MARK: Price

    /// <summary>The planner's limits, read once per shared root: every row's title asks for the cap.</summary>
    private static readonly System.Collections.Concurrent.ConcurrentDictionary<string, ClipAutopilotLimits> makeItLimits = new(StringComparer.Ordinal);

    /// <summary>The click's upfront cap (design §6.7): the voice for up to the planner's rewrite limit on this clip's length, first
    /// takes plus the same again for automatic fixes. A generated track is made only from what is left of it (free tracks come first). Null when nothing can cost
    /// anything: rewording is off, or no voice can be made.</summary>
    public decimal? MakeItCap(string clipId)
    {
        var voice = MakeItVoiceCap(clipId);
        var illustration = MakeIt.Services?.Assets?.Price;
        return voice is null && illustration is null ? null : (voice ?? 0) + (illustration ?? 0);
    }

    private decimal? MakeItVoiceCap(string clipId)
    {
        if (MakeIt.Services is not { SharedRoot: { } root, Prices: { } prices } services || !MakeItStyle.Rewrites || !services.VoiceAvailable()) return null;
        if (ClipSpan(clipId) is not { } span) return null;
        try
        {
            var limits = makeItLimits.GetOrAdd(root, path => ClipAutopilotPrompt.Load(path).Limits);
            var words = Words.Skip(span.First).Take(span.Last - span.First + 1).Where(word => word.Kind == WordKind.Word && state?.CutWordIds.Contains(word.Id) != true).ToArray();
            var limit = Math.Min(limits.MaxRewrites * limits.MaxRewriteTextWords, words.Length);
            if (limit <= 0) return null;
            var average = words.Average(word => (double)DisplayText(word).Length);
            var characters = Math.Ceiling(limit * (average + 1));
            var estimate = VoiceLabPricing.Estimate(VoiceLabPricedOperation.ElevenLabsTextToSpeech, VoiceLabWordingFit.ModelId, characters, 1, null, prices);
            return estimate.Usd is > 0 and var usd ? usd * 2 : null;
        }
        catch (Exception exception) when (exception is VoxClipException or VoiceLabException or IOException or JsonException) { return null; }
    }

    /// <summary>"✦ Make it postable · up to $0.42", or without an amount when nothing can cost anything.</summary>
    public string MakeItTitle(string clipId) => MakeItCap(clipId) is { } cap ? "✦ Make it postable · up to " + MakeItController.Dollars(cap) : "✦ Make it postable";

    // MARK: Entry points

    /// <summary>The clip's word span, or null when its words are gone.</summary>
    private (int First, int Last)? ClipSpan(string clipId)
    {
        if (state?.Clips.FirstOrDefault(clip => clip.Id == clipId) is not { } clip) return null;
        var first = Index(clip.StartWordId);
        var last = Index(clip.EndWordId);
        return first >= 0 && last >= first ? (first, last) : null;
    }

    /// <summary>✦ Make it postable can run on this clip: services are set, nothing else runs, and the clip has words to keep.</summary>
    public bool CanMakeItPostable(string clipId)
    {
        if (MakeIt.Services is null || MakeIt.Active is not null || isLeaving || IsReadOnly || Busy || !HasTranscript ||
            MakeItRecordingReason(clipId) is not null || ClipSpan(clipId) is not { } span) return false;
        return Words.Skip(span.First).Take(span.Last - span.First + 1).Any(word => word.Kind == WordKind.Word && state?.CutWordIds.Contains(word.Id) != true);
    }

    /// <summary>"✦ Make top 3 postable" can run: two or more suggestions are waiting and nothing else runs.</summary>
    public bool CanMakeTopPostable => RankedSuggestions.Any(clip => CanMakeItPostable(clip.Id));

    internal string? MakeItRecordingReason(string clipId) => RecordingRenderReason(clipId);
    internal string? MakeTopRecordingReason => CanMakeTopPostable ? null
        : RankedSuggestions.Select(clip => MakeItRecordingReason(clip.Id)).FirstOrDefault(reason => reason is not null);

    /// <summary>The click: a suggestion is kept first, in the same undo step as everything the run applies. The click approves the
    /// cap shown on the button; the run never spends past it.</summary>
    public bool MakeItPostable(string clipId) => MakeItPostable(clipId, beginsGroup: true);

    internal bool RetryMakeItPostable(MakeItRun run) =>
        run.Phase == MakeItPhase.Failed && ReferenceEquals(MakeIt.Run(run.ClipId), run) &&
        StartMakeIt(run.ClipId, beginsGroup: true, notices: run.Notices) is not null;

    /// <summary>Starts a run. <paramref name="beginsGroup"/> false continues the undo group the caller opened (the tone row's Change,
    /// which took the clip's decisions back first), so the whole change is one step.</summary>
    internal bool MakeItPostable(string clipId, bool beginsGroup) => StartMakeIt(clipId, beginsGroup) is not null;

    internal async Task<bool> PurchaseMakeItPostableAsync(AgentOffer offer, decimal approved, AgentChatViewModel chat,
        CancellationToken ct, Action? starting = null)
    {
        if (offer.Target is not { } clipId) return false;
        using var hold = TryHoldProjectWork();
        if (hold is null) return false;
        var settled = await chat.PurchaseOfferAsync(offer, approved, token =>
        {
            starting?.Invoke();
            return BuyMakeItPostableAsync(clipId, approved, token);
        }, ct);
        if (settled) await SaveProjectWorkAsync();
        return settled;
    }

    internal async Task<AgentOffers.Receipt?> BuyMakeItPostableAsync(string clipId, decimal approved, CancellationToken ct)
    {
        if (ct.IsCancellationRequested || StartMakeIt(clipId, true, new(approved, allowsTopUp: false)) is not { } run) return null;
        using var stop = ct.Register(run.Cancellation.Cancel);
        try { if (run.Task is { } task) await task; }
        catch (Exception error) when (error is not OutOfMemoryException && run.Spent > 0) { }
        return run.Spent > 0 ? new(run.PurchasedAssetId ?? run.ClipId, run.Spent) : null;
    }

    private MakeItRun? StartMakeIt(string clipId, bool beginsGroup, MakeItBudget? approved = null, SkillRunNotices? notices = null)
    {
        if (!CanMakeItPostable(clipId) || MakeIt.Services is not { } services) return null;
        // Build the run before holding the project, so a setup failure can never leave the leave guard held.
        var run = new MakeItRun(clipId, approved?.Cap ?? MakeItCap(clipId), approved,
            videoBudget: approved is null ? VideoSpendBudget : null) { ChatApproved = approved is not null, Notices = notices ?? new() };
        var hold = TryHoldProjectWork();
        if (hold is null) return null;
        run.Task = PerformAndSaveMakeItAsync(hold, () =>
        {
            MakeIt.Insert(run);
            if (beginsGroup || undoGroup is null) BeginUndoGroup("Make it postable");
            if (Clips.FirstOrDefault(clip => clip.Id == clipId)?.IsSuggested == true) KeepForRowAction(clipId);
            undoGroup!.OwnsEdits = false;
            SetScope(clipId);
            MakeItShown?.Invoke(this, EventArgs.Empty);
            MakeItNotify();
            return PerformAsync(run, services);
        });
        return run;
    }

    private async Task PerformAndSaveMakeItAsync(IDisposable hold, Func<Task> work)
    {
        using (hold)
        {
            var before = project;
            try { await work(); }
            finally { if (!ReferenceEquals(project, before)) await SaveProjectWorkAsync(); }
        }
    }

    /// <summary>The suggestions "✦ Make top 3" takes, best first: the planner's score, else Find Clips' score, then their order.</summary>
    public IReadOnlyList<ClipRow> RankedSuggestions => SuggestedClips
        .OrderByDescending(clip => MakeIt.Score(clip.Id)?.Score ?? clip.Score ?? 0).ThenBy(clip => clip.Number).ToArray();

    /// <summary>"✦ Make top 3 postable": one request plans the best suggestions at once (at most three in flight), each told its rank,
    /// Find Clips' title and reason, and the other clips, so the series stays varied. Each clip is applied as soon as its plan is ready,
    /// while the others are still planned: its own cap, its own undo step, kept first. Claude mode passes the video's
    /// <paramref name="budget"/> (the runs share it instead of each having its own cap) and its <paramref name="clock"/>, which times
    /// each clip's plan and apply (ai.md §16.12).</summary>
    public bool MakeTopPostable(int count = 3, MakeItBudget? budget = null, ClaudeModeClock? clock = null)
        => MakeTopPostable(count, budget, clock, onlyClipIds: null);

    internal bool MakeFoundClipsPostable(int count, IReadOnlyList<string> clipIds, SkillRunNotices? notices = null) =>
        MakeTopPostable(count, null, null, clipIds, notices);

    private bool MakeTopPostable(int count, MakeItBudget? budget, ClaudeModeClock? clock, IReadOnlyList<string>? onlyClipIds,
        SkillRunNotices? notices = null)
    {
        if (count <= 0 || !CanMakeTopPostable || MakeIt.Services is null || project.Transcript is not { } transcript) return false;
        if (onlyClipIds is null && budget is null && clock is null && MakeIt.Services.FindStory is { } findStory) return findStory(count);
        var ranked = RankedSuggestions.Where(clip => (onlyClipIds?.Contains(clip.Id) ?? true) && CanMakeItPostable(clip.Id))
            .Take(count).Select(clip => (Row: clip, Span: ClipSpan(clip.Id)))
            .Select(item => (item.Row.Id, Span: new WordSpan(item.Span!.Value.First, item.Span.Value.Last), item.Row)).ToArray();
        var moments = ranked.Select(item => (item.Id, ClipAutopilotMoment.Found(item.Span, item.Row.Title, item.Row.Reason, MakeIt.Score(item.Id)?.Score ?? item.Row.Score ?? 0) with
        {
            OrderedParts = MakeItParts(item.Row.Clip, transcript.Words),
            Shape = item.Row.Clip.Kind == StoryClipKind.Showreel ? "showreel" : null
        })).ToArray();
        return LaunchPostableSeries(moments, budget, clock, storyFirst: false, notices);
    }

    internal const int FindClipsNoteLimit = 500;

    internal static string NormalizeFindClipsNote(string note)
    {
        var trimmed = EditingAlgorithms.JsTrim(note);
        if (trimmed.Length <= FindClipsNoteLimit) return trimmed;
        var length = char.IsHighSurrogate(trimmed[FindClipsNoteLimit - 1]) ? FindClipsNoteLimit - 1 : FindClipsNoteLimit;
        return trimmed[..length];
    }

    internal ClipAutopilotRequest MakeStoryRequest(VoxClip.Core.Domain.Transcript.Transcript transcript, string? findNote = null, bool claudeRun = false) =>
        new(transcript, EditsForStoryTranscript(transcript), new ClipAutopilotMode.Series(null))
        {
            CaptionPreference = MakeItStyle.CaptionPreference, Note = findNote is null ? MakeItNoteText() : NormalizeFindClipsNote(findNote), Tone = MakeItPlannerTone(),
            Notes = new RecordingNotes.RequestContext(project),
            FootageSources = project.Media.AdditionalSources ?? [], MusicTracks = MakeItMusicTracks(), VoiceSegments = project.VoiceLab.Segments,
            DiscoveryRun = claudeRun ? SkillLibrary.ClaudeMode : SkillLibrary.FindClips,
            DiscoverySkill = claudeRun ? ClipsAutopilot.ClaudeSkill : null, PostSkill = ClipsAutopilot.PostSkill
        };

    internal IReadOnlyList<(string Id, ClipAutopilotMoment Moment)> InstallStoryMoments(ClipAutopilotResult discovery, int? count,
        string provider, string digest, SkillRunNotices notices)
    {
        notices.Merge(discovery.SkillNotices);
        var moments = count is { } limit ? discovery.Series.Moments.Take(limit).ToArray() : discovery.Series.Moments;
        if (moments.Count == 0 || project.Transcript is not { } transcript) return [];
        var words = transcript.Words;
        var clips = moments.Select(moment => new AiClip(moment.Title, moment.Idea, moment.Score,
            words[moment.StartWord].Id, words[moment.EndWord].Id, moment.Parts.Count > 1 ? moment.Parts.Select(part =>
                new ClipWordRange(words[part.StartWord].Id, words[part.EndWord].Id)).ToArray() : null, moment.MissingFromTake)).ToArray();
        var kinds = moments.Select<ClipAutopilotMoment, StoryClipKind?>(moment => moment.Kind switch
        {
            "showreel" => StoryClipKind.Showreel, "story" => StoryClipKind.Story, _ => null
        }).ToArray();
        AddAiResult(new(Guid.NewGuid().ToString("N"), DateTimeOffset.UtcNow, provider, discovery.Model, ClipPreset.Best, null, transcript.Language, digest, clips), kinds, "Make it postable");
        var eligible = SuggestedClips;
        var picked = new List<(string Id, ClipAutopilotMoment Moment)>();
        foreach (var moment in moments)
        {
            var parts = moment.Parts.Select(part => (words[part.StartWord].Id, words[part.EndWord].Id));
            var match = eligible.FirstOrDefault(row => row.Clip.PlayParts.Select(part => (part.StartWordId, part.EndWordId)).SequenceEqual(parts));
            if (match is not null) picked.Add((match.Id, moment));
        }
        return picked;
    }

    internal bool MakeStoryPostable(IReadOnlyList<(string Id, ClipAutopilotMoment Moment)> story, MakeItBudget? budget = null,
        ClaudeModeClock? clock = null, SkillRunNotices? notices = null) =>
        LaunchPostableSeries(story.Where(item => CanMakeItPostable(item.Id)).ToArray(), budget, clock, storyFirst: true, notices);

    private bool LaunchPostableSeries(IReadOnlyList<(string Id, ClipAutopilotMoment Moment)> ranked, MakeItBudget? budget, ClaudeModeClock? clock,
        bool storyFirst, SkillRunNotices? notices)
    {
        if (ranked.Count == 0 || MakeIt.Services is not { } services || project.Transcript is not { } transcript) return false;
        var spans = ranked.Select(item => new WordSpan(item.Moment.StartWord, item.Moment.EndWord)).ToArray();
        notices ??= new();
        var runs = ranked.Select(item => new MakeItRun(item.Id, budget?.Cap ?? MakeItCap(item.Id), budget,
            videoBudget: budget is null ? VideoSpendBudget : null) { Notices = notices }).ToArray();
        var hold = TryHoldProjectWork();
        if (hold is null) return false;
        var task = PerformAndSaveMakeItAsync(hold, () =>
        {
            MakeIt.SetSeries(ranked.Select(item => item.Id).ToArray(), budget);
            foreach (var run in runs.Reverse()) { MakeIt.Insert(run); run.Line("Waiting for Claude…"); }
            MakeItShown?.Invoke(this, EventArgs.Empty);
            MakeItNotify();
            var offerTracks = MakeItStyle.Music || ranked.Any(item => item.Moment.Kind == "showreel");
            var request = MakeStoryRequest(transcript, claudeRun: clock is not null) with
            {
                Mode = storyFirst ? new ClipAutopilotMode.Series(null) : new ClipAutopilotMode.Clips(spans),
                Moments = ranked.Select(item => item.Moment).ToArray()
            };
            return PerformSeriesAsync(runs, spans, request, services, clock, project, offerTracks);
        });
        foreach (var run in runs) run.Task = task;
        MakeIt.SeriesTask = task;
        return true;
    }

    /// <summary>Applies ready plans as they arrive, except plans that may buy music wait for the full series. A failed plan does not
    /// stop the other clips. Stop cancels planning and stops the clip being applied at its next safe point.</summary>
    private async Task PerformSeriesAsync(MakeItRun[] runs, WordSpan[] spans, ClipAutopilotRequest request, MakeItServices services, ClaudeModeClock? clock,
        Project musicProject, bool offerTracks)
    {
        var agentWorkers = MakeIt.AgentWorkers;
        var activityId = agentWorkers.Begin(runs.Select(run => run.ClipId), snapshot => MakeItWorkerActivityChanged?.Invoke(this, snapshot));
        var applied = new HashSet<int>();
        var lookHistory = seriesLookHistory ??= new MakeItSeriesLookHistory();
        var deferredLooks = new Dictionary<int, MakeItDeferredLook>();
        var stopped = false;
        var canGenerate = Music.Services is not null && runs.Any(run => run.Remaining is not null && run.Budget is not { PaidAllowed: false });
        // Each clip's frames, from the whole video's pass, just before its send (null without faces: text only, as before).
        var frames = MakeItFrameSource(runs.Select(run => run.ClipId).ToArray());
        try
        {
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(runs.Select(run => run.Cancellation.Token).ToArray());
            var musicServices = Music.Services;
            var stored = offerTracks && musicServices is not null
                ? await MusicAssetStore.ReusableTracksAsync(musicProject.Id, musicServices.DataRoot, linked.Token) : [];
            if (linked.IsCancellationRequested) return;
            var music = new MakeItSeriesMusic(musicProject, musicServices?.DataRoot, offerTracks, stored);
            request = request with { MusicTracks = music.Offers };
            // The planner reports from its own threads; the ready plans and failures come back here, on the editor's thread, in order.
            var events = System.Threading.Channels.Channel.CreateUnbounded<(int Clip, ClipAutopilotPlan? Plan)>();
            var lines = Progress(runs);
            var report = new InlineProgress<ClipAutopilotProgress>(progress =>
            {
                agentWorkers.Report(progress, activityId);
                switch (progress)
                {
                    case ClipAutopilotProgress.Planning planning: clock?.Begin(ClaudeModeStage.Plan, planning.Clip + 1); break;
                    case ClipAutopilotProgress.Ready ready: clock?.End(ClaudeModeStage.Plan, ready.Clip + 1); events.Writer.TryWrite((ready.Clip, ready.Plan)); break;
                    case ClipAutopilotProgress.Failed failed:
                        clock?.End(ClaudeModeStage.Plan, failed.Clip + 1);
                        if (failed.Of > 1) events.Writer.TryWrite((failed.Clip, null));
                        break;
                }
                lines.Report(progress);
            });
            async Task<(ClipAutopilotSeries? Series, Exception? Error)> PlanAsync()
            {
                try { return (await services.Plan(request, report, frames, linked.Token), null); }
                catch (Exception exception) when (exception is not OutOfMemoryException) { return (null, exception); }
                finally { events.Writer.TryComplete(); }
            }
            var planning = PlanAsync();
            await foreach (var (index, plan) in events.Reader.ReadAllAsync())
            {
                if (index < 0 || index >= runs.Length || applied.Contains(index)) continue;
                if (stopped) continue;
                if (plan is not null && canGenerate && (MakeItStyle.Music || plan.Kind == "showreel") &&
                    MakeItSeriesMusic.Mood(MakeItMusicPlan(plan, music)) is not null && MusicProject.Entry(runs[index].ClipId, project) is null) continue;
                applied.Add(index);
                if (plan is null)
                {
                    if (runs[index].Phase == MakeItPhase.Planning) Fail(runs[index], "Claude couldn't plan this clip. Nothing was changed.");
                    continue;
                }
                var run = runs[index];
                MakeItDeferredLook? look = null;
                if (ClipControlsProject.Controls(run.ClipId, project) is { } controls)
                {
                    look = new(run.ClipId, ClipColorState.Of(controls));
                    deferredLooks.Add(index, look);
                    run.SeriesColourPending = true;
                }
                stopped = await ApplyPlannedAsync(run, plan, spans[index], services, clock, index + 1, music, activityId, look);
                if (stopped) await linked.CancelAsync();
            }
            var (series, error) = await planning;
            if (stopped || linked.IsCancellationRequested)
            {
                FinalizeRetainedSeries(runs, deferredLooks, lookHistory, services.Looks, activityId);
                return;
            }
            if (error is not null)
            {
                FinalizeRetainedSeries(runs, deferredLooks, lookHistory, services.Looks, activityId);
                if (Cancelled(error)) return;
                var message = UiError.Message(error, "Make it postable");
                foreach (var (run, index) in runs.Select((run, index) => (run, index)).Where(item => !applied.Contains(item.index) && item.run.Running))
                    Fail(run, message.Length == 0 ? "Claude couldn't plan these clips. Nothing was changed." : message);
                return;
            }
            var finalPlans = runs.Select((_, index) =>
            {
                var offered = request.Moments[index].Parts;
                return series!.PlanAtInputIndex(index) ?? series.Plans.FirstOrDefault(candidate => candidate.Parts.All(part =>
                    offered.Any(range => range.StartWord <= part.StartWord && part.EndWord <= range.EndWord)));
            }).ToArray();
            music.Collect(finalPlans.Select(plan => plan is null ? null : MakeItMusicPlan(plan, music)));
            for (var index = 0; index < runs.Length; index++)
            {
                var run = runs[index];
                var plan = finalPlans[index];
                if (applied.Contains(index))
                {
                    if (plan is not null && deferredLooks.TryGetValue(index, out var look)) ApplySeriesLook(plan, run, look, lookHistory);
                    run.SeriesColourPending = false;
                    agentWorkers.FinishApplying(index, run.Phase == MakeItPhase.Ready, activityId);
                    continue;
                }
                if (!run.Running) continue;
                if (plan is null) { Fail(run, "Claude couldn't plan this clip. Nothing was changed."); continue; }
                if (await ApplyPlannedAsync(run, plan, spans[index], services, clock, index + 1, music, activityId)) break;
            }
        }
        finally
        {
            agentWorkers.Finish(activityId);
            foreach (var look in deferredLooks.Values) look.ReadyProject = null;
            foreach (var run in runs)
            {
                run.SeriesColourPending = false;
                if (run.Running) run.Phase = MakeItPhase.Stopped;
            }
            MakeIt.SeriesTask = null;
            MakeItNotify();
        }
    }

    private void FinalizeRetainedSeries(MakeItRun[] runs, IReadOnlyDictionary<int, MakeItDeferredLook> deferredLooks,
        MakeItSeriesLookHistory history, ClipLookLibrary? looks, Guid activityId)
    {
        if (looks is null || isLeaving || IsReadOnly) return;
        var kept = KeptClips.Select(clip => clip.Id).ToHashSet();
        var retained = runs.Select((run, index) => run.Phase == MakeItPhase.Ready && kept.Contains(run.ClipId)
            && deferredLooks.TryGetValue(index, out var look) && look.IsActive(history) ? run.Plan : null).ToArray();
        var series = ClipAutopilotValidator.RetainedSeries(retained, looks);
        for (var index = 0; index < runs.Length; index++)
        {
            var run = runs[index];
            if (series.PlanAtInputIndex(index) is { } plan && deferredLooks.TryGetValue(index, out var look))
                ApplySeriesLook(plan, run, look, history);
            if (run.SeriesColourPending && run.Phase == MakeItPhase.Ready && kept.Contains(run.ClipId))
            {
                run.SeriesColourPending = false;
                MakeIt.AgentWorkers.FinishApplying(index, true, activityId);
            }
        }
    }

    /// <summary>Applies one planned clip of a series as its own undo step, kept first, sharing the planner's AI lease with its own Rewrite
    /// steps while the other clips are still planned. True when the run was stopped.</summary>
    private async Task<bool> ApplyPlannedAsync(MakeItRun run, ClipAutopilotPlan plan, WordSpan span, MakeItServices services, ClaudeModeClock? clock, int clip,
        MakeItSeriesMusic music, Guid activityId, MakeItDeferredLook? deferredLook = null)
    {
        try { return await ApplyPlannedEditsAsync(run, plan, span, services, clock, clip, music, deferredLook); }
        finally
        {
            if (!run.SeriesColourPending || run.Phase != MakeItPhase.Ready)
                MakeIt.AgentWorkers.FinishApplying(clip - 1, run.Phase == MakeItPhase.Ready, activityId);
        }
    }

    private async Task<bool> ApplyPlannedEditsAsync(MakeItRun run, ClipAutopilotPlan plan, WordSpan span, MakeItServices services, ClaudeModeClock? clock,
        int clip, MakeItSeriesMusic music, MakeItDeferredLook? deferredLook)
    {
        if (run.Cancelled) { run.Phase = MakeItPhase.Stopped; return true; }
        // A plan may tighten its span; it stays inside the span it was asked for.
        if (!span.Contains(plan.StartWord) || !span.Contains(plan.EndWord)) { Fail(run, "Claude couldn't plan this clip. Nothing was changed."); return false; }
        if (IsReadOnly || isLeaving || state?.Clips.Any(item => item.Id == run.ClipId) != true) { Fail(run, "This clip changed. Nothing was changed."); return false; }
        var started = clock?.Elapsed;
        var reveal = run.Budget is null || ClaudeModeReady.Count == 0;
        if (reveal) MakeIt.ShownClipId = run.ClipId;
        BeginUndoGroup("Make it postable");
        undoGroup!.DeferredLook = deferredLook;
        run.SeriesMusic = music;
        try
        {
            if (Clips.FirstOrDefault(item => item.Id == run.ClipId)?.IsSuggested == true) KeepForRowAction(run.ClipId);
            if (reveal) SetScope(run.ClipId);
            await LlmRuns.SharingAsync(() => FinishAsync(run, plan, services, series: true));
        }
        finally { run.SeriesMusic = null; EndUndoGroup(); }
        if (run.Phase == MakeItPhase.Ready && deferredLook is not null) deferredLook.ReadyProject = project;
        if (run.Phase == MakeItPhase.Ready && clock is not null && started is { } since) clock.Record(ClaudeModeStage.Apply, clip, since);
        return run.Phase == MakeItPhase.Stopped;
    }

    private void ApplySeriesLook(ClipAutopilotPlan plan, MakeItRun run, MakeItDeferredLook look, MakeItSeriesLookHistory history)
    {
        if (run.Phase != MakeItPhase.Ready || isLeaving || IsReadOnly || look.Operation is not { } prior) return;
        var isCurrent = look.IsActive(history) && look.CanReplay(project);
        if ((isCurrent ? project : look.HasUndoStep ? look.ReadyProject : null) is not { } next || !look.CanReplay(next)) return;
        var operation = prior with { Action = new ClipAutopilotAction.Look(run.ClipId, plan.ClipLookChoice), Reason = plan.ClipLookChoice.Reason };
        PictureClaudePick? pick = null;
        var (inverse, row) = MakeItStep(operation, plan, run, ref next, MakeItStyle, showOriginalLook: true, recordLookPick: value => pick = value);
        if (row is null) return;
        if (inverse is not null && isCurrent)
        {
            if (look.HasUndoStep)
            {
                if (!ReplaceProject(next, "Make it postable", joinsEarlierUndo: true)) return;
            }
            else
            {
                BeginUndoGroup("Make it postable");
                undoGroup!.DeferredLook = look;
                try { if (!ReplaceProject(next, "Make it postable")) return; }
                finally { EndUndoGroup(); }
            }
        }
        if (ClipControlsProject.Controls(run.ClipId, next) is { } after) look.After = ClipColorState.Of(after);
        var weakRun = new WeakReference<MakeItRun>(run);
        look.UpdateReview = visible =>
        {
            if (!weakRun.TryGetTarget(out var currentRun) || MakeIt.Run(currentRun.ClipId) != currentRun) return false;
            var rowIndex = currentRun.Rows.FindIndex(item => item.Id == row.Id);
            if (!visible)
            {
                if (rowIndex >= 0) currentRun.Rows.RemoveAt(rowIndex);
                return currentRun.Inverses.Remove(operation.Id) || rowIndex >= 0;
            }
            if (rowIndex >= 0 && !currentRun.Rows[rowIndex].Undone) return false;
            if (rowIndex >= 0) currentRun.Rows.RemoveAt(rowIndex);
            if (pick is not null) Picture.NoteClaudePick(currentRun.ClipId, pick);
            if (inverse is not null) currentRun.Inverses[operation.Id] = inverse;
            currentRun.Plan = plan;
            var hookIndex = currentRun.Rows.FindIndex(item => item.Change == MakeItChange.Hook);
            currentRun.Rows.Insert(hookIndex < 0 ? currentRun.Rows.Count : hookIndex, row);
            return true;
        };
        if (isCurrent) look.UpdateReview(true);
    }

    private static bool Cancelled(Exception exception) =>
        exception is OperationCanceledException || exception is LlmException { Error.Kind: LlmErrorKind.Cancelled };

    private void Fail(MakeItRun run, string message) { run.Phase = MakeItPhase.Failed; run.Failure = message; run.Line(message); MakeItNotify(); }

    /// <summary>Progress lines from the planner, on each clip's run.</summary>
    private IProgress<ClipAutopilotProgress> Progress(IReadOnlyList<MakeItRun> runs) => new InlineProgress<ClipAutopilotProgress>(progress =>
    {
        switch (progress)
        {
            case ClipAutopilotProgress.SkillNotice notice:
                runs[0].Notices.Merge(notice.Notice.Name, notice.Notice.Text);
                break;
            case ClipAutopilotProgress.PickingMoments: runs[0].Line("Finding the best moments…"); break;
            case ClipAutopilotProgress.Picked picked: runs[0].Line($"Picked {picked.Moments.Count} {(picked.Moments.Count == 1 ? "moment" : "moments")}…"); break;
            case ClipAutopilotProgress.Planning planning when planning.Clip < runs.Count:
                runs[planning.Clip].Line(planning.Of > 1 ? $"Reading clip {planning.Clip + 1} of {planning.Of}…" : "Reading the clip…"); break;
            case ClipAutopilotProgress.WaitingForRateLimit waiting when waiting.Clip < runs.Count:
                runs[waiting.Clip].Line($"Waiting for Claude (rate limited) · retrying in {waiting.RetryInSeconds} s"); break;
            case ClipAutopilotProgress.Planned planned when planned.Clip < runs.Count:
                runs[planned.Clip].Line(planned.Of > 1 ? $"Planned clip {planned.Clip + 1} of {planned.Of}." : "Planned."); break;
            case ClipAutopilotProgress.Failed failed when failed.Clip < runs.Count:
                runs[failed.Clip].Line(failed.Of > 1 ? $"Clip {failed.Clip + 1} of {failed.Of} couldn't be planned." : "The clip couldn't be planned."); break;
        }
        MakeItNotify();
    });

    /// <summary>Calls back on the caller's thread, unlike <see cref="Progress{T}"/>, so lines land in order.</summary>
    private sealed class InlineProgress<T>(Action<T> report) : IProgress<T>
    {
        public void Report(T value) => report(value);
    }

    /// <summary>Stop: the run ends at its next safe point and keeps what it applied.</summary>
    public void StopMakeIt()
    {
        var running = MakeIt.Running;
        if (running.Count == 0) return;
        foreach (var run in running) { run.Cancelled = true; run.Line("Stopping after this step…"); run.Cancellation.Cancel(); }
        MakeIt.Budget?.Decline();
        MakeItNotify();
    }

    // MARK: The run

    private async Task PerformAsync(MakeItRun run, MakeItServices services)
    {
        try
        {
            run.Line("Reading the clip…");
            MakeItNotify();
            if (MakeItRequest(run.ClipId) is not { } request) { Fail(run, "This clip has no words to plan."); return; }
            ClipAutopilotSeries series;
            try { series = await services.Plan(request, Progress([run]), MakeItFrameSource([run.ClipId]), run.Cancellation.Token); }
            catch (Exception exception) when (Cancelled(exception)) { run.Phase = MakeItPhase.Stopped; return; }
            catch (Exception exception) when (exception is not OutOfMemoryException)
            {
                var message = UiError.Message(exception, "Make it postable");
                Fail(run, message.Length == 0 ? "Claude couldn't plan this clip. Nothing was changed." : message);
                return;
            }
            if (series.Plans.FirstOrDefault() is not { } plan) { Fail(run, "Claude found nothing to keep in this clip. Nothing was changed."); return; }
            await FinishAsync(run, plan, services);
        }
        finally
        {
            EndUndoGroup();
            if (run.Running) run.Phase = MakeItPhase.Stopped;
            MakeItNotify();
        }
    }

    /// <summary>Applies a checked plan as the run's step, inside the undo group the caller opened.</summary>
    private async Task FinishAsync(MakeItRun run, ClipAutopilotPlan plan, MakeItServices services, bool series = false)
    {
        plan = MakeItMusicPlan(plan, run.SeriesMusic);
        run.Plan = plan;
        MakeIt.Record(plan.Score, plan.Verdict, run.ClipId);
        if (MakeItStopped(run)) { run.Phase = MakeItPhase.Stopped; return; }
        run.Phase = MakeItPhase.Applying;
        if (undoGroup is { } group) group.OwnsEdits = true;
        MakeItNotify();
        await ApplyPlanAsync(plan, run, services, series);
        if (run.Phase != MakeItPhase.Applying) return;
        var stopped = MakeItStopped(run);
        run.Phase = stopped ? MakeItPhase.Stopped : MakeItPhase.Ready;
        run.Line(stopped ? "Stopped. What was done is kept." : "Ready to post.");
        Announcement?.Invoke(this, stopped ? "Stopped. What was done is kept." : $"Ready to post. Score {plan.Score} of 10.");
        MakeItNotify();
    }

    /// <summary>Stop was pressed, or an undo landed while the run held its step: the run ends at its next safe point.</summary>
    private bool MakeItStopped(MakeItRun run)
    {
        if (undoGroup?.Interrupted == true) run.Cancelled = true;
        return run.Cancelled;
    }

    /// <summary>The planner's request for one clip: its span, the project's edits, the style's captions, note and tone.</summary>
    public ClipAutopilotRequest? MakeItRequest(string clipId)
    {
        if (project.Transcript is not { } transcript || ClipSpan(clipId) is not { } span ||
            state?.Clips.FirstOrDefault(clip => clip.Id == clipId) is not { } clip) return null;
        return new(transcript, project.Edits with { ActiveClipId = clipId }, new ClipAutopilotMode.Clip(new(span.First, span.Last)))
        {
            CaptionPreference = MakeItStyle.CaptionPreference, Note = MakeItNoteText(), Tone = MakeItPlannerTone(),
            Notes = new RecordingNotes.RequestContext(project),
            FootageSources = project.Media.AdditionalSources ?? [], MusicTracks = MakeItMusicTracks(), VoiceSegments = project.VoiceLab.Segments,
            SelectedParts = MakeItParts(clip, transcript.Words),
            SelectedKind = clip.Kind == StoryClipKind.Showreel ? "showreel" : clip.Kind == StoryClipKind.Story ? "story" : null,
            PostSkill = ClipsAutopilot.PostSkill
        };
    }

    private static IReadOnlyList<ClipProposal.Part>? MakeItParts(ClipRange clip, IReadOnlyList<TimedWord> words) =>
        clip.Parts is null ? null : clip.PlayPartIndices(words)?.Select(part => new ClipProposal.Part(part.Start, part.End)).ToArray();

    private IReadOnlyDictionary<string, string> MakeItMusicTracks() => MakeItStyle.Music
        ? project.Music.Where(track => MakeItSeriesMusic.HasFile(track, Music.Services?.DataRoot)).ToDictionary(track => track.Id, track => track.Title)
        : new Dictionary<string, string>();

    private ProjectMusic? AvailableMakeItTrack(string id, MakeItSeriesMusic? series)
    {
        var track = series?.SavedTracks.GetValueOrDefault(id) ?? project.Music.FirstOrDefault(entry => entry.Id == id);
        return track is not null && MakeItSeriesMusic.HasFile(track, Music.Services?.DataRoot) ? track : null;
    }

    private ClipAutopilotPlan MakeItMusicPlan(ClipAutopilotPlan plan, MakeItSeriesMusic? series) =>
        plan.SavedMusicTrackId is { } id && AvailableMakeItTrack(id, series) is null ? plan with { SavedMusicTrackId = null } : plan;

    /// <summary>The planner's tone (ai.md §16.3): the style's. Auto offers the catalogue tones; a tone this PC does not know plans as Auto.</summary>
    public ClipAutopilotTone? MakeItPlannerTone()
    {
        var wanted = MakeIt.ToneOverride ?? MakeItStyle.Tone;
        MakeIt.ToneOverride = null;
        if (ToneCatalog is not { } catalog) return null;
        return wanted switch
        {
            "as-said" => new ClipAutopilotTone.AsSaid(),
            null => new ClipAutopilotTone.Auto(catalog.Tones),
            var id => catalog.Find(id, SavedTones) is { } tone ? new ClipAutopilotTone.Fixed(tone) : new ClipAutopilotTone.Auto(catalog.Tones)
        };
    }

    /// <summary>The note to Claude: the style's length and rewording, then a question's other answer (sent once).</summary>
    private string? MakeItNoteText()
    {
        var parts = new[] { MakeItStyle.PlannerNote, makeItNote }.OfType<string>().ToArray();
        makeItNote = null;
        if (parts.Length == 0) return null;
        var text = string.Join(" ", parts);
        return text.Length > 600 ? text[..600] : text;
    }

    /// <summary>Applies a plan: cuts, corrections, captions, look, speed, hook and post text in one change; then each rewrite in the
    /// creator's voice; then the music. Zooms are notes: Windows renders none yet. Every step stops early once the run is cancelled.</summary>
    private async Task ApplyPlanAsync(ClipAutopilotPlan plan, MakeItRun run, MakeItServices services, bool series)
    {
        IReadOnlyList<ClipAutopilotOperation> operations;
        try
        {
            if (services.SharedRoot is not { } root) throw new VoxClipException(VoxClipErrorCode.SharedResourcesMissing, "fonts");
            operations = ClipAutopilotMapping.Operations(plan, run.ClipId, project, ClipAutopilotFonts.Load(root), AskClaudePrompt.Load(root).Stickers);
        }
        catch (Exception exception) when (exception is VoxClipException or VoiceLabException or HarnessException)
        {
            Fail(run, "This plan no longer fits the clip. Nothing was changed.");
            return;
        }
        var style = MakeItStyle;
        List<MakeItRow> rows = [];
        var cuts = operations.Count(operation => operation.Decision is ClipAutopilotDecision.Cut or ClipAutopilotDecision.PauseCut);
        if (cuts > 0)
        {
            var fillers = plan.Cuts.All(cut => cut.Kind == ClipAutopilotCutKind.Filler) && operations.All(operation => operation.Decision != ClipAutopilotDecision.PauseCut);
            run.Line(fillers ? $"Cutting {cuts} {(cuts == 1 ? "filler" : "fillers")}…" : $"Making {cuts} {(cuts == 1 ? "cut" : "cuts")}…");
            MakeItNotify();
        }
        // The edits the editor applies itself, in one change. The hook's card is timed on the clip they leave; its row goes last.
        var next = project;
        MakeItRow? hookRow = null;
        foreach (var operation in operations)
        {
            if (operation.Decision == ClipAutopilotDecision.Look && undoGroup?.DeferredLook is { } look)
            {
                look.Operation = operation;
                continue;
            }
            MakeItRow? row;
            MakeItInverse? inverse;
            try { (inverse, row) = MakeItStep(operation, plan, run, ref next, style, showOriginalLook: series); }
            catch (Exception exception) when (exception is VoxClipException or VoiceLabException or HarnessException) { continue; }
            if (inverse is not null) run.Inverses[operation.Id] = inverse;
            if (operation.Decision == ClipAutopilotDecision.Hook) hookRow = row;
            else if (row is not null) rows.Add(row);
        }
        if (plan.ListenThrough is { } verdict)
            next = next with { Edits = next.Edits with { Clips = next.Edits.Clips.Select(clip =>
                clip.Id == run.ClipId ? clip with { ListenThrough = verdict } : clip).ToArray() } };
        ReplaceProject(next, "Make it postable");
        // What Claude and this PC saw in the picture (ADR-R48): the opening, the face-follow crop, blurs and the cover, in the run's step.
        var pictureRows = MakeItStopped(run) ? [] : await MakeItPictureRowsAsync(plan, run);
        run.PostText = project.Share.Captions.GetValueOrDefault(run.ClipId) ?? "";
        run.Hook = ClipHookTitle.Text(plan.Hook) ?? "";
        run.Seconds = MakeItRenderedSeconds(run.ClipId);
        MakeItNotify();
        if (services.Assets is { } assets)
        {
            foreach (var operation in operations)
            {
                if (MakeItStopped(run)) break;
                if (operation.Action is ClipAutopilotAction.Asset asset)
                    rows.Add(await MakeItAssetAsync(operation, asset, assets, run));
            }
        }
        // Rewrites, in the creator's voice, each through Rewrite's own takes.
        var rewrites = operations.Where(operation => operation.Decision == ClipAutopilotDecision.Rewrite).ToArray();
        if (rewrites.Length > 0 && !MakeItStopped(run))
        {
            run.Line($"Voicing {rewrites.Length} {(rewrites.Length == 1 ? "fix" : "fixes")}…");
            MakeItNotify();
            foreach (var operation in rewrites)
            {
                if (MakeItStopped(run)) break;
                if (operation.Action is not ClipAutopilotAction.Rewrite rewrite) continue;
                rows.Add(await VoiceStepAsync(operation, rewrite, run, services, style.Rewrites));
                MakeItNotify();
            }
        }
        // "Picking music…": the plan's mood in the Music section, the first free track, or a generated one within the cap (design §6.7 step 4).
        var pick = (operations.FirstOrDefault(operation => operation.Action is ClipAutopilotAction.Music)?.Action as ClipAutopilotAction.Music)?.Cue.Picked;
        if ((style.Music || plan.Kind == "showreel") && !MakeItStopped(run) &&
            (pick is not null || (plan.Kind == "showreel" && plan.SavedMusicTrackId is null)))
        {
            run.Line("Picking music…");
            MakeItNotify();
            rows.Add(await MusicStepAsync(pick, run));
            MakeItNotify();
        }
        if (hookRow is not null) rows.Add(hookRow);
        for (var index = 0; index < plan.Questions.Count; index++)
        {
            var question = plan.Questions[index];
            rows.Add(new("question-" + index.ToString(CultureInfo.InvariantCulture), question.Text)
            {
                Kind = MakeItRowKind.Question, Detail = $"Claude chose “{question.Answer}”", Change = MakeItChange.Question, Question = index,
                Options = question.Options.Where(option => option != question.Answer).ToArray()
            });
        }
        rows.InsertRange(0, pictureRows);
        if (MakeItToneRow(plan, run, rows) is { } toneRow) rows.Insert(0, toneRow);
        run.Rows.Clear();
        run.Rows.AddRange(rows);
        run.Seconds = MakeItRenderedSeconds(run.ClipId);
    }

    /// <summary>One pure operation applied to <paramref name="next"/>, with how to take it back and its review row; nothing for the
    /// operations a later step owns (rewrites, music).</summary>
    private (MakeItInverse? Inverse, MakeItRow? Row) MakeItStep(ClipAutopilotOperation operation, ClipAutopilotPlan plan, MakeItRun run, ref Project next,
        MakeItStyle style, bool showOriginalLook = false, Action<PictureClaudePick>? recordLookPick = null)
    {
        var clipId = run.ClipId;
        var words = next.Transcript?.Words ?? [];
        double? Start(IEnumerable<string> ids) => ids.Select(id => words.FirstOrDefault(word => word.Id == id)?.Start).OfType<double>().DefaultIfEmpty(double.NaN).Min() is var start && double.IsFinite(start) ? start : null;
        switch (operation.Action)
        {
            case ClipAutopilotAction.Edit { Operation: var edit }:
            {
                var before = next;
                var beforeState = EditingEngine.FromProject(before) ?? throw new VoiceLabException(VoiceLabErrorKind.InvalidInput);
                var afterState = reduce(beforeState, edit);
                if (afterState == beforeState) return (null, null);
                next = EditingEngine.ApplyToProject(before, afterState);
                switch (edit)
                {
                    case EditOperation.Correct correct:
                    {
                        var original = words.FirstOrDefault(word => word.Id == correct.Id);
                        var previous = beforeState.Corrections.GetValueOrDefault(correct.Id) ?? original?.Text ?? "";
                        return (new MakeItInverse.Edits([new EditOperation.Correct(correct.Id, previous)]),
                            new(operation.Id, $"Corrected “{previous}” → “{correct.Text}”") { Detail = operation.Reason, Play = original is null ? null : Math.Max(0, original.Start - 1), Undoable = true });
                    }
                    case EditOperation.SetWordCuts cut:
                    {
                        var added = cut.Ids.Where(id => !beforeState.CutWordIds.Contains(id)).ToArray();
                        var text = string.Join(" ", added.Select(id => words.FirstOrDefault(word => word.Id == id)).OfType<TimedWord>()
                            .Select(word => beforeState.Corrections.GetValueOrDefault(word.Id) ?? word.Text));
                        return (new MakeItInverse.Edits([new EditOperation.SetWordCuts(added, false)]),
                            new(operation.Id, $"Cut “{text}”") { Detail = operation.Reason, Play = Start(added) is { } start ? Math.Max(0, start - 1.5) : null, Undoable = true });
                    }
                    case EditOperation.SetPauseCuts pause:
                    {
                        var found = beforeState.Pauses.FirstOrDefault(item => pause.Ids.Contains(item.Id));
                        return (new MakeItInverse.Edits([new EditOperation.SetPauseCuts(pause.Ids, false)]),
                            new(operation.Id, "Tightened a pause") { Detail = operation.Reason, Play = found is null ? null : Math.Max(0, found.Start - 1.5), Undoable = true });
                    }
                    case EditOperation.UpdateClip update when beforeState.Clips.FirstOrDefault(clip => clip.Id == update.Id) is { } old:
                    {
                        var lower = beforeState.Transcript.Words.ToList().FindIndex(word => word.Id == old.StartWordId);
                        var upper = beforeState.Transcript.Words.ToList().FindIndex(word => word.Id == old.EndWordId);
                        if (lower < 0 || upper < lower) return (null, null);
                        var seconds = ClipAutopilotMapping.EditedSeconds(plan, afterState with { ActiveClipId = update.Id });
                        return (new MakeItInverse.Edits([new EditOperation.UpdateClip(update.Id, lower, upper)]),
                            new(operation.Id, "Tightened the clip to " + Duration(seconds)) { Play = words.ElementAtOrDefault(plan.StartWord)?.Start, Undoable = true });
                    }
                    case EditOperation.RenameClip rename:
                    {
                        var old = beforeState.Clips.FirstOrDefault(clip => clip.Id == rename.Id)?.Title;
                        return (new MakeItInverse.Edits([new EditOperation.RenameClip(rename.Id, old)]),
                            new(operation.Id, $"Claude chose the title “{rename.Title}”") { Kind = MakeItRowKind.Choice, Undoable = true, Change = MakeItChange.Rename });
                    }
                    case EditOperation.SetClipParts parts when beforeState.Clips.FirstOrDefault(clip => clip.Id == parts.Id) is { } original:
                        return (new MakeItInverse.Edits([new EditOperation.SetClipParts(parts.Id, original.PlayParts)]),
                            new(operation.Id, "Updated the clip parts") { Play = ClipPlay(parts.Id, next), Undoable = true });
                    case EditOperation.SetClipPacingPauseCuts pacing:
                        var previousPacing = beforeState.Clips.FirstOrDefault(clip => clip.Id == pacing.Id)?.PacingPauseCuts;
                        var changes = (previousPacing?.Keys ?? []).Union(pacing.Cuts?.Keys ?? [], StringComparer.Ordinal)
                            .Select(key => (Key: key, Before: previousPacing?.TryGetValue(key, out var before) == true ? before : (bool?)null,
                                After: pacing.Cuts?.TryGetValue(key, out var after) == true ? after : (bool?)null))
                            .Where(change => change.Before != change.After)
                            .ToDictionary(change => change.Key, change => (change.Before, change.After), StringComparer.Ordinal);
                        return (new MakeItInverse.Edits([new EditOperation.RestoreClipPacingPauseCuts(pacing.Id, changes)]),
                            new(operation.Id, "Tightened pauses in the clip") { Undoable = true });
                    case EditOperation.AddClip add:
                        return (new MakeItInverse.Edits([new EditOperation.RemoveClip(add.Clip.Id)]), new(operation.Id, "Added the clip") { Undoable = true });
                    default:
                        return (null, null);
                }
            }
            case ClipAutopilotAction.Captions captions:
            {
                // Captions Off in the clip style: the project's captions stay as they are. Otherwise the look (style and overrides)
                // is this clip's own pick, so every clip of a series exports in its own style (design §6.6, Mac recordingLook); the
                // creator's own pick for the clip, or a style fixed to another one, stays.
                if (!style.Captions) return (null, null);
                var previous = next.Captions;
                var previousPick = next.ClipStyle?.CaptionPicks.GetValueOrDefault(clipId);
                if (ClipCaptionStyles.RecordingLook(next, clipId, captions.Settings, operation.Reason) is not { } recorded) return (null, null);
                next = recorded;
                var name = CaptionStyleName(captions.Settings.StyleId);
                var casing = plan.CaptionChoice.TextCase switch { ClipAutopilotCaptionCase.Upper => "UPPER", ClipAutopilotCaptionCase.Lower => "lower", _ => "as said" };
                var font = captions.PendingFont is { } pending ? $" · {pending.Family} {pending.Weight} once bundled" : "";
                return (new MakeItInverse.Captions(previous, clipId, previousPick), new(operation.Id, $"Claude chose {name} captions, {casing}, {plan.CaptionChoice.WordsPerCaption} per line{font}")
                { Kind = MakeItRowKind.Choice, Undoable = true, Change = MakeItChange.Captions });
            }
            case ClipAutopilotAction.Motion motion:
            {
                var cue = motion.Cue;
                if (ClipAutopilotMapping.AddingMotionCue(cue, next) is not { } withCue) return (null, null);
                next = withCue;
                var scale = cue.Keyframes.Max(frame => frame.Scale).ToString("0.00", CultureInfo.InvariantCulture);
                var label = motion.Direction switch
                {
                    ClipAutopilotZoomDirection.ZoomIn => $"Zoom in to {scale}×",
                    ClipAutopilotZoomDirection.ZoomOut => $"Zoom out from {scale}×",
                    _ => $"Zoom to {scale}×"
                };
                return (new MakeItInverse.Motion(cue.Id, null),
                    new(operation.Id, label) { Detail = operation.Reason, Play = Math.Max(0, cue.SourceStart - 1), Undoable = true });
            }
            case ClipAutopilotAction.ShareText share:
            {
                var previous = next.Share.Captions.GetValueOrDefault(share.ClipId);
                next = next with { Share = new(new Dictionary<string, string>(next.Share.Captions) { [share.ClipId] = share.Text }) };
                return (new MakeItInverse.Share(share.ClipId, previous), null);
            }
            case ClipAutopilotAction.Look look:
            {
                // The clip's look from the looks file at Claude's amount, with the Fix measured on the clip's sheet frames when Claude
                // asked for it (looks spec §9.6), set by the clip controls' own rule in this same step.
                if (MakeIt.Services?.Looks is not { } looks || looks.Look(look.Choice.Id) is not { } preset
                    || ClipControlsProject.Controls(look.ClipId, next) is not { } before) return (null, null);
                var unavailable = plan.LookWasUnavailable;
                var fix = plan.ClipLookChoice.Fix && run.Frames is { } frames ? FrameLightSampling.Fix(frames.Sent.Frames, looks.Measure) : null;
                var changed = ClipControlsProject.SettingLookPreset(preset.Id, look.Choice.Amount, fix, look.ClipId, next, looks);
                if (ClipControlsProject.Controls(look.ClipId, changed) is not { } after) return (null, null);
                // Picture shows Claude's pick and its alternatives for the session, and keeps Use it after a hand change.
                if (!unavailable)
                {
                    var pick = new PictureClaudePick(preset.Id, look.Choice.Amount, look.Choice.Reason, plan.ClipLookChoice.Alternatives, fix);
                    if (recordLookPick is null) Picture.NoteClaudePick(look.ClipId, pick);
                    else recordLookPick(pick);
                }
                var applied = ClipColorState.Of(after) != ClipColorState.Of(before);
                if (!applied && !unavailable && !showOriginalLook && preset.Id == ClipLook.Original.Name()) return (null, null);
                next = changed;
                var fixLine = fix is { } measured && measured.Summary() is { Length: > 0 } summary ? "Fix: " + summary : null;
                return (applied ? new MakeItInverse.Look(look.ClipId, ClipColorState.Of(before)) : null,
                    new(operation.Id, unavailable ? "Claude's look wasn't available; kept as filmed" : "Claude chose " + MakeItController.LookName(preset, look.Choice.Amount))
                    {
                        Kind = MakeItRowKind.Choice, Detail = string.Join(" · ", new[] { look.Choice.Reason, fixLine }.Where(text => !string.IsNullOrEmpty(text))),
                        Play = ClipPlay(look.ClipId, next), Undoable = applied, Change = MakeItChange.Look,
                        Options = MakeItController.LookOptions(after, plan.ClipLookChoice.Alternatives, looks, MakeIt.Services.PictureTab),
                    });
            }
            case ClipAutopilotAction.Speed speed:
            {
                // The whole clip's speed, pitch kept (design §6.9), normalised as the clip controls are.
                var previous = ClipControlsProject.Controls(speed.ClipId, next)?.Speed ?? 1;
                var changed = ClipControlsProject.SettingSpeed(speed.Choice.Rate, speed.ClipId, next);
                var rate = ClipControlsProject.Controls(speed.ClipId, changed)?.Speed ?? 1;
                if (rate == 1 && previous == 1) return (null, null);
                next = changed;
                var applied = previous != rate;
                return (applied ? new MakeItInverse.Speed(speed.ClipId, previous) : null,
                    new(operation.Id, $"Claude chose {MakeItController.SpeedLabel(rate)} speed")
                    { Kind = MakeItRowKind.Choice, Detail = speed.Choice.Reason, Play = ClipPlay(speed.ClipId, next), Undoable = applied, Change = MakeItChange.Speed, Options = MakeItController.SpeedOptions(rate) });
            }
            case ClipAutopilotAction.Hook hook:
            {
                // The hook as the clip's title card over its first ~2 s (design §6.7), replacing a card an earlier run made.
                var previous = ClipHookTitle.Existing(hook.ClipId, next);
                if (ClipHookTitle.Effect(hook.Text, hook.ClipId, next) is not { } card) return (null, null);
                next = ClipEffects.Adding([card], next);
                var text = card.TryGetProperty("text", out var value) ? value.GetString() ?? hook.Text : hook.Text;
                return (new MakeItInverse.Effect(card.GetProperty("id").GetString()!, previous),
                    new(operation.Id, MakeItController.HookRowText(text, "Claude")) { Kind = MakeItRowKind.Choice, Detail = MakeItController.HookDetail, Play = ClipPlay(hook.ClipId, next), Undoable = true, Change = MakeItChange.Hook });
            }
            case ClipAutopilotAction.Effect { Value: var value }:
            {
                var overlay = ClipEffect.Parse(value);
                System.Text.Json.JsonElement? previous = next.ClipEffects.FirstOrDefault(item => item.GetProperty("id").GetString() == overlay.Id);
                if (previous?.ValueKind == System.Text.Json.JsonValueKind.Undefined) previous = null;
                next = ClipEffects.Adding([value], next);
                var name = overlay.Kind switch { "title" => "Motion title", "motionTemplate" => "Motion template", "lowerThird" => "Lower third", "colourLook" => "Colour look", "speedForPart" => "Speed for this beat", _ => "Emoji pop" };
                var text = overlay.Text ?? overlay.Look ?? (overlay.Rate is { } rate ? $"{rate:0.##}×" : null);
                return (new MakeItInverse.Effect(overlay.Id, previous), new(operation.Id, text is null ? name : $"{name}: {text}")
                    { Detail = operation.Reason, Play = Math.Max(0, overlay.Start - 0.5), Undoable = true });
            }
            case ClipAutopilotAction.Footage { Entry: var entry }:
            {
                var previous = next.Media.Footage?.FirstOrDefault(item => item.Id == entry.Id);
                var (changed, pending) = ClipAutopilotMapping.Apply([operation], next);
                if (pending.Count != 0 || changed == next) return (null, null);
                next = changed;
                var name = entry.Kind switch { "bRoll" => "Added B-roll", "screenshot" => "Added a screenshot", _ => "Added a video stack" };
                return (new MakeItInverse.Footage(entry.Id, previous), new(operation.Id, name) { Detail = operation.Reason, Play = entry.Start, Undoable = true });
            }
            case ClipAutopilotAction.SavedMusic saved when style.Music || plan.Kind == "showreel":
            {
                var previous = Core.Domain.Music.MusicProject.Entry(saved.ClipId, next);
                if (AvailableMakeItTrack(saved.TrackId, run.SeriesMusic) is not { } track) return (null, null);
                if (track.ClipId != saved.ClipId || plan.Kind != "stretch")
                {
                    track = track with { Segments = null };
                    operation = operation with { Action = saved with { Shape = saved.Shape?.WholeBed } };
                }
                var (changed, pending) = ClipAutopilotMapping.Apply([operation], next, savedTracks: [track]);
                if (pending.Count != 0 || changed == next || Core.Domain.Music.MusicProject.Entry(saved.ClipId, changed) is not { } entry) return (null, null);
                next = changed;
                return (new MakeItInverse.ReusedMusic(entry, previous), new(operation.Id, $"Reused music: {entry.Title}") { Undoable = true });
            }
            default:
                return (null, null);
        }
    }

    /// <summary>The run's music (twin of Mac musicStep): the Music section suggests from the plan's mood on the clip; the first free track
    /// (library or folder) is used, else a generated one when the run's cap covers its price (Claude mode waits at the cap for Continue),
    /// set to the plan's level under the voice. The row has ▶, Undo (the previous track comes back) and Change (opens Music).</summary>
    private async Task<MakeItRow> MusicStepAsync(ClipAutopilotPlan.Music? pick, MakeItRun run)
    {
        var previous = Core.Domain.Music.MusicProject.Entry(run.ClipId, project);
        var row = new MakeItRow("music", pick is null ? "No music added" : $"Claude chose music “{pick.Title}”")
            { Kind = MakeItRowKind.Choice, Detail = pick?.Reason ?? "", Change = MakeItChange.Music };
        var series = run.SeriesMusic;
        var mood = pick is null ? null : MakeItSeriesMusic.Key(pick.Mood);
        var gain = -pick?.UnderVoiceDb;
        var length = series is null ? (double?)null : MakeItRenderedSeconds(run.ClipId);
        var shape = run.Plan?.Kind is "story" or "showreel" ? pick?.TimelineShape?.WholeBed : pick?.TimelineShape;
        MakeItRow Placed(ProjectMusic entry, bool reused) => row with
        {
            Text = reused ? $"Reused music: {entry.Title}" : $"Claude chose music “{entry.Title}”" + (entry.Source == MusicSource.Generated ? " (generated)" : ""),
            Detail = string.Join(" · ", new[] { pick?.Reason, $"{Math.Round(-entry.GainDb).ToString(CultureInfo.InvariantCulture)} dB under your voice" }.Where(part => !string.IsNullOrEmpty(part))),
            Play = ClipPlay(run.ClipId, project), Undoable = true
        };
        if ((series is not null || pick is null) && previous is not null)
            return row with { Kind = MakeItRowKind.Note, Text = $"Kept music “{previous.Title}”" };
        if (mood is not null && series?.Beds.GetValueOrDefault(mood) is { } bed)
        {
            var placement = bed with { ClipId = run.ClipId, GainDb = Math.Round(Math.Clamp(gain ?? bed.GainDb, -40, 0) * 2) / 2 };
            var bedShape = length > bed.Asset.DurationSeconds ? shape?.WholeBed : shape;
            try { placement = bedShape?.Place(placement, project, run.ClipId) ?? placement; }
            catch (Exception exception) when (exception is HarnessException or VoxClipException) { }
            if (!MakeItStopped(run) && SetMusic(placement, run.ClipId, "Add music") && MusicProject.Entry(run.ClipId, project) is { } reused)
            {
                run.Inverses["music"] = new MakeItInverse.Music(run.ClipId, previous);
                return Placed(reused, true);
            }
            return row with { Kind = MakeItRowKind.Note, Detail = "The shared track couldn't be added. Change to try another." };
        }
        var panel = Music;
        if (panel.Services is null)
            return row with { Kind = MakeItRowKind.Note, Text = pick is null ? row.Text : $"Claude suggests music “{pick.Title}”", Detail = "Music has no sources here. Change opens Music." };
        var brief = pick is null ? new MusicBrief("soft instrumental background") : MusicBrief.From(pick);
        await panel.SuggestAsync(brief, run.ClipId);
        var candidate = panel.Candidates.FirstOrDefault(item => item.Source != Core.Domain.Music.MusicSource.Generated);
        if (candidate is null && mood is not null && (series?.CanGenerate(mood) ?? true) &&
            panel.Candidates.FirstOrDefault(item => item.NeedsGeneration) is { Estimate.Usd: { } usd } made && run.Budget is not { PaidAllowed: false })
        {
            if (run.Remaining is { } remaining && usd <= remaining) candidate = made;
            else if (run.Budget is { } budget && !MakeItStopped(run) && await WaitAtCapAsync(run, budget, usd - budget.Remaining) && usd <= budget.Remaining) candidate = made;
        }
        using var spend = !MakeItStopped(run) && candidate is { NeedsGeneration: true, Estimate.Usd: { } price }
            ? run.ReserveSpend(price) : null;
        if (candidate is null || MakeItStopped(run) || (candidate.NeedsGeneration && spend is null))
            return row with { Kind = MakeItRowKind.Note, Text = $"No free track fit “{brief.Mood}”",
                Detail = pick is null ? "The plan had no music cue, so only free tracks were tried. Change to pick one." :
                    panel.Notes.Count > 0 ? panel.Notes[0] + " Change to pick one." : "A generated track would pass this clip's cap. Change to pick one." };
        if (candidate.NeedsGeneration && mood is not null) series?.Attempted.Add(mood);
        await panel.UseAsync(candidate, gain, run.ClipId, shape,
            amount => spend?.Settle(amount), pick?.Mood, length, asset => spend?.AttachAsset(asset));
        if (Core.Domain.Music.MusicProject.Entry(run.ClipId, project) is not { } entry || entry == previous)
        {
            var reason = panel.Failure ?? "";
            panel.DismissFailure();
            return row with { Kind = MakeItRowKind.Note, Detail = (reason.Length == 0 ? "The track couldn't be added." : reason) + " Change to try another." };
        }
        run.Inverses["music"] = new MakeItInverse.Music(run.ClipId, previous);
        if (mood is not null) series?.Remember(entry with { Segments = null }, mood);
        return Placed(entry, false);
    }

    /// <summary>Names each distinct series bed once with the number of clips using it.</summary>
    public string MakeItMusicSummary(IReadOnlyList<string> clipIds)
    {
        var tracks = clipIds.Select(id => MusicProject.Entry(id, project)).OfType<ProjectMusic>().GroupBy(track => track.Asset.Sha256);
        var descriptions = tracks.Select(group => $"“{group.First().Title}” for {group.Count()} {(group.Count() == 1 ? "clip" : "clips")}").ToArray();
        return descriptions.Length == 0 ? "" : "Music: " + string.Join(", ", descriptions);
    }

    /// <summary>The caption style's display name, from the page's library; the id when it isn't known.</summary>
    public Func<string, string?>? CaptionStyleNames { get; set; }
    private string CaptionStyleName(string id) => CaptionStyleNames?.Invoke(id) ?? id;

    /// <summary>▶ on a clip-wide decision: just before the clip starts.</summary>
    private static double? ClipPlay(string clipId, Project snapshot) => ClipControlsProject.SourceSpan(clipId, snapshot) is { } span ? Math.Max(0, span.Start - 0.5) : null;

    /// <summary>The clip's rendered length: its edited length divided by its speed, as the export renders it (design §6.9).</summary>
    public double MakeItRenderedSeconds(string clipId)
    {
        if (Clips.FirstOrDefault(clip => clip.Id == clipId) is not { } row) return 0;
        var speed = ClipControlsProject.Controls(clipId, project)?.Speed ?? 1;
        var effects = ClipEffects.Rendered(project, clipId);
        if (effects.Any(effect => effect.Kind == "speedForPart") && ClipHookTitle.Timeline(project, clipId) is { } timeline)
            return ClipSpeedTiming.ForEffects(speed, timeline.MapTime, effects).Rendered(timeline.Duration);
        return speed > 0 ? row.DurationSeconds / speed : row.DurationSeconds;
    }

    private async Task<MakeItRow> VoiceStepAsync(ClipAutopilotOperation operation, ClipAutopilotAction.Rewrite rewrite, MakeItRun run, MakeItServices services, bool allowed)
    {
        var text = rewrite.Text;
        var play = Words.ElementAtOrDefault(rewrite.Words.Start) is { } word ? Math.Max(0, word.Start - 1) : (double?)null;
        var row = new MakeItRow(operation.Id, $"Rewrote “{text}”") { Detail = operation.Reason, Play = play, Change = MakeItChange.Phrase, Words = (rewrite.Words.Start, rewrite.Words.End), Planned = text };
        if (!allowed) return row with { Kind = MakeItRowKind.Note, Text = $"Claude suggests “{text}”", Detail = "This clip style keeps your words." };
        if (run.Budget is { PaidAllowed: false })
            return row with { Kind = MakeItRowKind.Note, Text = $"Claude suggests “{text}”", Detail = "Spend is $0 per video, so your words stay. Change voices it in Rewrite." };
        if (!services.VoiceAvailable())
            return row with { Kind = MakeItRowKind.Note, Text = $"Claude suggests “{text}”", Detail = "Turn on Voice Lab and make your voice to voice rewrites. Nothing was sent." };
        // The run's owned edits go on while Rewrite applies the take, so it lands in the run's one step.
        var outcome = await VoiceAsync();
        // Claude mode stops at the video's cap and asks for exactly the shortfall; Continue voices it, Stop keeps the words.
        while (outcome.Result is MakeItRewriteResult.OverCap { NextUsd: { } nextUsd } && run.Budget is { } budget && !MakeItStopped(run))
        {
            var shortfall = nextUsd - budget.Remaining;
            if (shortfall <= 0 || !await WaitAtCapAsync(run, budget, shortfall) || MakeItStopped(run)) break;
            outcome = await VoiceAsync();
        }
        switch (outcome.Result)
        {
            case MakeItRewriteResult.Voiced { Segments.Count: 0 }:
                // Only cuts or corrections: applied in the run's step, which Undo all takes back.
                return row with { Detail = "Your words changed without new audio." };
            case MakeItRewriteResult.Voiced voiced:
                run.Inverses[operation.Id] = new MakeItInverse.Voice(voiced.Segments);
                return row with { Undoable = true, Text = $"Voiced “{text}” in your voice", Detail = outcome.KeptAsRecorded > 0
                    ? (outcome.KeptAsRecorded == 1 ? "1 phrase kept as recorded" : $"{outcome.KeptAsRecorded} phrases kept as recorded") + ": it doesn't sound like your voice there."
                    : outcome.JoinNotes.Count > 0 ? "Join may sound slightly louder · ▶" : row.Detail };
            case MakeItRewriteResult.OverCap over:
                var price = over.NextUsd is { } usd ? MakeItController.Dollars(usd) : "price unknown";
                return row with { Kind = MakeItRowKind.Note, Text = $"Kept your words for “{text}”",
                    Detail = $"The next take ({price}) would pass this {(run.Budget is null ? "click" : "video")}'s cap. Your paid takes stay in Rewrite." };
            case MakeItRewriteResult.NeedsYou needs:
                return row with { Kind = MakeItRowKind.Note, Text = $"“{text}” needs you", Detail = needs.Reason };
            case MakeItRewriteResult.Unavailable unavailable:
                return row with { Kind = MakeItRowKind.Note, Text = $"Claude suggests “{text}”", Detail = unavailable.Reason };
            case MakeItRewriteResult.KeptAsRecorded kept:
                return row with { Kind = MakeItRowKind.Note, Text = $"Kept your words for “{text}”", Detail = kept.Reason };
            default:
                return row;
        }

        async Task<MakeItRewriteOutcome> VoiceAsync()
        {
            var allowance = run.Remaining;
            using var spend = run.ChatApproved ? null : run.ReserveSpend(allowance ?? 0);
            if (!run.ChatApproved && spend is null) return new(new MakeItRewriteResult.OverCap(allowance));
            MakeItRewriteOutcome result;
            var observed = 0m;
            void Save(string? assetId, decimal amount)
            {
                if (amount == 0)
                {
                    if (observed > 0 && assetId is not null) run.AttachPurchasedAsset(assetId);
                    return;
                }
                observed += amount;
                if (spend is null) run.Charge(amount, assetId);
                else spend.Capture(amount, assetId);
                run.VoiceSpent += amount;
            }
            var request = new MakeItRewriteRequest(rewrite.Words.Start, rewrite.Words.End, text, run.ClipId, allowance)
                { PurchaseSaved = Save };
            try { result = await services.Voice(request, run.Cancellation.Token); }
            catch (Exception exception) when (Cancelled(exception)) { result = new(new MakeItRewriteResult.NeedsYou("Stopped before this fix was voiced.")); }
            // With live charges every accepted request reports itself, so none means nothing was charged; the
            // driver's estimate is only a fallback when charges aren't reported.
            if (observed == 0 && !run.ChatApproved)
                Save((result.Result as MakeItRewriteResult.Voiced)?.Segments.FirstOrDefault(), result.Spent);
            return result;
        }
    }

    /// <summary>Claude mode at the cap: the run waits for Continue (exactly the shortfall) or Stop. The creator's edits meanwhile
    /// are their own undo steps, not the run's.</summary>
    private async Task<bool> WaitAtCapAsync(MakeItRun run, MakeItBudget budget, decimal shortfall)
    {
        if (!budget.PaidAllowed || shortfall <= 0) return false;
        run.Line($"Needs about {MakeItController.Dollars(shortfall)} more…");
        MakeItNotify();
        var group = undoGroup;
        var owned = group?.OwnsEdits;
        if (group is not null) group.OwnsEdits = false;
        var approved = await budget.AskAsync(shortfall);
        if (group is not null && owned is { } value) group.OwnsEdits = value;
        MakeItNotify();
        return approved;
    }

    // MARK: The review's actions

    /// <summary>▶: jumps to the decision and plays.</summary>
    public void MakeItPlay(MakeItRow row)
    {
        if (RecordingTransportHold is null && row.Play is { } time) MakeItPlayRequested?.Invoke(this, time);
    }

    /// <summary>Undo on one row: takes back that decision only, as its own undo step.</summary>
    public bool MakeItUndo(string rowId, MakeItRun run)
    {
        if (rowId == ToneRowId) return MakeItRemoveTone(run, chose: false);
        var index = run.Rows.FindIndex(row => row.Id == rowId);
        if (run.Running || index < 0 || run.Rows[index].Undone || !run.Inverses.TryGetValue(rowId, out var inverse)) return false;
        var opened = undoGroup is null;
        if (opened) BeginUndoGroup("Undo " + run.Rows[index].Text);
        try { if (!UndoInverse(inverse)) return false; }
        finally { if (opened) EndUndoGroup(); }
        run.Rows[index] = run.Rows[index] with { Undone = true };
        run.Inverses.Remove(rowId);
        run.Seconds = MakeItRenderedSeconds(run.ClipId);
        if (rowId == "hook") run.Hook = "";
        Announcement?.Invoke(this, "Undone.");
        MakeItNotify();
        return true;
    }

    /// <summary>Undo all: every decision still applied, taken back as one undo step, the post text included.</summary>
    public void MakeItUndoAll(MakeItRun run)
    {
        if (run.Running) return;
        BeginUndoGroup("Undo Make it postable");
        try { TakeBackMakeIt(run); }
        finally { EndUndoGroup(); }
        MakeIt.Forget(run.ClipId);
        Announcement?.Invoke(this, "Make it postable undone.");
        MakeItNotify();
    }

    /// <summary>Takes back every decision of <paramref name="run"/> still applied, inside the caller's undo group.</summary>
    internal void TakeBackMakeIt(MakeItRun run)
    {
        foreach (var row in run.Rows.Where(row => !row.Undone && run.Inverses.ContainsKey(row.Id)).Reverse().ToArray()) MakeItUndo(row.Id, run);
        // Inverses without a row (the post text) go too.
        foreach (var (id, inverse) in run.Inverses.ToArray()) { UndoInverse(inverse); run.Inverses.Remove(id); }
    }

    private bool UndoInverse(MakeItInverse inverse)
    {
        try
        {
            switch (inverse)
            {
                case MakeItInverse.Edits edits: return ApplyBatch(edits.Operations);
                case MakeItInverse.Captions captions:
                {
                    var restored = project with { Captions = captions.Previous };
                    restored = ClipCaptionStyles.Restoring(restored, captions.ClipId, captions.PreviousPick);
                    return ReplaceProject(restored, "Undo captions");
                }
                case MakeItInverse.Share share:
                {
                    // Post texts sit outside undo history on Windows (SetShareCaption): restore it directly.
                    var texts = new Dictionary<string, string>(project.Share.Captions);
                    if (share.Previous is { } previous) texts[share.ClipId] = previous; else texts.Remove(share.ClipId);
                    project = project with { Share = new(texts), ModifiedAt = now() };
                    Chat?.UpdateProject();
                    SaveRequested?.Invoke(this, EventArgs.Empty);
                    return true;
                }
                case MakeItInverse.Voice voice:
                    var any = false;
                    foreach (var id in voice.Segments) any |= ApplyVoiceLab(new VoiceLabEditCommand.SetEnabled(id, false));
                    return any;
                case MakeItInverse.Look look:
                    return ReplaceProject(look.Previous.SettingOn(look.ClipId, project), "Undo look") || true;
                case MakeItInverse.Speed speed:
                    return ReplaceProject(ClipControlsProject.SettingSpeed(speed.Previous, speed.ClipId, project), "Undo speed") || true;
                case MakeItInverse.Effect effect:
                {
                    var next = effect.Previous is { } previous ? ClipEffects.Adding([previous], project)
                        : project with { ClipEffects = project.ClipEffects.Where(item => item.GetProperty("id").GetString() != effect.Id).ToArray() };
                    ReplaceProject(next, "Undo hook");
                    return true;
                }
                case MakeItInverse.Music music:
                    return SetMusic(music.Previous, music.ClipId, "Undo music") || true;
                case MakeItInverse.ReusedMusic music:
                    if (Core.Domain.Music.MusicProject.Entry(music.Added.ClipId, project) != music.Added) return true;
                    return SetMusic(music.Previous, music.Added.ClipId, "Undo music") || true;
                case MakeItInverse.Footage footage:
                {
                    var kept = (project.Media.Footage ?? []).Where(item => item.Id != footage.Id)
                        .Concat(footage.Previous is { } previous ? [previous] : []).ToArray();
                    return ReplaceProject(project with { Media = project.Media with { Footage = kept } }, "Undo companion footage") || true;
                }
                case MakeItInverse.Motion motion:
                {
                    var kept = project.MotionCues.Where(cue => cue.Id != motion.Id).Concat(motion.Previous is { } previous ? [previous] : []).ToArray();
                    return ReplaceProject(Core.Domain.ContextDemo.ContextDemoProject.SettingMotionCues(kept, project), "Undo zoom") || true;
                }
                case MakeItInverse.LeadIn: return UndoPicture(inverse, "Undo opening");
                case MakeItInverse.Reframe: return UndoPicture(inverse, "Undo crop");
                case MakeItInverse.Cover: return UndoPicture(inverse, "Undo cover");
                default: return false;
            }
        }
        catch (Exception exception) when (exception is VoxClipException or VoiceLabException)
        {
            Notice = UiError.Message(exception, "Undo");
            return false;
        }
    }

    /// <summary>Change: the look, speed and hook rows open inline; a question shows its answers; the rest open their own control.</summary>
    public void MakeItChangeRow(string rowId, MakeItRun run)
    {
        if (run.Running || run.Rows.FirstOrDefault(row => row.Id == rowId) is not { } row) return;
        switch (row.Change)
        {
            case MakeItChange.Look or MakeItChange.Speed or MakeItChange.Hook or MakeItChange.Question or MakeItChange.Tone or MakeItChange.Cover or MakeItChange.Screens:
                run.OpenChoice = run.OpenChoice == row.Id ? null : row.Id;
                MakeItNotify();
                break;
            case MakeItChange.Screen:
                MakeItRowAction(row.Id, run);
                break;
            case MakeItChange.Captions or MakeItChange.Rename or MakeItChange.Phrase:
                SetScope(run.ClipId);
                MakeItChangeRequested?.Invoke(this, (run, row));
                break;
        }
    }

    /// <summary>A chip on the look or speed row: applies it to the clip at once, as one undo step, and the row names the creator's
    /// choice. The row's Undo still goes back to the clip before the run.</summary>
    public bool MakeItChoose(string option, string rowId, MakeItRun run)
    {
        var index = run.Rows.FindIndex(row => row.Id == rowId);
        if (run.Running || index < 0 || run.Rows[index].Undone) return false;
        var controls = ClipControlsProject.Controls(run.ClipId, project);
        var row = run.Rows[index];
        switch (row.Change)
        {
            case MakeItChange.Tone:
                return MakeItToneChoices.FirstOrDefault(choice => choice.Title == option) is { Id: { } toneId } && MakeItChooseTone(toneId, run);
            case MakeItChange.Cover or MakeItChange.Screens:
                return MakeItChoosePicture(option, row, run);
            case MakeItChange.Look:
            {
                if (option == MakeItController.AllLooks)
                {
                    run.OpenChoice = null;
                    MakeItShowPictureRequested?.Invoke(this, run.ClipId);
                    MakeItNotify();
                    return true;
                }
                var alternatives = run.Plan?.ClipLookChoice.Alternatives ?? [];
                if (MakeIt.Services?.Looks is not { } looks || MakeItController.LookChoice(option, controls, alternatives, looks) is not { } choice) return false;
                var previous = controls is null ? new ClipColorState() : ClipColorState.Of(controls);
                if (!ReplaceProject(ClipControlsProject.SettingLookPreset(choice.Look.Id, choice.Amount, null, run.ClipId, project, looks), "Change look")) return false;
                run.Inverses.TryAdd(rowId, new MakeItInverse.Look(run.ClipId, previous));
                run.Rows[index] = row with
                {
                    Text = "You chose " + MakeItController.LookName(choice.Look, choice.Amount),
                    Options = MakeItController.LookOptions(ClipControlsProject.Controls(run.ClipId, project), alternatives, looks, MakeIt.Services.PictureTab),
                    Undoable = true, Detail = "",
                };
                break;
            }
            case MakeItChange.Speed:
            {
                if (MakeItController.SpeedPresets.Where(rate => MakeItController.SpeedLabel(rate) == option).Cast<double?>().FirstOrDefault() is not { } rate) return false;
                var previous = controls?.Speed ?? 1;
                if (!ReplaceProject(ClipControlsProject.SettingSpeed(rate, run.ClipId, project), "Change speed")) return false;
                run.Inverses.TryAdd(rowId, new MakeItInverse.Speed(run.ClipId, previous));
                run.Rows[index] = row with { Text = $"You chose {option} speed", Options = MakeItController.SpeedOptions(rate), Undoable = true, Detail = "" };
                run.Seconds = MakeItRenderedSeconds(run.ClipId);
                break;
            }
            default: return false;
        }
        run.OpenChoice = null;
        MakeItNotify();
        return true;
    }

    /// <summary>The hook row's Change, committed from its inline field: the card's text becomes <paramref name="text"/> as one undo
    /// step ("Change hook"), the row reads "You chose the hook …", and the post text carries the new hook.</summary>
    public bool MakeItSetHook(string text, string rowId, MakeItRun run)
    {
        var index = run.Rows.FindIndex(row => row.Id == rowId);
        if (run.Running || index < 0 || run.Rows[index].Change != MakeItChange.Hook || run.Rows[index].Undone ||
            run.Inverses.GetValueOrDefault(rowId) is not MakeItInverse.Effect effect || ClipHookTitle.Text(text) is not { } hook) return false;
        run.OpenChoice = null;
        if (project.ClipEffects.FirstOrDefault(item => item.GetProperty("id").GetString() == effect.Id) is not { ValueKind: JsonValueKind.Object } card) { MakeItNotify(); return false; }
        if (card.TryGetProperty("text", out var current) && current.GetString() == hook) { MakeItNotify(); return false; }
        var node = System.Text.Json.Nodes.JsonNode.Parse(card.GetRawText())!.AsObject();
        node["text"] = hook;
        using var document = JsonDocument.Parse(node.ToJsonString());
        if (!ReplaceProject(ClipEffects.Adding([document.RootElement.Clone()], project), "Change hook")) return false;
        run.Hook = hook;
        run.Rows[index] = run.Rows[index] with { Text = MakeItController.HookRowText(hook, "You") };
        Announcement?.Invoke(this, "Hook changed.");
        MakeItNotify();
        return true;
    }

    /// <summary>A question's other answer: this clip's decisions are taken back and Claude plans it again with that answer.</summary>
    public bool MakeItAnswer(string answer, int question, MakeItRun run)
    {
        if (run.Running || run.Plan is not { } plan || question < 0 || question >= plan.Questions.Count) return false;
        var text = plan.Questions[question].Text;
        MakeItUndoAll(run);
        makeItNote = $"For “{text}” the creator chose “{answer}”.";
        return MakeItPostable(run.ClipId);
    }

    /// <summary>The post text as it is copied and shown: the hook first, unless the post already says it.</summary>
    public static string MakeItPostCopy(MakeItRun run)
    {
        var hook = run.Hook.Trim();
        var carries = hook.Length == 0 || run.PostText.Contains(hook, StringComparison.CurrentCultureIgnoreCase);
        return string.Join("\n\n", (carries ? new[] { run.PostText } : new[] { hook, run.PostText }).Where(part => part.Length > 0));
    }

    /// <summary>The post text with the clip's music credit on its own line (music.md §5): what Copy, Export and Export all carry.</summary>
    public string MakeItPost(MakeItRun run) => Core.Domain.Music.MusicCredits.PostText(MakeItPostCopy(run), Core.Domain.Music.MusicProject.Entry(run.ClipId, project));

    /// <summary>Copy: the post text on the clipboard.</summary>
    public bool CopyMakeItPostText(MakeItRun run)
    {
        var text = MakeItPost(run);
        if (text.Length == 0 || MakeIt.Services?.Copy is not { } copy) return false;
        copy(text);
        run.Copied = true;
        Announcement?.Invoke(this, "Post text copied.");
        MakeItNotify();
        return true;
    }

    /// <summary>Export: one click, in the style's shapes, with the post text copied and saved beside each file.</summary>
    public async Task<bool> MakeItExportAsync(MakeItRun run)
    {
        if (run.Running || run.Exporting || MakeIt.Services?.Export is not { } export || MakeItExportBlocked(run) is not null) return false;
        using var hold = TryHoldProjectWork();
        if (hold is null) return false;
        run.Exporting = true;
        try
        {
            CopyMakeItPostText(run);
            run.Line("Exporting " + string.Join(" and ", MakeItStyle.Shapes.Select(ShapeName)) + "…");
            MakeItNotify();
            var files = await export(run.ClipId, MakeItStyle.Shapes, CancellationToken.None);
            var post = MakeItPost(run);
            foreach (var file in files)
            {
                run.Exported.Add(file);
                if (post.Length > 0) await File.WriteAllTextAsync(Path.ChangeExtension(file, ".txt"), post);
            }
            run.Line(files.Count == 1 ? "Exported 1 video." : $"Exported {files.Count} videos.");
            return files.Count > 0;
        }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            var message = UiError.Message(exception, "Export");
            run.Line(message.Length == 0 ? "Export stopped." : message);
            return false;
        }
        finally
        {
            run.Exporting = false;
            MakeItNotify();
        }
    }

    internal const string SeriesColourPendingReason = "Wait for the series colour before exporting.";

    internal string? MakeItExportBlocked(MakeItRun run) =>
        run.SeriesColourPending ? SeriesColourPendingReason : ExportBlocked(false, false, run.ClipId);

    /// <summary>"16:9", "9:16", "1:1".</summary>
    public static string ShapeName(ExportAspect aspect) => aspect switch
    {
        ExportAspect.Landscape => "16:9", ExportAspect.Portrait => "9:16", ExportAspect.Square => "1:1", _ => "source"
    };

    /// <summary>"Export · 16:9 + 9:16".</summary>
    public string MakeItExportTitle => "Export · " + string.Join(" + ", MakeItStyle.Shapes.Select(ShapeName));

    /// <summary>Under the headline: Claude's finished length and anything the plan flags, or a clip longer than the style allows.</summary>
    public IReadOnlyList<string> MakeItLengthNotes(MakeItRun run)
    {
        if (run.Plan is not { } plan || run.Running) return [];
        List<string> notes = [];
        if (plan.Seconds > 0)
            notes.Add("Claude's cut: " + Duration(plan.Seconds) + " finished" + (plan.SpeedChoice is { } speed ? " at " + MakeItController.SpeedLabel(ClipControlsProject.NormalizedSpeed(speed.Rate)) : ""));
        notes.AddRange(plan.Flags.Select(flag => "⚠ " + flag.Detail));
        if (MakeItStyle.MaxSeconds is { } limit && run.Seconds > limit + 0.5) notes.Add($"⚠ Longer than this clip style's {limit} s");
        return notes;
    }

    /// <summary>The review's headline: "Ready to post · 0:46 · score 8/10".</summary>
    public string MakeItHeadline(MakeItRun run) => run.Phase switch
    {
        MakeItPhase.Planning => run.RateLimitLine ?? $"Claude is making {Clips.FirstOrDefault(clip => clip.Id == run.ClipId)?.Title ?? "this clip"} postable…",
        MakeItPhase.Applying => "Applying Claude's decisions…",
        MakeItPhase.Stopped => "Stopped · what was done is kept",
        MakeItPhase.Failed => "Nothing was changed",
        _ => "Ready to post · " + Duration(run.Seconds) + (run.Plan is { } plan ? $" · score {plan.Score}/10" : "")
    };

    /// <summary>The footer's next step.</summary>
    public static string MakeItNextStep(MakeItRun run) => run.Phase switch
    {
        MakeItPhase.Planning or MakeItPhase.Applying => "Next: wait, or Stop to keep what's done.",
        MakeItPhase.Failed => "Next: try again, or edit the clip yourself.",
        _ when run.SeriesColourPending => "Next: wait for the series colour before exporting.",
        _ when run.Exporting => "Next: wait for the export.",
        _ when run.Exported.Count > 0 => "Next: paste the post text where you post.",
        _ => "Next: Export. The post text is copied with it."
    };
}
