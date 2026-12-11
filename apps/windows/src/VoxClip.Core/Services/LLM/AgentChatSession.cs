#pragma warning disable CS1591
using System.Collections.Immutable;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.Project;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Services.LLM;

/// <summary>Runs agent turns on the owning project's context. It can stage edits and quote offers, but cannot buy them.</summary>
public sealed partial class AgentChatSession : IDisposable
{
    public sealed record Question(string Text, IReadOnlyList<string> Answers);
    public abstract record SessionStatus
    {
        public sealed record Idle : SessionStatus;
        public sealed record Running(string Progress, int Step = 1) : SessionStatus;
        public sealed record Finished : SessionStatus;
        public sealed record Stopped : SessionStatus;
        public sealed record Budget(int Steps) : SessionStatus;
        public sealed record Waiting(Question Question) : SessionStatus;
        public sealed record Unavailable(ConnectorStatus Availability) : SessionStatus;
        public sealed record Failed(string Message) : SessionStatus;
        public sealed record ModelUnavailable(string Model) : SessionStatus;
        public sealed record ApprovalRequired(AgentChatApproval Approval) : SessionStatus;
    }

    public sealed record Context(string? ClipId = null, double? Playhead = null, IReadOnlyList<AgentContext>? Selection = null, decimal? CapLeft = null);

    private readonly object gate = new();
    private readonly object commitGate = new();
    private ClipProject project;
    private long projectRevision;
    private SessionStatus status = new SessionStatus.Idle();

    public ClipProject Project { get { lock (gate) return project; } }
    public long ProjectRevision { get { lock (gate) return projectRevision; } }
    public SessionStatus Status { get { lock (gate) return status; } }
    public bool IsRunning { get { lock (gate) return activeRuns.Count > 0 || preflightingIds.Count > 0; } }
    public decimal? LiveCapLeft => spendBudget?.Remaining ?? LiveContext.CapLeft;

    public IReadOnlyList<AgentChatActivity.RunningTurn> RunningTurns
    {
        get { lock (gate) return SnapshotRunningTurnsLocked(); }
    }

    public IReadOnlyList<AgentChatActivity.QueuedTurn> QueuedRequests
    {
        get { lock (gate) return SnapshotQueuedRequestsLocked(); }
    }

    public IReadOnlyList<AgentChatActivity.PausedQuestion> OpenQuestions
    {
        get { lock (gate) return SnapshotOpenQuestionsLocked(); }
    }

    public AgentChatActivity Activity => GetActivity(agentWorkers.Snapshot);
    public AgentChatActivity GetActivity(IReadOnlyList<AgentChatActivity.Worker> workers)
    {
        lock (gate)
        {
            var visible = workers;
            foreach (var entry in scheduler.Running)
            {
                if (!activeRuns.TryGetValue(entry.Id, out var live) || live.ActiveHarness is null ||
                    live.ActiveStep is not { TargetClipId: { } target } step)
                    continue;
                var number = Array.FindIndex(project.Edits.Clips.ToArray(), clip => clip.Id == target) + 1;
                if (number > 0 && !visible.Any(worker => worker.ClipNumber == number))
                    visible = [.. visible, new($"harness-{live.Run.Turn.Id}-{step.Ordinal}", number,
                        step.Kind == HarnessTool.ProposeTimeline ? AgentChatActivity.WorkerState.Applying : AgentChatActivity.WorkerState.Checking, step.StartedAt)];
            }
            var running = SnapshotRunningTurnsLocked();
            var queued = SnapshotQueuedRequestsLocked();
            var questions = SnapshotOpenQuestionsLocked();
            if (PrimaryLiveRunLocked() is { } primary)
            {
                return new(status, primary.Run.Turn.Id, primary.StartedAt, null, primary.ActiveStep, primary.FinishedSteps, visible)
                {
                    ThoughtSummary = primary.ThoughtSummary,
                    RunningTurns = running,
                    QueuedTurns = queued,
                    PausedQuestions = questions,
                    StoppableRequestCount = StoppableRequestCountLocked,
                };
            }
            return new(status, lastActivityTurnId, lastActivityStartedAt, lastActivityEndedAt, null, lastFinishedSteps, visible)
            {
                ThoughtSummary = string.Empty,
                RunningTurns = running,
                QueuedTurns = queued,
                PausedQuestions = questions,
                StoppableRequestCount = StoppableRequestCountLocked,
            };
        }
    }

    private readonly AgentChatWorkers agentWorkers;
    private readonly IAgentSpendBudget? spendBudget;
    private readonly Func<AgentRequest, decimal>? spendQuote;
    private string? lastActivityTurnId;
    private DateTimeOffset? lastActivityStartedAt;
    private DateTimeOffset? lastActivityEndedAt;
    private ImmutableArray<AgentChatActivity.FinishedStep> lastFinishedSteps = [];

    internal sealed record RequestMetrics(string Loop, long ElapsedMs, int Replies, long? InputTokens, long? OutputTokens,
        long? CacheReadTokens, long? CacheWriteTokens, bool InputIncludesCache)
    {
        internal long? TotalTokens => InputTokens + OutputTokens + (InputIncludesCache ? 0 : CacheReadTokens + CacheWriteTokens);
    }
    internal RequestMetrics? LastRequestMetrics { get; private set; }
    public IReadOnlyList<string> Next { get; private set; } = [];
    public Context LiveContext { get; set; }
    public Action? OnChange { get; set; }
    public Func<ClipProject, ClipProject?>? SaveProposal { get; set; }
    /// <summary>Runs before each request's preflight, however it started (send, queue, budget, answer, resume). The app takes
    /// the project's AI lease here or waits for it inline; a Stop cancels the wait like any preflight.</summary>
    public Func<CancellationToken, Task>? BeforeStartAsync { get; set; }

    private readonly string sharedRoot;
    private readonly ILlmConnector connector;
    private readonly string model;
    private readonly Effort effort;
    private readonly int stepBudget;
    private readonly AgentMode defaultMode;
    private readonly string? projectPath;
    private readonly string? cache;
    private readonly Func<string, IReadOnlyList<double>, CancellationToken, IReadOnlyList<HarnessFrame>>? decodeFrames;
    private readonly HarnessMusicLibrary? music;
    private readonly Func<ClipProject, string, IReadOnlyList<string>, JsonElement>? check;
    private readonly Func<DateTimeOffset> now;
    private readonly Func<TimeSpan, CancellationToken, Task> delay;
    private readonly AgentChatPrompt prompt;
    private readonly (decimal Minimum, decimal Maximum)? estimatedUSD;
    private bool? detectedCliUsesKey;
    private readonly HashSet<string> keyApprovedThreads = [];

    private readonly AgentChatScheduler scheduler;
    private int nextRequestOrdinal;
    private int nextTurnOrdinal;
    private readonly Dictionary<string, (AgentRequest Request, decimal SpendQuoteUsd, string? TurnId)> pendingRequests = new(StringComparer.Ordinal);
    private bool awaitingResumeValue;
    private bool awaitingResume
    {
        get => awaitingResumeValue;
        set { awaitingResumeValue = value; SyncPromotionHoldLocked(); }
    }
    public bool NeedsResume { get { lock (gate) return awaitingResume && scheduler.Queued.Count > 0; } }
    private readonly Dictionary<string, LiveRun> activeRuns = new(StringComparer.Ordinal);
    private readonly Dictionary<string, LiveRun> pausedRuns = new(StringComparer.Ordinal);
    private readonly Dictionary<string, LiveRun> resumingRuns = new(StringComparer.Ordinal);
    private LiveRun? resumableRun;
    private readonly HashSet<string> preflightingIds = new(StringComparer.Ordinal);
    private readonly HashSet<string> preflightStoppingIds = new(StringComparer.Ordinal);
    private readonly Dictionary<string, CancellationTokenSource> entryCancellations = new(StringComparer.Ordinal);
    // Requests stopped while in neither preflight nor a live run; they must never start.
    private readonly HashSet<string> cancelledRequestIds = new(StringComparer.Ordinal);
    private readonly Dictionary<string, CancellationTokenRegistration> requestBindings = new(StringComparer.Ordinal);
    private AgentChatApproval? pendingApprovalValue;
    private AgentChatApproval? pendingApproval
    {
        get => pendingApprovalValue;
        set { pendingApprovalValue = value; SyncPromotionHoldLocked(); }
    }
    /// Requests whose own check asked for the pending spending approval; Decline drops only these.
    private readonly HashSet<string> approvalRequestIds = new(StringComparer.Ordinal);

    private void SyncPromotionHoldLocked() => scheduler.HoldsPromotion = pendingApprovalValue is not null || awaitingResumeValue;
    private SessionStatus lastTerminalStatus = new SessionStatus.Idle();
    private sealed class EntryWaiter(string requestId, AgentChatScope scope, TaskCompletionSource completion)
    {
        internal string RequestId { get; } = requestId;
        internal AgentChatScope Scope { get; } = scope;
        internal TaskCompletionSource Completion { get; } = completion;
        internal bool Cancelled;
    }
    private readonly List<TaskCompletionSource> idleWaiters = [];
    private readonly List<EntryWaiter> entryWaiters = [];

    private sealed class Run(AgentTurn turn, AgentAimBounds.Range? range, string requestId = "", AgentChatScope? scope = null)
    {
        internal string RequestId = requestId;
        internal AgentChatScope Scope = scope ?? new AgentChatScope.WholeProject();
        public AgentAimBounds.Range? Range { get; set; } = range;
        internal AgentTurn Turn = turn;
        internal (ClipProject Project, string ClipId, IReadOnlyList<string> Targets)? Checked;
        internal JsonArray Results { get; } = [];
        internal IReadOnlyList<LlmImage> Images = [];
        internal JsonArray Steering { get; } = [];
        internal List<AgentRequest> PendingSteering { get; } = [];
        internal string? Feedback;
        internal string? Refusal;
        internal string? RefusedTool;
        internal bool DidMatchRetry;
        internal List<string> Claims { get; } = [];
        internal bool Asked;
    }

    private sealed class LiveRun(Run run, DateTimeOffset startedAt, decimal spendQuoteUsd)
    {
        internal Run Run = run;
        internal bool Stopping;
        internal string Progress = "";
        internal int Step = 1;
        internal DateTimeOffset StartedAt = startedAt;
        internal DateTimeOffset? EndedAt;
        internal AgentChatActivity.Step? ActiveStep;
        internal ImmutableArray<AgentChatActivity.FinishedStep> FinishedSteps = [];
        internal string ThoughtSummary = "";
        internal object? ThoughtAttempt;
        internal HarnessHttp? ActiveHarness;
        internal CancellationTokenSource? HarnessCancellation;
        internal CancellationTokenSource? RunCancellation;
        internal Question? PendingQuestion;
        /// The quote of the reply this run's hold funds.
        internal decimal SpendQuoteUsd = spendQuoteUsd;
        /// Steer quotes held but not yet sent, and those sent since the last checkpoint. Only sent work falls back
        /// to its quote when usage is unknown.
        internal decimal PendingSteerQuoteUsd;
        internal decimal DeliveredSteerQuoteUsd;
        internal decimal ChargedUsd { get; set; }
        /// Set at launch: this run's replies are billed (an API connector, or a CLI signed in with a key).
        internal bool Metered { get; set; }
        internal List<LlmUsage?> Usage { get; } = [];
    }

    public AgentChatSession(ClipProject project, string sharedRoot, ILlmConnector connector, string model, Effort effort = Effort.High,
        int stepBudget = 8, AgentMode defaultMode = AgentMode.Propose, (decimal Minimum, decimal Maximum)? estimatedUSD = null,
        Context? context = null, string? projectPath = null, string? cache = null,
        Func<string, IReadOnlyList<double>, CancellationToken, IReadOnlyList<HarnessFrame>>? decodeFrames = null,
        HarnessMusicLibrary? music = null, Func<ClipProject, string, IReadOnlyList<string>, JsonElement>? check = null,
        Func<DateTimeOffset>? now = null, Func<TimeSpan, CancellationToken, Task>? delay = null, AgentChatWorkers? agentWorkers = null,
        IAgentSpendBudget? spendBudget = null, Func<AgentRequest, decimal>? spendQuote = null)
    {
        this.project = project;
        this.agentWorkers = agentWorkers ?? new();
        this.spendBudget = spendBudget;
        this.spendQuote = spendQuote;
        scheduler = new(AgentChatScheduler.DefaultMaxConcurrent, spendBudget);
        this.sharedRoot = sharedRoot;
        this.connector = connector;
        this.model = model;
        this.effort = effort;
        this.stepBudget = Math.Max(1, stepBudget);
        this.defaultMode = defaultMode;
        this.estimatedUSD = estimatedUSD;
        detectedCliUsesKey = connector.Id is ConnectorId.ClaudeCode or ConnectorId.Codex
            ? AgentChatApproval.UsesKey(connector.KnownCliAuthMethod, connector.Id) : null;
        LiveContext = context ?? new();
        this.projectPath = projectPath;
        this.cache = cache;
        this.decodeFrames = decodeFrames;
        this.music = music;
        this.check = check;
        this.now = now ?? (() => DateTimeOffset.UtcNow);
        this.delay = delay ?? Task.Delay;
        prompt = new(sharedRoot);
        RestorePersistedQueuedTurns();
    }

    private decimal ResolveQuoteLocked(AgentRequest request, decimal? explicitQuote = null)
    {
        if (explicitQuote is { } quote) return Math.Max(0m, quote);
        var usesKey = detectedCliUsesKey ?? (connector.Id is ConnectorId.ClaudeCode or ConnectorId.Codex
            ? AgentChatApproval.UsesKey(connector.KnownCliAuthMethod, connector.Id) : null);
        var fallback = AgentChatPricing.SpendQuoteUsd(connector.Id, model, sharedRoot, estimatedUSD, usesKey);
        if (spendQuote is { } custom)
            return Math.Max(0m, Math.Max(custom(request), usesKey == true ? fallback : 0m));
        return fallback;
    }

    private void RestorePersistedQueuedTurns()
    {
        var queuedTurns = (project.AgentThread?.Turns ?? []).Where(turn => turn.State == AgentTurnState.Queued).ToArray();
        if (queuedTurns.Length == 0) return;
        foreach (var turn in queuedTurns)
        {
            var scope = AgentChatScope.Resolve(turn.Request, project, OpenClipIdLocked);
            var quote = ResolveQuoteLocked(turn.Request);
            pendingRequests[turn.Id] = (turn.Request, quote, turn.Id);
            scheduler.EnqueueWithoutScheduling(new(turn.Id, scope, quote));
        }
        awaitingResume = true;
    }

    private void RemovePersistedQueuedTurn(string turnId)
    {
        lock (commitGate)
        {
            lock (gate)
            {
                try
                {
                    var updated = AgentTurns.RemoveQueued(project, turnId);
                    if (!ReferenceEquals(updated, project))
                    {
                        project = updated;
                        projectRevision++;
                    }
                }
                catch (Exception) { }
            }
        }
    }

    public void UpdateProject(ClipProject live)
    {
        lock (gate)
        {
            if (live.Id != project.Id || ReferenceEquals(live, project) || live == project) return;
            project = live;
            projectRevision++;
        }
    }

    /// Returns the reason when the request is refused inline and nothing was queued or sent.
    public async Task<string?> SendAsync(AgentRequest request, CancellationToken ct = default, decimal? spendQuoteUsd = null)
    {
        if (ct.IsCancellationRequested) return null;
        bool shouldWait;
        IReadOnlyList<AgentChatScheduler.Entry> started = [];
        string? answerTurnId = null;
        string? ownRequestId = null;
        AgentChatScope? ownScope = null;
        var queuedTurnSaved = false;
        string? refusal = null;

        // The queued row is recorded under the same gates that publish the entry, so a finish,
        // start or removal of this request can never run between the two.
        lock (commitGate)
        lock (gate)
        {
            shouldWait = !IsRunningLocked;
            var open = OpenClipIdLocked;
            var stamped = request with { Aim = request.Aim ?? AgentAim.Clip(open) };
            var scope = AgentChatScope.Resolve(stamped, project, open);

            if (stamped.Skill is null && stamped.StyleKit is null && pendingApproval is null &&
                MatchingPausedQuestionLocked(scope) is { } paused)
            {
                answerTurnId = paused.Run.Turn.Id;
                request = stamped;
            }
            else
            {
                var quote = ResolveQuoteLocked(stamped, spendQuoteUsd);
                var requestId = AllocateRequestIdLocked();
                ownRequestId = requestId;
                ownScope = scope;
                pendingRequests[requestId] = (stamped, quote, null);
                var entry = new AgentChatScheduler.Entry(requestId, scope, quote);
                if (pendingApproval is not null || awaitingResume)
                {
                    scheduler.EnqueueWithoutScheduling(entry);
                }
                else
                {
                    started = scheduler.Enqueue(entry);
                }
                if (!started.Any(item => item.Id == requestId))
                {
                    if (PersistQueuedLocked(requestId)) queuedTurnSaved = true;
                    else
                    {
                        // Never keep a queued request that would vanish on close: refuse it before anything is sent.
                        scheduler.RemoveQueuedWithoutScheduling(requestId);
                        pendingRequests.Remove(requestId);
                        ownRequestId = null;
                        refusal = ChatFullReason;
                    }
                }
            }
        }

        if (answerTurnId is not null) return await AnswerAsync(answerTurnId, request, ct);
        if (refusal is not null)
        {
            Launch(started);
            RefreshStatusAndNotify();
            return refusal;
        }

        if (queuedTurnSaved) OnChange?.Invoke();
        if (ownRequestId is not null) BindCancellation(ownRequestId, ct);
        Launch(started);
        RefreshStatusAndNotify();
        if (shouldWait && ownRequestId is not null && ownScope is not null && started.Any(item => item.Id == ownRequestId))
            await WaitForEntryAsync(ownRequestId, ownScope, ct);
        return null;
    }

    /// Returns the reason when the steer is refused inline and nothing was sent.
    public Task<string?> SteerAsync(AgentRequest request, CancellationToken ct = default, decimal? spendQuoteUsd = null)
    {
        lock (gate)
        {
            var open = OpenClipIdLocked;
            var stamped = request.Aim is null && open is not null ? request with { Aim = AgentAim.Clip(open) } : request;
            var scope = AgentChatScope.Resolve(stamped, project, open);
            if (SteeringTargetLocked(scope) is { } target)
            {
                // Steering a paid turn can cost it another paid reply: hold that reply's quote first, or refuse.
                if (target.Metered)
                {
                    var quote = ResolveQuoteLocked(stamped, spendQuoteUsd);
                    if (quote > 0m)
                    {
                        if (!scheduler.AddStepHold(target.Run.RequestId, quote))
                        {
                            var state = scheduler.SpendState ?? (0m, 0m);
                            return Task.FromResult<string?>(AgentChatPricing.CapReason(
                                Math.Max(0m, quote - state.RemainingUsd), state.RemainingUsd, state.CapUsd));
                        }
                        target.PendingSteerQuoteUsd += quote;
                    }
                }
                target.Run.PendingSteering.Add(request);
                return Task.FromResult<string?>(null);
            }
        }
        return SendAsync(request, ct, spendQuoteUsd);
    }

    public bool RemoveQueued(string id)
    {
        IReadOnlyList<AgentChatScheduler.Entry> started;
        string? removedTurnId = null;
        lock (gate)
        {
            bool removed;
            if (awaitingResume)
            {
                removed = scheduler.RemoveQueuedWithoutScheduling(id);
                started = [];
            }
            else
            {
                var result = scheduler.RemoveQueued(id);
                removed = result.Removed;
                started = result.Started;
            }
            if (!removed) return false;
            if (pendingRequests.Remove(id, out var pending)) removedTurnId = pending.TurnId;
            if (scheduler.Queued.Count == 0) awaitingResume = false;
        }
        if (removedTurnId is not null) RemovePersistedQueuedTurn(removedTurnId);
        Launch(started);
        RefreshStatusAndNotify();
        return true;
    }

    public void ResumeQueued()
    {
        IReadOnlyList<AgentChatScheduler.Entry> started = [];
        lock (gate)
        {
            if (!awaitingResume) return;
            awaitingResume = false;
            foreach (var item in scheduler.Queued.ToArray())
            {
                if (pendingRequests.TryGetValue(item.Id, out var pending))
                {
                    var scope = AgentChatScope.Resolve(pending.Request, project, OpenClipIdLocked);
                    var quote = Math.Max(pending.SpendQuoteUsd, ResolveQuoteLocked(pending.Request));
                    pendingRequests[item.Id] = (pending.Request, quote, pending.TurnId);
                    scheduler.UpdateQueuedEntry(item.Id, scope, quote);
                }
            }
            if (pendingApproval is null) started = scheduler.Schedule();
        }
        Launch(started);
        RefreshStatusAndNotify();
    }

    public void Stop() => StopInternal(cancelActiveStepTokens: false);

    public void Dispose() => Close();

    public void Close()
    {
        List<(HarnessHttp? Harness, CancellationTokenSource? HarnessCts, CancellationTokenSource? RunCts)> toCancel = [];
        CancellationTokenRegistration[] bindings;
        lock (gate)
        {
            foreach (var id in preflightingIds)
            {
                preflightStoppingIds.Add(id);
                if (entryCancellations.TryGetValue(id, out var cts)) toCancel.Add((null, null, cts));
            }
            foreach (var live in activeRuns.Values)
            {
                live.Stopping = true;
                toCancel.Add((live.ActiveHarness, live.HarnessCancellation, live.RunCancellation));
            }
            pausedRuns.Clear();
            resumingRuns.Clear();
            resumableRun = null;
            pendingRequests.Clear();
            pendingApproval = null;
            approvalRequestIds.Clear();
            awaitingResume = false;
            scheduler.Close();
            lastTerminalStatus = new SessionStatus.Idle();
            cancelledRequestIds.Clear();
            bindings = requestBindings.Values.ToArray();
            requestBindings.Clear();
        }
        foreach (var binding in bindings) binding.Dispose();
        foreach (var item in toCancel)
        {
            item.Harness?.Dispose();
            try { item.HarnessCts?.Cancel(); } catch (ObjectDisposedException) { }
            try { item.RunCts?.Cancel(); } catch (ObjectDisposedException) { }
        }
        RefreshStatusAndNotify();
        FinishIdleIfNeeded();
    }

    private void StopInternal(bool cancelActiveStepTokens)
    {
        List<(HarnessHttp? Harness, CancellationTokenSource? HarnessCts, CancellationTokenSource? RunCts)> toCancel = [];
        lock (gate)
        {
            if (!IsRunningLocked) return;
            foreach (var id in preflightingIds)
            {
                preflightStoppingIds.Add(id);
                if (entryCancellations.TryGetValue(id, out var cts)) toCancel.Add((null, null, cts));
            }
            foreach (var entry in scheduler.Running)
            {
                if (preflightingIds.Contains(entry.Id) || activeRuns.ContainsKey(entry.Id)) continue;
                if (pendingRequests.ContainsKey(entry.Id) || resumingRuns.ContainsKey(entry.Id)) cancelledRequestIds.Add(entry.Id);
            }
            foreach (var live in activeRuns.Values)
            {
                live.Stopping = true;
                toCancel.Add((live.ActiveHarness, live.HarnessCancellation, cancelActiveStepTokens ? live.RunCancellation : null));
            }
        }
        foreach (var item in toCancel)
        {
            item.Harness?.Dispose();
            try { item.HarnessCts?.Cancel(); } catch (ObjectDisposedException) { }
            try { item.RunCts?.Cancel(); } catch (ObjectDisposedException) { }
        }
        RefreshStatusAndNotify();
    }

    public void Stop(string turnId)
    {
        HarnessHttp? harnessToDispose = null;
        CancellationTokenSource? harnessCts = null;
        AgentTurn? pausedTurnToSave = null;
        IReadOnlyList<AgentChatScheduler.Entry> started = [];
        var changed = false;

        lock (gate)
        {
            if (activeRuns.Values.FirstOrDefault(item => item.Run.Turn.Id == turnId) is { } live)
            {
                live.Stopping = true;
                harnessToDispose = live.ActiveHarness;
                harnessCts = live.HarnessCancellation;
                changed = true;
            }
            else if (pausedRuns.Values.FirstOrDefault(item => item.Run.Turn.Id == turnId) is { } paused)
            {
                pausedRuns.Remove(paused.Run.RequestId);
                paused.PendingQuestion = null;
                if (project.AgentThread?.Turns.FirstOrDefault(item => item.Id == turnId) is { State: AgentTurnState.Running } current)
                    pausedTurnToSave = current with { State = AgentTurnState.Stopped };
                started = scheduler.Stop(paused.Run.RequestId);
                lastTerminalStatus = new SessionStatus.Stopped();
                changed = true;
            }
        }

        harnessToDispose?.Dispose();
        try { harnessCts?.Cancel(); } catch (ObjectDisposedException) { }
        if (pausedTurnToSave is not null)
        {
            try { Save(pausedTurnToSave); } catch (Exception) { }
        }
        if (started.Count > 0) Launch(started);
        if (changed) RefreshStatusAndNotify();
    }

    /// Returns the reason when the answer is refused inline: the question stays open and nothing was sent.
    public async Task<string?> AnswerAsync(string turnId, AgentRequest answer, CancellationToken ct = default)
    {
        bool shouldWait;
        IReadOnlyList<AgentChatScheduler.Entry> started;
        string ownRequestId;
        AgentChatScope ownScope;
        lock (gate)
        {
            if (pausedRuns.Values.FirstOrDefault(item => item.Run.Turn.Id == turnId) is not { } paused ||
                project.AgentThread?.Turns.FirstOrDefault(item => item.Id == turnId) is not { } current)
                return null;
            // The answer funds a new reply: quote it and hold that inside the cap, or refuse it and send nothing.
            var quote = ResolveQuoteLocked(answer);
            if (!scheduler.CanHold(quote))
            {
                var state = scheduler.SpendState ?? (0m, 0m);
                return AgentChatPricing.CapReason(Math.Max(0m, quote - state.RemainingUsd), state.RemainingUsd, state.CapUsd);
            }
            shouldWait = !IsRunningLocked;
            ownRequestId = paused.Run.RequestId;
            ownScope = paused.Run.Scope;
            pausedRuns.Remove(paused.Run.RequestId);
            paused.Run.Turn = current;
            paused.PendingQuestion = null;
            paused.Run.PendingSteering.Add(answer);
            paused.SpendQuoteUsd = quote;
            resumingRuns[paused.Run.RequestId] = paused;
            started = scheduler.Resume(paused.Run.RequestId, quote);
        }
        Launch(started);
        RefreshStatusAndNotify();
        if (shouldWait && started.Any(item => item.Id == ownRequestId))
            await WaitForEntryAsync(ownRequestId, ownScope, ct);
        return null;
    }

    public async Task RespondAsync(AgentChatApproval approval, bool allow, CancellationToken ct = default)
    {
        LiveRun? resumable = null;
        IReadOnlyList<AgentChatScheduler.Entry> started = [];
        string[] droppedTurnIds = [];
        lock (gate)
        {
            // Another clip can still be checking its connector when the creator answers; the answer
            // applies to the thread, so it must not wait for that check or be dropped by it.
            if (pendingApproval != approval || approval.ThreadId != ThreadIdLocked) return;
            var asked = approvalRequestIds.ToArray();
            approvalRequestIds.Clear();
            lastTerminalStatus = new SessionStatus.Idle();
            if (!allow)
            {
                // Drop only what the creator just declined. Other waiting requests stay queued, hold
                // nothing, and wait for an explicit Resume so they don't ask again at once.
                var dropped = new List<string>();
                foreach (var id in asked)
                {
                    if (!scheduler.RemoveQueuedWithoutScheduling(id)) continue;
                    if (pendingRequests.Remove(id, out var declined) && declined.TurnId is { } turnId) dropped.Add(turnId);
                }
                droppedTurnIds = dropped.ToArray();
                awaitingResume = scheduler.Queued.Count > 0;
                pendingApproval = null;
                resumingRuns.Clear();
                resumableRun = null;
            }
            else
            {
                pendingApproval = null;
                keyApprovedThreads.Add(approval.ThreadId);
                if (connector.Id is ConnectorId.ClaudeCode or ConnectorId.Codex) detectedCliUsesKey = true;
                foreach (var item in scheduler.Queued.ToArray())
                {
                    if (pendingRequests.TryGetValue(item.Id, out var pending))
                    {
                        var quote = Math.Max(pending.SpendQuoteUsd, ResolveQuoteLocked(pending.Request));
                        if (quote != pending.SpendQuoteUsd)
                        {
                            pendingRequests[item.Id] = (pending.Request, quote, pending.TurnId);
                            scheduler.UpdateQueuedEntry(item.Id, item.Scope, quote);
                        }
                    }
                }
                if (resumableRun is not null)
                {
                    resumableRun.SpendQuoteUsd = Math.Max(resumableRun.SpendQuoteUsd, ResolveQuoteLocked(resumableRun.Run.Turn.Request));
                    resumable = resumableRun;
                    resumableRun = null;
                }
                else
                {
                    started = scheduler.Schedule();
                }
            }
        }
        if (!allow)
        {
            foreach (var turnId in droppedTurnIds) RemovePersistedQueuedTurn(turnId);
            RefreshStatusAndNotify();
            return;
        }
        if (resumable is not null)
        {
            await ResumeLiveAsync(resumable, ct);
            return;
        }
        Launch(started);
        RefreshStatusAndNotify();
        foreach (var entry in started)
            await WaitForEntryAsync(entry.Id, entry.Scope, ct);
    }

    /// Returns the reason when an answer is refused inline and nothing was sent.
    public async Task<string?> ResumeAsync(AgentRequest? answer = null, CancellationToken ct = default)
    {
        string? pausedTurnId = null;
        LiveRun? resumable = null;
        lock (gate)
        {
            if (SnapshotOpenQuestionsLocked().FirstOrDefault() is { } firstQuestion)
            {
                if (answer is null) return null;
                pausedTurnId = firstQuestion.TurnId;
            }
            else
            {
                if (IsRunningLocked || resumableRun is not { } live ||
                    project.AgentThread?.Turns.FirstOrDefault(item => item.Id == live.Run.Turn.Id) is not { } current ||
                    (status is SessionStatus.Waiting && answer is null))
                    return null;
                resumableRun = null;
                live.Run.Turn = current;
                if (answer is not null) live.Run.PendingSteering.Add(answer);
                resumable = live;
            }
        }
        if (pausedTurnId is not null && answer is not null) return await AnswerAsync(pausedTurnId, answer, ct);
        if (resumable is not null) await ResumeLiveAsync(resumable, ct);
        return null;
    }

    public void RecheckQueue()
    {
        IReadOnlyList<AgentChatScheduler.Entry> started;
        lock (gate)
        {
            if (pendingApproval is not null || awaitingResume) return;
            started = scheduler.Schedule();
        }
        if (started.Count > 0) Launch(started);
        RefreshStatusAndNotify();
    }

    public async Task WaitUntilIdleAsync(CancellationToken ct = default)
    {
        Task waitTask;
        lock (gate)
        {
            if (!IsRunningLocked) return;
            var waiter = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            idleWaiters.Add(waiter);
            waitTask = waiter.Task;
        }
        await waitTask.WaitAsync(ct);
    }

    private bool IsEntryRunningLocked(string requestId) =>
        preflightingIds.Contains(requestId) || activeRuns.ContainsKey(requestId);

    private bool IsScopeRunningLocked(AgentChatScope scope, string requestId) =>
        IsEntryRunningLocked(requestId) || scheduler.Running.Any(entry => entry.Scope == scope);

    private void StopEntry(string requestId, bool cancelActiveStepToken)
    {
        HarnessHttp? harnessToDispose = null;
        CancellationTokenSource? harnessCts = null;
        CancellationTokenSource? runCts = null;
        var changed = false;
        lock (gate)
        {
            if (preflightingIds.Contains(requestId))
            {
                preflightStoppingIds.Add(requestId);
                entryCancellations.TryGetValue(requestId, out runCts);
                changed = true;
            }
            else if (activeRuns.TryGetValue(requestId, out var live))
            {
                live.Stopping = true;
                harnessToDispose = live.ActiveHarness;
                harnessCts = live.HarnessCancellation;
                runCts = cancelActiveStepToken ? live.RunCancellation : null;
                changed = true;
            }
            else if (scheduler.Running.Any(entry => entry.Id == requestId) &&
                     (pendingRequests.ContainsKey(requestId) || resumingRuns.ContainsKey(requestId)))
            {
                // Started but not yet launched, or between its check and its run: it must never start.
                cancelledRequestIds.Add(requestId);
                entryCancellations.TryGetValue(requestId, out runCts);
                changed = true;
            }
        }
        harnessToDispose?.Dispose();
        try { harnessCts?.Cancel(); } catch (ObjectDisposedException) { }
        try { runCts?.Cancel(); } catch (ObjectDisposedException) { }
        if (changed) RefreshStatusAndNotify();
    }

    /// Ties the caller's token to this one request for as long as the session knows it.
    private void BindCancellation(string requestId, CancellationToken ct)
    {
        if (!ct.CanBeCanceled) return;
        var registration = ct.Register(() => CancelRequest(requestId));
        List<CancellationTokenRegistration> stale = [];
        lock (gate)
        {
            foreach (var id in requestBindings.Keys.Where(id => !IsRequestKnownLocked(id)).ToArray())
            {
                stale.Add(requestBindings[id]);
                requestBindings.Remove(id);
            }
            if (IsRequestKnownLocked(requestId)) requestBindings[requestId] = registration;
            else stale.Add(registration);
        }
        foreach (var item in stale) item.Dispose();
    }

    private bool IsRequestKnownLocked(string requestId) =>
        pendingRequests.ContainsKey(requestId) || preflightingIds.Contains(requestId) || activeRuns.ContainsKey(requestId) ||
        resumingRuns.ContainsKey(requestId) || scheduler.Running.Any(entry => entry.Id == requestId);

    private void CancelRequest(string requestId)
    {
        if (RemoveQueued(requestId)) return;
        StopEntry(requestId, cancelActiveStepToken: true);
        FinishIdleIfNeeded();
    }

    private async Task WaitForEntryAsync(string requestId, AgentChatScope scope, CancellationToken ct)
    {
        if (ct.IsCancellationRequested) StopEntry(requestId, cancelActiveStepToken: true);
        EntryWaiter waiter;
        lock (gate)
        {
            var cancelled = ct.IsCancellationRequested;
            var stillRunning = cancelled ? IsEntryRunningLocked(requestId) : IsScopeRunningLocked(scope, requestId);
            if (!stillRunning) return;
            waiter = new EntryWaiter(requestId, scope, new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously))
            {
                Cancelled = cancelled
            };
            entryWaiters.Add(waiter);
        }
        using var registration = ct.CanBeCanceled ? ct.Register(() =>
        {
            lock (gate) waiter.Cancelled = true;
            StopEntry(requestId, cancelActiveStepToken: true);
            FinishIdleIfNeeded();
        }) : default;
        await waiter.Completion.Task;
    }

    private async Task ResumeLiveAsync(LiveRun live, CancellationToken ct)
    {
        IReadOnlyList<AgentChatScheduler.Entry> started;
        var entry = new AgentChatScheduler.Entry(live.Run.RequestId, live.Run.Scope, live.SpendQuoteUsd, IsResume: true);
        lock (gate)
        {
            resumingRuns[entry.Id] = live;
            started = scheduler.EnqueueFront(entry);
        }
        Launch(started);
        RefreshStatusAndNotify();
        if (started.Any(item => item.Id == entry.Id)) await WaitForEntryAsync(entry.Id, entry.Scope, ct);
    }

    private bool IsRunningLocked => activeRuns.Count > 0 || preflightingIds.Count > 0;
    // Requests Stop cancels: running turns and those still in preflight.
    private int StoppableRequestCountLocked => activeRuns.Keys.Union(preflightingIds, StringComparer.Ordinal).Count();

    private IReadOnlyList<AgentChatActivity.RunningTurn> SnapshotRunningTurnsLocked()
    {
        var list = new List<AgentChatActivity.RunningTurn>();
        foreach (var entry in scheduler.Running)
        {
            if (!activeRuns.TryGetValue(entry.Id, out var live)) continue;
            list.Add(new(
                live.Run.Turn.Id,
                live.Run.RequestId,
                live.Run.Scope,
                live.Run.Turn.Request.Text,
                live.Progress,
                live.Step,
                live.StartedAt,
                live.ActiveStep,
                live.FinishedSteps,
                live.ThoughtSummary,
                live.Stopping,
                scheduler.HeldUsd(entry.Id)));
        }
        return list;
    }

    private IReadOnlyList<AgentChatActivity.QueuedTurn> SnapshotQueuedRequestsLocked()
    {
        var list = new List<AgentChatActivity.QueuedTurn>();
        foreach (var item in scheduler.QueuedItems())
        {
            if (pendingRequests.TryGetValue(item.Entry.Id, out var pending))
                list.Add(new(item.Entry.Id, pending.Request, item.Entry.Scope, item.Placement, pending.SpendQuoteUsd));
            else if (resumingRuns.TryGetValue(item.Entry.Id, out var resuming))
                list.Add(new(item.Entry.Id, resuming.Run.Turn.Request, item.Entry.Scope, item.Placement, resuming.SpendQuoteUsd));
        }
        return list;
    }

    private IReadOnlyList<AgentChatActivity.PausedQuestion> SnapshotOpenQuestionsLocked()
    {
        var list = new List<AgentChatActivity.PausedQuestion>();
        foreach (var entry in scheduler.Paused)
        {
            if (pausedRuns.TryGetValue(entry.Id, out var paused) && paused.PendingQuestion is { } question)
                list.Add(new(paused.Run.Turn.Id, paused.Run.RequestId, paused.Run.Scope, question));
        }
        return list;
    }

    private LiveRun? MatchingPausedQuestionLocked(AgentChatScope scope)
    {
        foreach (var entry in scheduler.Paused)
            if (pausedRuns.TryGetValue(entry.Id, out var paused) && paused.Run.Scope == scope) return paused;
        return null;
    }

    private LiveRun? SteeringTargetLocked(AgentChatScope scope)
    {
        foreach (var entry in scheduler.Running)
            if (activeRuns.TryGetValue(entry.Id, out var live) && !live.Stopping && live.Run.Scope == scope) return live;
        for (var index = scheduler.Running.Count - 1; index >= 0; index--)
            if (activeRuns.TryGetValue(scheduler.Running[index].Id, out var live) && !live.Stopping) return live;
        return null;
    }

    private LiveRun? PrimaryLiveRunLocked()
    {
        foreach (var entry in scheduler.Running)
            if (activeRuns.TryGetValue(entry.Id, out var live)) return live;
        return null;
    }

    private bool IsStopped(Run run)
    {
        lock (gate) return activeRuns.TryGetValue(run.RequestId, out var live) && live.Stopping;
    }

    private string AllocateRequestIdLocked() => $"q{++nextRequestOrdinal}";

    private string AllocateTurnIdLocked()
    {
        var existingMax = (project.AgentThread?.Turns ?? []).Select(turn => int.TryParse(turn.Id.AsSpan(1), out var number) ? number : 0).DefaultIfEmpty().Max();
        nextTurnOrdinal = Math.Max(nextTurnOrdinal, existingMax) + 1;
        return $"t{nextTurnOrdinal}";
    }

    private void Launch(IReadOnlyList<AgentChatScheduler.Entry> entries)
    {
        if (entries.Count == 0) return;
        foreach (var entry in entries)
        {
            var cts = new CancellationTokenSource();
            bool cancelled;
            lock (gate)
            {
                preflightingIds.Add(entry.Id);
                entryCancellations[entry.Id] = cts;
                cancelled = cancelledRequestIds.Contains(entry.Id);
            }
            if (cancelled) cts.Cancel();
            _ = RunEntryAsync(entry, cts);
        }
    }

    private async Task RunEntryAsync(AgentChatScheduler.Entry entry, CancellationTokenSource cts)
    {
        try
        {
            SessionStatus? blocker = null;
            var cancelledDuringPreflight = cts.IsCancellationRequested;
            if (!cancelledDuringPreflight)
            {
                try
                {
                    if (BeforeStartAsync is { } beforeStart) await beforeStart(cts.Token);
                    blocker = await PreflightAsync(cts.Token);
                }
                catch (OperationCanceledException) { blocker = null; cancelledDuringPreflight = true; }
                catch (LlmException error) when (error.Error.Kind == LlmErrorKind.Cancelled) { blocker = null; cancelledDuringPreflight = true; }
            }

            bool wasStopping;
            lock (gate)
            {
                wasStopping = preflightStoppingIds.Remove(entry.Id) | cancelledRequestIds.Remove(entry.Id);
                preflightingIds.Remove(entry.Id);
            }

            if (wasStopping || cancelledDuringPreflight || cts.IsCancellationRequested)
            {
                string? removedTurnId = null;
                IReadOnlyList<AgentChatScheduler.Entry> nextEntries = [];
                lock (gate)
                {
                    if (pendingApproval is null && !awaitingResume)
                        nextEntries = scheduler.Stop(entry.Id);
                    else
                        scheduler.StopWithoutScheduling(entry.Id);
                    if (pendingRequests.Remove(entry.Id, out var pending)) removedTurnId = pending.TurnId;
                    resumingRuns.Remove(entry.Id);
                    entryCancellations.Remove(entry.Id);
                }
                if (removedTurnId is not null) RemovePersistedQueuedTurn(removedTurnId);
                SetPreflightStatus(new SessionStatus.Stopped());
                if (nextEntries.Count > 0)
                {
                    Launch(nextEntries);
                    RefreshStatusAndNotify();
                }
                FinishIdleIfNeeded();
                return;
            }

            if (blocker is SessionStatus.ApprovalRequired)
            {
                // The creator may have allowed spending while this probe ran.
                lock (gate)
                    if (keyApprovedThreads.Contains(ThreadIdLocked)) blocker = null;
            }

            if (blocker is not null)
            {
                string? removedTurnId = null;
                IReadOnlyList<AgentChatScheduler.Entry> nextEntries = [];
                var requeuedSaved = false;
                SessionStatus? shown = blocker;
                lock (commitGate)
                lock (gate)
                {
                    if (blocker is SessionStatus.ApprovalRequired approval)
                    {
                        if (cancelledRequestIds.Remove(entry.Id) || cts.IsCancellationRequested)
                        {
                            // Stopped while it waited for this gate: never save it for approval or keep it to resume.
                            if (pendingApproval is null && !awaitingResume)
                                nextEntries = scheduler.Stop(entry.Id);
                            else
                                scheduler.StopWithoutScheduling(entry.Id);
                            if (pendingRequests.Remove(entry.Id, out var cancelled)) removedTurnId = cancelled.TurnId;
                            resumingRuns.Remove(entry.Id);
                            shown = new SessionStatus.Stopped();
                        }
                        else if (resumingRuns.Remove(entry.Id, out var resuming))
                        {
                            resumableRun = resuming;
                            scheduler.StopWithoutScheduling(entry.Id);
                            pendingApproval ??= approval.Approval;
                        }
                        else
                        {
                            scheduler.RequeueFront(entry.Id);
                            if (PersistQueuedLocked(entry.Id))
                            {
                                requeuedSaved = true;
                                approvalRequestIds.Add(entry.Id);
                                // Keep the card already on screen so an Allow aimed at it still matches.
                                pendingApproval ??= approval.Approval;
                            }
                            else
                            {
                                // The chat can't hold it while it waits; drop it rather than keep it only in memory, and
                                // refuse it on its own line so another turn's status can't hide the reason.
                                scheduler.RemoveQueuedWithoutScheduling(entry.Id);
                                if (pendingRequests.Remove(entry.Id, out var dropped)) refusedRequests.Add(new(dropped.Request, ChatFullReason));
                                shown = null;
                                nextEntries = scheduler.Schedule();
                            }
                        }
                    }
                    else
                    {
                        if (pendingApproval is null && !awaitingResume)
                            nextEntries = scheduler.Stop(entry.Id);
                        else
                            scheduler.StopWithoutScheduling(entry.Id);
                        if (pendingRequests.Remove(entry.Id, out var pending)) removedTurnId = pending.TurnId;
                        resumingRuns.Remove(entry.Id);
                    }
                    entryCancellations.Remove(entry.Id);
                }
                if (removedTurnId is not null) RemovePersistedQueuedTurn(removedTurnId);
                if (requeuedSaved) OnChange?.Invoke();
                if (shown is not null) SetPreflightStatus(shown);
                else RefreshStatusAndNotify();
                if (nextEntries.Count > 0)
                {
                    Launch(nextEntries);
                    RefreshStatusAndNotify();
                }
                FinishIdleIfNeeded();
                return;
            }

            // Billing can turn metered between queueing and launch (a CLI switched to an API key). Re-quote and
            // hold the new amount before anything is sent; at the cap the request waits in the queue.
            var waitsAtCap = false;
            var waitingSaved = false;
            lock (commitGate)
            lock (gate)
            {
                if (!cancelledRequestIds.Contains(entry.Id) && !cts.IsCancellationRequested && !resumingRuns.ContainsKey(entry.Id) &&
                    pendingRequests.TryGetValue(entry.Id, out var requote))
                {
                    var quote = Math.Max(requote.SpendQuoteUsd, ResolveQuoteLocked(requote.Request));
                    if (quote > requote.SpendQuoteUsd)
                    {
                        pendingRequests[entry.Id] = (requote.Request, quote, requote.TurnId);
                        if (!scheduler.RaiseHold(entry.Id, quote))
                        {
                            waitsAtCap = true;
                            entryCancellations.Remove(entry.Id);
                            if (PersistQueuedLocked(entry.Id)) waitingSaved = true;
                            else
                            {
                                scheduler.RemoveQueuedWithoutScheduling(entry.Id);
                                if (pendingRequests.Remove(entry.Id, out var dropped)) refusedRequests.Add(new(dropped.Request, ChatFullReason));
                            }
                        }
                    }
                }
            }
            if (waitsAtCap)
            {
                if (waitingSaved) OnChange?.Invoke();
                RefreshStatusAndNotify();
                FinishIdleIfNeeded();
                return;
            }

            LiveRun? live = null;
            AgentTurn? transitionTurn = null;
            IReadOnlyList<AgentChatScheduler.Entry> fallbackNext = [];
            var refusedAtStart = false;
            string? refusedTurnId = null;
            lock (gate)
            {
                if (cancelledRequestIds.Remove(entry.Id) || cts.IsCancellationRequested)
                {
                    // Stopped between its check and its run: never start it.
                    refusedAtStart = true;
                    if (pendingApproval is null && !awaitingResume)
                        fallbackNext = scheduler.Stop(entry.Id);
                    else
                        scheduler.StopWithoutScheduling(entry.Id);
                    if (pendingRequests.Remove(entry.Id, out var refused)) refusedTurnId = refused.TurnId;
                    resumingRuns.Remove(entry.Id);
                    entryCancellations.Remove(entry.Id);
                }
                else if (resumingRuns.Remove(entry.Id, out var resuming))
                {
                    resuming.Stopping = false;
                    resuming.RunCancellation = cts;
                    if (project.AgentThread is { } thread)
                    {
                        var turns = thread.Turns.ToArray();
                        var idx = Array.FindIndex(turns, item => item.Id == resuming.Run.Turn.Id);
                        if (idx >= 0)
                        {
                            resuming.Run.Turn = turns[idx] with { State = AgentTurnState.Running };
                            turns[idx] = resuming.Run.Turn;
                            project = project with { AgentThread = thread with { Turns = turns } };
                            projectRevision++;
                        }
                    }
                    live = resuming;
                }
                else if (pendingRequests.Remove(entry.Id, out var pending))
                {
                    var turnId = pending.TurnId ?? AllocateTurnIdLocked();
                    var createdAt = pending.TurnId is { } persistedId
                        ? project.AgentThread?.Turns.FirstOrDefault(item => item.Id == persistedId)?.CreatedAt ?? now()
                        : now();
                    var turn = new AgentTurn(turnId, AgentTurnKind.Agent, createdAt, pending.Request,
                        LlmCatalog.WireId(connector.Id), model, "", [], AgentTurnState.Running, [], [], []);
                    if (pending.TurnId is not null) transitionTurn = turn;
                    var run = new Run(turn, AgentAimBounds.ResolveRange(pending.Request.Aim, project), entry.Id, entry.Scope);
                    live = new LiveRun(run, now(), pending.SpendQuoteUsd) { RunCancellation = cts };
                }
                else
                {
                    if (pendingApproval is null && !awaitingResume)
                        fallbackNext = scheduler.Stop(entry.Id);
                    else
                        scheduler.StopWithoutScheduling(entry.Id);
                    entryCancellations.Remove(entry.Id);
                }
                if (live is not null)
                {
                    live.Metered = AgentChatPricing.IsPaid(connector.Id, detectedCliUsesKey);
                    activeRuns[entry.Id] = live;
                }
            }

            if (transitionTurn is not null)
            {
                try { Save(transitionTurn); } catch (Exception) { }
            }

            if (refusedAtStart)
            {
                if (refusedTurnId is not null) RemovePersistedQueuedTurn(refusedTurnId);
                SetPreflightStatus(new SessionStatus.Stopped());
            }

            if (live is null)
            {
                if (fallbackNext.Count > 0)
                {
                    Launch(fallbackNext);
                    RefreshStatusAndNotify();
                }
                FinishIdleIfNeeded();
                return;
            }

            await ExecuteAsync(live, cts.Token);
        }
        finally
        {
            lock (gate) entryCancellations.Remove(entry.Id);
            cts.Dispose();
        }
    }

    private async Task ExecuteAsync(LiveRun live, CancellationToken ct)
    {
        var harness = connector.Id is ConnectorId.ClaudeCode or ConnectorId.Codex && connector is LlmConnector;
        var harnessName = connector.Id == ConnectorId.Codex ? "Codex" : "Claude Code";
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        var usage = new List<LlmUsage?>();
        LastRequestMetrics = null;
        Next = [];
        SessionStatus outcome = new SessionStatus.Stopped();
        Question? pausedOnQuestion = null;
        var resumable = false;
        var toolDiscoveryFailed = false;
        var saveFailed = false;

        try
        {
            if (!harness) Save(live.Run.Turn);
            var index = 0;
            var badReply = false;
            while (index < stepBudget || live.Run.Feedback is not null && live.Run.DidMatchRetry)
            {
                if (live.Stopping || ct.IsCancellationRequested) break;
                if (index > 0 && await PreflightAsync(ct) is { } blocker)
                {
                    if (blocker is SessionStatus.ApprovalRequired approval)
                    {
                        lock (gate) pendingApproval ??= approval.Approval;
                    }
                    outcome = blocker;
                    resumable = true;
                    Finish(live, blocker);
                    return;
                }
                Retarget(live.Run);
                lock (gate)
                {
                    foreach (var addition in live.Run.PendingSteering)
                        live.Run.Steering.Add(JsonSerializer.SerializeToNode(addition, Wire.AgentRequest));
                    live.Run.PendingSteering.Clear();
                    live.DeliveredSteerQuoteUsd += live.PendingSteerQuoteUsd;
                    live.PendingSteerQuoteUsd = 0m;
                    live.Progress = live.Run.Turn.Summary;
                    live.Step = index + 1;
                }
                RefreshStatusAndNotify();
                var expectedProposalInputs = Project;
                if (live.Stopping || ct.IsCancellationRequested) break;
                AgentChatReply reply;
                try
                {
                    RawCompletion raw;
                    if (harness) raw = await CompleteHarnessAsync(live, ct);
                    else
                    {
                        var request = await MakeRequestAsync(live.Run, ct);
                        if (live.Stopping || ct.IsCancellationRequested) break;
                        raw = await CompleteAsync(request, live, ct);
                    }
                    usage.Add(raw.Usage);
                    lock (gate) live.Usage.Add(raw.Usage);
                    if (live.Stopping || ct.IsCancellationRequested) break;
                    reply = AgentChatReply.Read(raw, harness);
                    badReply = false;
                }
                catch (LlmException error) when (!harness && error.Error.Kind == LlmErrorKind.InvalidOutput && !badReply)
                {
                    if (live.Stopping || ct.IsCancellationRequested) break;
                    badReply = true;
                    live.Run.Feedback = $"Your reply did not match agent_step: {error.Error.Reason} Reply again using the required schema.";
                    continue;
                }
                index++;
                live.Run.Feedback = null;
                live.Run.Turn = live.Run.Turn with { Summary = reply.Say };
                if (!reply.Done)
                {
                    lock (gate)
                    {
                        live.Progress = reply.Say;
                        live.Step = index;
                    }
                    RefreshStatusAndNotify();
                }
                foreach (var call in reply.Calls)
                {
                    if (live.Stopping || ct.IsCancellationRequested) break;
                    BeginActivityStep(call, live);
                    try { expectedProposalInputs = await PerformAsync(call, live.Run, expectedProposalInputs, ct) ?? expectedProposalInputs; }
                    finally { FinishActivityStep(live); }
                }
                if (live.Stopping || ct.IsCancellationRequested) break;
                Retarget(live.Run);
                if (reply.Question is { } question && !live.Run.Asked && Mode != AgentMode.Claude)
                {
                    live.Run.Asked = true;
                    pausedOnQuestion = question;
                    outcome = new SessionStatus.Waiting(question);
                    Finish(live, outcome);
                    return;
                }
                if (!reply.Done)
                {
                    if (harness) throw AgentChatPrompt.Invalid($"The {harnessName} session did not finish its turn.");
                    continue;
                }
                bool hasSteering;
                lock (gate) hasSteering = live.Run.PendingSteering.Count > 0;
                if (!harness && hasSteering && index < stepBudget) continue;
                var mismatch = AgentChatMatch.Missing(reply.Say, live.Run.Turn.Changes, live.Run.Claims);
                if (mismatch is not null && !harness && !live.Run.DidMatchRetry)
                {
                    live.Run.DidMatchRetry = true;
                    live.Run.Feedback = $"Your summary mentions {mismatch}, but no {mismatch} change was made. Fix it or correct the summary.";
                    continue;
                }
                Next = reply.Next;
                var currentProject = Project;
                var liveIds = currentProject.Edits.Clips.Select(c => c.Id).ToHashSet(StringComparer.Ordinal);
                var prior = live.Run.Checked;
                var checkedClip = prior?.ClipId is { } checkedId && liveIds.Contains(checkedId) ? checkedId : null;
                var scopedClip = live.Run.Scope.TargetClipId is { } scopeId && liveIds.Contains(scopeId) ? scopeId : null;
                var openClip = OpenClipId is { } openId && liveIds.Contains(openId) ? openId
                    : currentProject.Edits.ActiveClipId is { } activeId && liveIds.Contains(activeId) ? activeId : null;
                var clip = checkedClip ?? scopedClip ?? openClip ?? currentProject.Edits.Clips.FirstOrDefault()?.Id;
                var explicitTargets = prior?.Targets ?? [];
                var names = explicitTargets.Concat(TimelineCheck.NamedPlatforms(live.Run.Turn.Request.Text)
                    .Except(explicitTargets, StringComparer.OrdinalIgnoreCase)).ToArray();
                if (prior is null || prior.Value.Project != (currentProject with { AgentThread = null }) || explicitTargets.Count != names.Length)
                    live.Run.Turn = live.Run.Turn with { Check = null };
                if (live.Run.Turn.Check is null && clip is not null)
                {
                    try
                    {
                        var result = check is null ? HarnessTools.CheckTimeline(currentProject, clip, names, sharedRoot, projectPath)
                            : JsonNode.Parse(check(currentProject, clip, names).GetRawText());
                        if (live.Stopping || ct.IsCancellationRequested) break;
                        live.Run.Turn = live.Run.Turn with { Check = ReadCheck(result) };
                    }
                    catch (Exception) when (!ct.IsCancellationRequested) { }
                }
                if (mismatch is not null) AppendCheck(live.Run, $"Claude said it added {mismatch}, but nothing changed there.");
                if (live.Run.Refusal is not null) AppendCheck(live.Run, $"Couldn't make this change: {live.Run.Refusal}");
                outcome = new SessionStatus.Finished();
                Finish(live, outcome);
                return;
            }
            if (live.Stopping || ct.IsCancellationRequested)
            {
                outcome = new SessionStatus.Stopped();
                Finish(live, outcome);
            }
            else
            {
                outcome = new SessionStatus.Budget(stepBudget);
                resumable = true;
                Finish(live, outcome);
            }
        }
        catch (HarnessToolDiscoveryException) when (!live.Stopping && !ct.IsCancellationRequested)
        {
            toolDiscoveryFailed = true;
            outcome = new SessionStatus.Failed($"{harnessName} couldn't connect to VoxClip's tools. Try again.");
            // A request saved while it queued became a running row at launch; it did nothing, so drop it.
            var removedUnstarted = false;
            lock (commitGate)
            lock (gate)
            {
                var next = AgentTurns.RemoveUnstarted(project, live.Run.Turn.Id);
                if (!ReferenceEquals(next, project))
                {
                    project = next;
                    projectRevision++;
                    removedUnstarted = true;
                }
            }
            if (removedUnstarted) OnChange?.Invoke();
        }
        catch (Exception error)
        {
            outcome = live.Stopping || ct.IsCancellationRequested ? new SessionStatus.Stopped() : Failure(error, live.Run.Turn);
            resumable = outcome is not SessionStatus.Stopped;
            try { Finish(live, outcome); }
            catch (Exception)
            {
                saveFailed = true;
                outcome = new SessionStatus.Failed("Couldn't save the chat turn. The project and paid output are intact.");
            }
        }
        finally
        {
            long? Total(Func<LlmUsage, long?> field, bool missingAsZero = false)
            {
                var values = usage.Select(item => item is null ? null : field(item) ?? (missingAsZero ? 0L : (long?)null)).ToArray();
                return values.Length > 0 && values.All(value => value.HasValue) ? values.Sum() : null;
            }
            LastRequestMetrics = new(harness ? "session" : "step", stopwatch.ElapsedMilliseconds, usage.Count,
                Total(item => item.Input), Total(item => item.Output),
                Total(item => item.CacheRead, missingAsZero: true), Total(item => item.CacheWrite, missingAsZero: true),
                InputIncludesCache: connector.Id == ConnectorId.Codex);

            IReadOnlyList<AgentChatScheduler.Entry> nextEntries = [];
            bool shouldLaunchNext = false;
            var steeringSaved = false;
            lock (commitGate)
            lock (gate)
            {
                activeRuns.Remove(live.Run.RequestId);
                live.EndedAt = now();
                live.ActiveStep = null;
                live.ThoughtSummary = "";
                live.RunCancellation = null;

                if (activeRuns.Count == 0)
                {
                    if (toolDiscoveryFailed)
                    {
                        lastActivityTurnId = null;
                        lastActivityStartedAt = null;
                        lastActivityEndedAt = null;
                        lastFinishedSteps = [];
                    }
                    else
                    {
                        lastActivityTurnId = live.Run.Turn.Id;
                        lastActivityStartedAt = live.StartedAt;
                        lastActivityEndedAt = live.EndedAt;
                        lastFinishedSteps = live.FinishedSteps;
                    }
                }

                if (pausedOnQuestion is not null)
                {
                    live.PendingQuestion = pausedOnQuestion;
                    pausedRuns[live.Run.RequestId] = live;
                    lastTerminalStatus = outcome;
                    nextEntries = scheduler.Pause(live.Run.RequestId, live.ChargedUsd);
                    live.ChargedUsd = 0m;
                    // Pausing released the holds of steers not yet sent; they ride along with the answer's reply.
                    live.PendingSteerQuoteUsd = 0m;
                    shouldLaunchNext = nextEntries.Count > 0;
                }
                else
                {
                    if (resumable && !saveFailed) resumableRun = live;
                    var undelivered = live.Run.PendingSteering.ToArray();
                    var droppedSteering = new List<AgentRequest>();
                    live.Run.PendingSteering.Clear();
                    if (undelivered.Length > 0 && outcome is not SessionStatus.Stopped)
                    {
                        for (var idx = undelivered.Length - 1; idx >= 0; idx--)
                        {
                            var open = OpenClipIdLocked;
                            var stamped = undelivered[idx] with { Aim = undelivered[idx].Aim ?? live.Run.Turn.Request.Aim ?? AgentAim.Clip(open) };
                            var scope = AgentChatScope.Resolve(stamped, project, open);
                            var quote = ResolveQuoteLocked(stamped);
                            var reqId = AllocateRequestIdLocked();
                            pendingRequests[reqId] = (stamped, quote, null);
                            scheduler.EnqueueFrontWithoutScheduling(new(reqId, scope, quote));
                            if (PersistQueuedLocked(reqId)) steeringSaved = true;
                            else
                            {
                                scheduler.RemoveQueuedWithoutScheduling(reqId);
                                pendingRequests.Remove(reqId);
                                droppedSteering.Insert(0, undelivered[idx]);
                            }
                        }
                    }
                    // Steering the chat can't hold is refused on its own line, not in this turn's status.
                    refusedRequests.AddRange(droppedSteering.Select(item => new RefusedRequest(item, ChatFullReason)));
                    lastTerminalStatus = outcome;
                    // A stopped turn still pays for the replies it already got.
                    nextEntries = scheduler.Finish(live.Run.RequestId, live.ChargedUsd);
                    live.ChargedUsd = 0m;
                    shouldLaunchNext = nextEntries.Count > 0 && pendingApproval is null;
                }
            }

            if (steeringSaved) OnChange?.Invoke();
            // Notify terminal state before launching the next queued turn so sequential announcements fire in order.
            RefreshStatusAndNotify();
            if (shouldLaunchNext)
            {
                Launch(nextEntries);
                RefreshStatusAndNotify();
            }
            FinishIdleIfNeeded();
        }
    }

    private sealed class HarnessToolDiscoveryException : Exception { }

    private async Task<RawCompletion> CompleteHarnessAsync(LiveRun live, CancellationToken ct)
    {
        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var turnToken = cancellation.Token;
        var context = SynchronizationContext.Current;
        var snapshot = Project;
        var projectId = snapshot.Id;
        var tools = HarnessToolDefinition.AgentTools;
        var names = tools.ToDictionary(pair => pair.Value, pair => pair.Key);
        var rpc = new HarnessRpc(tools, HarnessToolDefinition.McpDefinitions(sharedRoot),
            "Read the open VoxClip project. Only the creator can spend, export, or post.", Dispatch);
        using var host = new HarnessHttp(rpc);
        lock (gate)
        {
            live.ActiveHarness = host;
            live.HarnessCancellation = cancellation;
        }
        try
        {
            bool keyApproved;
            string instruction;
            lock (gate)
            {
                keyApproved = keyApprovedThreads.Contains(ThreadIdLocked);
                instruction = prompt.HarnessInstruction(live.Run.Turn, History(live.Run.Turn.Id), AimContext(live.Run), live.Run.Steering,
                    ReviewLevel, ModeLocked == AgentMode.Claude, project.StyleKit);
            }
            var request = new LlmRequest(LlmFeature.AgentChat, prompt.HarnessSystem, null, instruction, "agent_turn",
                prompt.HarnessSchema, 4096, effort, TimeSpan.FromSeconds(120), null, "agent-chat-session-v1")
                { AgentChatKeyApproved = keyApproved, HarnessConnection = host.Connection };
            var answer = await SendWithThoughtsAsync(request, live, turnToken);
            if (!rpc.HasListedTools) throw new HarnessToolDiscoveryException();
            return answer;
        }
        finally
        {
            host.Dispose();
            cancellation.Cancel();
            lock (gate)
            {
                live.ActiveHarness = null;
                live.HarnessCancellation = null;
            }
        }

        Task<HarnessResult> Dispatch(HarnessTool tool, JsonElement arguments, CancellationToken callToken)
        {
            if (context is null || context == SynchronizationContext.Current) return InvokeAsync(tool, arguments, callToken);
            var posted = new TaskCompletionSource<HarnessResult>(TaskCreationOptions.RunContinuationsAsynchronously);
            context.Post(async _ =>
            {
                try { posted.SetResult(await InvokeAsync(tool, arguments, callToken)); }
                catch (Exception error) { posted.SetException(error); }
            }, null);
            return posted.Task;
        }

        async Task<HarnessResult> InvokeAsync(HarnessTool tool, JsonElement arguments, CancellationToken callToken)
        {
            using var linked = CancellationTokenSource.CreateLinkedTokenSource(turnToken, callToken);
            if (live.Stopping || linked.IsCancellationRequested || Project.Id != projectId)
                throw new HarnessException("This chat request is no longer open.");
            var args = arguments.ValueKind switch
            {
                JsonValueKind.Undefined => new JsonObject(),
                JsonValueKind.Object => JsonNode.Parse(arguments.GetRawText())!.AsObject(),
                _ => throw new HarnessException("The tool expects object arguments.")
            };
            var call = new AgentChatReply.Call(names[tool], args);
            BeginActivityStep(call, live);
            lock (gate)
            {
                live.Progress = live.Run.Turn.Summary;
                live.Step = live.FinishedSteps.Length + 1;
            }
            RefreshStatusAndNotify();
            try
            {
                var count = live.Run.Results.Count;
                snapshot = await PerformAsync(call, live.Run, snapshot, linked.Token, advanceOnRead: true) ?? snapshot;
                linked.Token.ThrowIfCancellationRequested();
                if (live.Run.Results.Count == count) throw new HarnessException("This chat request is no longer open.");
                var result = live.Run.Results[^1]!;
                var output = result["result"]!.AsObject();
                if (result["ok"]?.GetValue<bool>() != true)
                    throw new HarnessException(AgentChatPrompt.String(output["refusal"]) ?? AgentChatPrompt.Text(output));
                var frames = tool == HarnessTool.ReadFrames ? live.Run.Images.Select(image => new HarnessFrame(0, 0, Convert.ToBase64String(image.Data))).ToArray() : null;
                return new HarnessResult(output.DeepClone().AsObject(), frames);
            }
            finally { FinishActivityStep(live); }
        }
    }

    private async Task<RawCompletion> CompleteAsync(LlmRequest request, LiveRun live, CancellationToken ct)
    {
        lock (gate) live.ActiveStep = new(0, null, "connector", null, now());
        RefreshStatusAndNotify();
        try { return await CompleteWithRetriesAsync(request, live, ct); }
        finally
        {
            lock (gate) live.ActiveStep = null;
            RefreshStatusAndNotify();
        }
    }

    private async Task<RawCompletion> CompleteWithRetriesAsync(LlmRequest request, LiveRun live, CancellationToken ct)
    {
        foreach (var seconds in new[] { 2, 8, 30 })
        {
            try { return await SendWithThoughtsAsync(request, live, ct); }
            catch (LlmException error) when (error.Error.Kind is LlmErrorKind.Network or LlmErrorKind.Timeout)
            {
                if (live.Stopping) throw new OperationCanceledException();
                await delay(TimeSpan.FromSeconds(seconds), ct);
                if (live.Stopping) throw new OperationCanceledException();
            }
        }
        return await SendWithThoughtsAsync(request, live, ct);
    }

    private async Task<RawCompletion> SendWithThoughtsAsync(LlmRequest request, LiveRun live, CancellationToken ct)
    {
        var attempt = new object();
        lock (gate) live.ThoughtAttempt = attempt;
        var context = SynchronizationContext.Current;
        try { return await connector.SendAsync(request with { OnThought = PublishAsync }, model, ct); }
        finally
        {
            bool cleared;
            lock (gate)
            {
                live.ThoughtAttempt = null;
                cleared = live.ThoughtSummary.Length > 0;
                if (cleared) live.ThoughtSummary = "";
            }
            if (cleared) RefreshStatusAndNotify();
        }

        void Publish(string text)
        {
            bool changed = false;
            lock (gate)
            {
                if (live.ThoughtAttempt != attempt || live.Stopping || ct.IsCancellationRequested) return;
                var summary = text.Trim();
                if (summary.Length > 600) summary = summary[..600];
                if (summary.Length == 0 || summary == live.ThoughtSummary) return;
                live.ThoughtSummary = summary;
                changed = true;
            }
            if (changed) RefreshStatusAndNotify();
        }

        ValueTask PublishAsync(string text)
        {
            if (context is null || context == SynchronizationContext.Current) { Publish(text); return ValueTask.CompletedTask; }
            var posted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            context.Post(_ =>
            {
                try { Publish(text); posted.SetResult(); }
                catch (Exception error) { posted.SetException(error); }
            }, null);
            return new ValueTask(posted.Task);
        }
    }

    private SessionStatus Failure(Exception error, AgentTurn turn) => (error as LlmException)?.Error.Kind switch
    {
        LlmErrorKind.ModelNotFound => new SessionStatus.ModelUnavailable(((LlmException)error).Error.Model ?? model),
        LlmErrorKind.InvalidOutput => new SessionStatus.Failed(connector.Id == ConnectorId.Codex
            ? "Codex's reply couldn't be read. What's done is pending." : "Claude's reply couldn't be read. What's done is pending."),
        LlmErrorKind.Network or LlmErrorKind.Timeout or LlmErrorKind.CliNetworkUnreachable
            when turn.WasKept != true && turn.Changes.Any(change => change.State == AgentChangeState.Applied) =>
                new SessionStatus.Failed($"Couldn't reach {LlmCatalog.WireId(connector.Id)}. Your proposal is waiting for review."),
        LlmErrorKind.Network or LlmErrorKind.Timeout => new SessionStatus.Failed($"Couldn't reach {LlmCatalog.WireId(connector.Id)}. Nothing changed in this step."),
        LlmErrorKind.Cancelled => new SessionStatus.Stopped(),
        _ => new SessionStatus.Failed("The chat step failed. The project and paid output are intact.")
    };

    private async Task<SessionStatus?> PreflightAsync(CancellationToken ct)
    {
        if (connector.Id is not (ConnectorId.ClaudeCode or ConnectorId.Codex or ConnectorId.Anthropic or ConnectorId.OpenAI))
            return new SessionStatus.Unavailable(new ConnectorStatus.Unavailable("This connector isn't available for agent chat."));
        var availability = await connector.GetStatusAsync(ct);
        if (availability is not ConnectorStatus.Ready) return new SessionStatus.Unavailable(availability);
        var usesKey = connector.Id is ConnectorId.ClaudeCode or ConnectorId.Codex ? AgentChatApproval.UsesKey(connector.KnownCliAuthMethod, connector.Id) : true;
        if (usesKey is null) return new SessionStatus.Unavailable(new ConnectorStatus.Unavailable("VoxClip couldn't tell how this connector is signed in."));
        lock (gate)
        {
            if (connector.Id is ConnectorId.ClaudeCode or ConnectorId.Codex) detectedCliUsesKey = usesKey;
            return usesKey == true && !keyApprovedThreads.Contains(ThreadIdLocked) ? new SessionStatus.ApprovalRequired(new(connector.Id, model, estimatedUSD, ThreadIdLocked)) : null;
        }
    }

    private void Finish(LiveRun live, SessionStatus outcome)
    {
        var currentMode = Mode;
        var state = outcome switch
        {
            SessionStatus.Finished => currentMode == AgentMode.Claude || (live.Run.Turn.Changes.Count == 0 && live.Run.Turn.Offers.Count == 0) ? AgentTurnState.Kept : AgentTurnState.Pending,
            SessionStatus.Waiting => live.Run.Turn.Changes.Count == 0 ? AgentTurnState.Running : AgentTurnState.Pending,
            SessionStatus.Failed or SessionStatus.ModelUnavailable => live.Run.Turn.Changes.Count == 0 ? AgentTurnState.Failed : AgentTurnState.Partial,
            _ => AgentTurnState.Stopped
        };
        live.Run.Turn = live.Run.Turn with { State = state, CompletedAt = outcome is SessionStatus.Finished ? now() : null };
        // Paid chat output counts against the same video budget as other AI jobs, and the bought event
        // lets a reopened editor count it again.
        AgentEvent[] charged = [];
        var chargeUsd = 0m;
        if (live.Metered)
        {
            LlmUsage?[] usage;
            decimal quote;
            lock (gate)
            {
                usage = live.Usage.ToArray();
                live.Usage.Clear();
                // Unknown usage falls back to the quotes of work actually sent, never a steer still waiting.
                quote = live.SpendQuoteUsd + live.DeliveredSteerQuoteUsd;
                live.DeliveredSteerQuoteUsd = 0m;
            }
            var charge = AgentChatPricing.ChatChargeUsd(usage, connector.Id, model, sharedRoot, quote);
            if (charge > 0m)
            {
                chargeUsd = charge;
                live.ChargedUsd += charge;
                var amount = charge.ToString("0.00##########################", System.Globalization.CultureInfo.InvariantCulture);
                charged = [new(AgentEventKind.Bought, $"Bought: {ChatChargeLabel} · ${amount}", ChatChargeLabel, now())];
            }
        }
        try { Save(live.Run.Turn, appendingEvents: charged); }
        catch (Exception) when (chargeUsd > 0m)
        {
            // The checkpoint was refused (the chat may be at its size cap), but the charge was made: keep it durable.
            var recorded = false;
            lock (commitGate)
            lock (gate)
            {
                try
                {
                    project = AgentTurns.RecordEvictedSpend(project, chargeUsd);
                    projectRevision++;
                    recorded = true;
                }
                catch (Exception) { }
            }
            if (recorded) OnChange?.Invoke();
            throw;
        }
    }

    internal const string ChatChargeLabel = "Chat reply";

    public const string ChatFullReason = "This chat is full. Start a new chat or remove queued requests.";

    /// <summary>A request refused after <see cref="SendAsync"/> returned, as when its preflight can't save it while it
    /// waits. The app shows the reason on that request's own composer line and restores its text; it never shares a status
    /// with other turns.</summary>
    public sealed record RefusedRequest(AgentRequest Request, string Reason);

    private readonly List<RefusedRequest> refusedRequests = [];

    /// <summary>The requests refused since the last call, oldest first.</summary>
    public IReadOnlyList<RefusedRequest> TakeRefusedRequests()
    {
        lock (gate)
        {
            var taken = refusedRequests.ToArray();
            refusedRequests.Clear();
            return taken;
        }
    }

    /// Saves a queued row for a request waiting in the queue. False means the chat can't hold it.
    private bool PersistQueuedLocked(string requestId)
    {
        if (!pendingRequests.TryGetValue(requestId, out var pending)) return false;
        if (pending.TurnId is not null) return true;
        var turnId = AllocateTurnIdLocked();
        var queuedTurn = new AgentTurn(turnId, AgentTurnKind.Agent, now(), pending.Request,
            LlmCatalog.WireId(connector.Id), model, "", [], AgentTurnState.Queued, [], [], []);
        try { RecordLocked(queuedTurn); }
        catch (Exception) { return false; }
        pendingRequests[requestId] = (pending.Request, pending.SpendQuoteUsd, turnId);
        return true;
    }

    private void RecordLocked(AgentTurn turn)
    {
        var thread = project.AgentThread ?? new AgentThread(ThreadIdLocked, ModeLocked, []);
        project = AgentTurns.Record(turn, project with { AgentThread = thread }, thread.Id);
        projectRevision++;
    }

    private ClipProject? Save(AgentTurn turn, ClipProject? candidate = null, bool appliedProposal = false,
        IReadOnlyList<AgentEvent>? appendingEvents = null)
    {
        ClipProject previous;
        ClipProject checkpoint;
        ClipProject? saved;
        lock (commitGate)
        {
            var saveProposal = appliedProposal ? SaveProposal : null;
            lock (gate)
            {
                var basis = candidate ?? project;
                var thread = basis.AgentThread ?? new AgentThread(ThreadIdLocked, ModeLocked, []);
                if (thread.Turns.FirstOrDefault(existing => existing.Id == turn.Id) is { } current)
                {
                    var offers = current.Offers.ToDictionary(offer => offer.Id);
                    turn = turn with { Events = current.Events, Offers = turn.Offers.Select(offer => offers.GetValueOrDefault(offer.Id) ?? offer).ToArray() };
                }
                if (appendingEvents is { Count: > 0 }) turn = turn with { Events = [.. turn.Events, .. appendingEvents] };
                previous = project;
                checkpoint = AgentTurns.Record(turn, basis with { AgentThread = thread }, thread.Id);
                if (saveProposal is null)
                {
                    project = checkpoint;
                    projectRevision++;
                }
            }
            if (saveProposal is not null)
            {
                saved = saveProposal(checkpoint);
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
                    else if (ReferenceEquals(project, checkpoint))
                    {
                        project = previous;
                        projectRevision++;
                    }
                }
            }
            else
            {
                saved = checkpoint;
            }
        }
        OnChange?.Invoke();
        return saved;
    }

    private AgentMode Mode { get { lock (gate) return ModeLocked; } }
    private AgentMode ModeLocked => project.AgentThread?.Mode ?? defaultMode;
    private string ThreadIdLocked => project.AgentThread?.Id ?? $"agent-{project.Id}";
    private string? OpenClipId { get { lock (gate) return OpenClipIdLocked; } }
    private string? OpenClipIdLocked => LiveContext.ClipId ?? project.Edits.Clips.FirstOrDefault(clip => clip.Selected)?.Id;

    private void SetPreflightStatus(SessionStatus value)
    {
        lock (gate)
        {
            if (activeRuns.Count == 0)
            {
                lastActivityTurnId = null;
                lastActivityStartedAt = null;
                lastActivityEndedAt = null;
                lastFinishedSteps = [];
            }
            lastTerminalStatus = value;
        }
        RefreshStatusAndNotify();
    }

    private void RefreshStatusAndNotify()
    {
        lock (gate)
        {
            if (PrimaryLiveRunLocked() is { } primary)
                status = new SessionStatus.Running(primary.Progress, primary.Step);
            else if (pendingApproval is not null)
                status = new SessionStatus.ApprovalRequired(pendingApproval);
            else if (SnapshotOpenQuestionsLocked().FirstOrDefault() is { } firstQuestion)
                status = new SessionStatus.Waiting(firstQuestion.Question);
            else
                status = lastTerminalStatus;
        }
        OnChange?.Invoke();
    }

    private void FinishIdleIfNeeded()
    {
        TaskCompletionSource[]? waiters = null;
        List<TaskCompletionSource>? readyEntries = null;
        lock (gate)
        {
            if (entryWaiters.Count > 0)
            {
                for (var idx = entryWaiters.Count - 1; idx >= 0; idx--)
                {
                    var waiter = entryWaiters[idx];
                    var active = waiter.Cancelled
                        ? IsEntryRunningLocked(waiter.RequestId)
                        : IsScopeRunningLocked(waiter.Scope, waiter.RequestId);
                    if (!active)
                    {
                        readyEntries ??= [];
                        readyEntries.Add(waiter.Completion);
                        entryWaiters.RemoveAt(idx);
                    }
                }
            }
            if (!IsRunningLocked && idleWaiters.Count > 0)
            {
                waiters = [.. idleWaiters];
                idleWaiters.Clear();
            }
        }
        if (readyEntries is not null)
            foreach (var completion in readyEntries) completion.TrySetResult();
        if (waiters is not null)
            foreach (var waiter in waiters) waiter.TrySetResult();
    }

    private void BeginActivityStep(AgentChatReply.Call call, LiveRun live)
    {
        HarnessTool? kind = HarnessToolDefinition.AgentTools.TryGetValue(call.Tool, out var tool) ? tool : null;
        var target = ClipTarget(call.Args);
        if (kind == HarnessTool.ProposeTimeline && call.Args["timelines"] is JsonArray timelines)
        {
            var targets = timelines.OfType<JsonObject>().Select(ClipTarget).OfType<string>().Distinct(StringComparer.Ordinal).Take(2).ToArray();
            target = targets.Length == 1 ? targets[0] : null;
        }
        lock (gate) live.ActiveStep = new(live.FinishedSteps.Length + 1, kind, call.Tool, target, now());
        RefreshStatusAndNotify();
    }

    private static string? ClipTarget(JsonObject arguments) =>
        arguments["clipId"] is JsonValue clip && clip.TryGetValue<string>(out var id) ? id : null;

    private void FinishActivityStep(LiveRun live)
    {
        lock (gate)
        {
            if (live.ActiveStep is not { } step) return;
            live.FinishedSteps = live.FinishedSteps.Add(new(step, now()));
            live.ActiveStep = null;
        }
        RefreshStatusAndNotify();
    }

    private static void AppendCheck(Run run, string line) => run.Turn = run.Turn with { Check = new(false, [.. run.Turn.Check?.Lines ?? [], line]) };

    private void Retarget(Run run, bool publish = true)
    {
        AgentAim? aim;
        ClipProject snapshot;
        lock (gate)
        {
            aim = run.PendingSteering.LastOrDefault(addition => addition.Aim is not null)?.Aim;
            if (aim is null || aim == run.Turn.Request.Aim) return;
            snapshot = project;
        }
        run.Turn = run.Turn with { Request = run.Turn.Request with { Aim = aim } };
        run.Range = AgentAimBounds.ResolveRange(aim, snapshot);
        if (publish) Save(run.Turn);
    }

    private JsonNode AimContext(Run run) =>
        run.Range?.Context ?? AgentAimContext.Build(run.Turn.Request.Aim ?? AgentAim.Clip(run.Scope.TargetClipId ?? OpenClipId), Project);

    public AgentReviewLevel ReviewLevel { get; set; } = AgentReviewLevel.Balanced;

    private async Task<LlmRequest> MakeRequestAsync(Run run, CancellationToken ct)
    {
        var snapshot = Project;
        var message = run.Turn.Request with { StyleKit = run.Turn.Request.StyleKit ?? snapshot.StyleKit };
        var digest = await DigestAsync(run, ct);
        bool keyApproved;
        lock (gate) keyApproved = keyApprovedThreads.Contains(ThreadIdLocked);
        var instruction = prompt.Instruction(digest, History(run.Turn.Id), message,
            AimContext(run), run.Results, run.Steering, run.Feedback, ReviewLevel, Mode == AgentMode.Claude);
        return new(LlmFeature.AgentChat, prompt.System, null, instruction, prompt.SchemaName, prompt.Schema, 4096,
            effort, TimeSpan.FromSeconds(120), null, "agent-chat-v3") { Images = run.Images, AgentChatKeyApproved = keyApproved };
    }
}
