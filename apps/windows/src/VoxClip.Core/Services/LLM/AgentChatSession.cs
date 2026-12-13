#pragma warning disable CS1591
using System.Collections.Immutable;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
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
                    ApprovalBanner = ApprovalBannerLocked,
                    NeededApproval = NeededApprovalLocked,
                };
            }
            return new(status, lastActivityTurnId, lastActivityStartedAt, lastActivityEndedAt, null, lastFinishedSteps, visible)
            {
                ThoughtSummary = string.Empty,
                RunningTurns = running,
                QueuedTurns = queued,
                PausedQuestions = questions,
                StoppableRequestCount = StoppableRequestCountLocked,
                ApprovalBanner = ApprovalBannerLocked,
                NeededApproval = NeededApprovalLocked,
            };
        }
    }

    private readonly AgentChatWorkers agentWorkers;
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
    private Context liveContext = new();
    /// <summary>The editor's live context (open clip, playhead, cap left), read at each admission and step, never cached from
    /// the last send (#112). It runs on whichever thread reads it, so it must be safe to call from any thread. Without a reader
    /// the session uses the context it was given.</summary>
    public Func<Context>? ReadLiveContext { get; set; }
    public Context LiveContext
    {
        get => ReadLiveContext?.Invoke() ?? liveContext;
        set => liveContext = value;
    }
    public Action? OnChange { get; set; }
    public Func<ClipProject, ClipProject?>? SaveProposal { get; set; }
    /// <summary>Runs before each request's preflight, however it started (send, queue, budget, answer, resume). The app takes
    /// the project's AI lease here or waits for it inline; a Stop cancels the wait like any preflight.</summary>
    public Func<CancellationToken, Task>? BeforeStartAsync { get; set; }
    /// <summary>
    /// The creator's learnings (#113). When set, each request carries the skills and recent decisions, and a valid
    /// <c>learn</c> offer on a finished turn is added here. Null sends neither and drops every offer.
    /// </summary>
    public LearningsStore? Learnings { get; set; }

    private readonly string sharedRoot;
    // The pinned binding's connector and settings, or the latest busy period's while idle (#112).
    private ILlmConnector connector;
    private string model;
    private Effort effort;
    private readonly int stepBudget;
    private AgentMode defaultMode;
    private readonly string? projectPath;
    private readonly string? cache;
    private readonly Func<string, IReadOnlyList<double>, CancellationToken, IReadOnlyList<HarnessFrame>>? decodeFrames;
    public Func<AgentAim, CancellationToken, Task<LlmImage?>>? MarkedFrame { get; set; }
    /// <summary>Called when a queued message or steer goes out without its mark because the marked frame was cut meanwhile; the
    /// composer then asks the creator to mark it again.</summary>
    public Action? MarkCut { get; set; }
    /// <summary>Called when more marked messages go out in one request than it can carry pictures for; the rest go as their
    /// positions, and the composer says so.</summary>
    public Action? PicturesCapped { get; set; }
    /// <summary>The most marked pictures one request carries (ADR-R48).</summary>
    public const int MaxMarkPictures = 3;
    private readonly HarnessMusicLibrary? music;
    private readonly Func<ClipProject, string, IReadOnlyList<string>, JsonElement>? check;
    private readonly Func<DateTimeOffset> now;
    private readonly Func<TimeSpan, CancellationToken, Task> delay;
    private readonly AgentChatPrompt prompt;
    private (decimal Minimum, decimal Maximum)? estimatedUSD;
    /// <summary>Spending approval, kept per thread and binding (#112): allowing one connector never allows another.</summary>
    private readonly HashSet<string> keyApprovedBindings = new(StringComparer.Ordinal);
    /// <summary>The app's provider, read only at the idle → busy edge, under <c>gate</c> (#112).</summary>
    private readonly Func<AgentChatProvision> provider;
    private AgentChatBinding? binding;
    /// <summary>The binding of the latest busy period, null until the first one: what the last check's status was about
    /// (#112).</summary>
    private AgentChatBinding? lastBinding;
    // The newest check of each connector and CLI path (#112): a check of one agent never replaces or hides another's.
    private readonly Dictionary<string, CheckedBilling> checkedBillings = new(StringComparer.Ordinal);

    /// <summary>The binding pinned for the current busy period; null while idle (#112). While busy the app shows it.</summary>
    public AgentChatBinding? Binding { get { lock (gate) return binding; } }

    /// <summary>The binding of the latest busy period, null until the first one: what the last check's status was about
    /// (#112). Its billing is what <see cref="CheckedBillingFor"/> found for its connector and CLI path.</summary>
    public AgentChatBinding? LastBinding { get { lock (gate) return lastBinding; } }

    /// <summary>What the latest check found a binding's billing to be (#112): its connector, key and CLI path, the label, its
    /// number on <see cref="NextBillingRecency"/>, and whether it bills to a key (null when the check couldn't tell), so the
    /// app can weigh it against its own probe of that connector and CLI path and a priced prepare's finding. Billing isn't
    /// part of the key.</summary>
    public sealed record CheckedBilling(ConnectorId Connector, string Key, string Label, long Sequence, string CliPath = "", bool? UsesKey = null);

    private long billingRecency;

    /// <summary>The one recency counter for billing (#112): every check here and every completed sign-in probe the app records
    /// takes the next number, so the newer of the two decides what a connector and CLI path bill to.</summary>
    public long NextBillingRecency() => Interlocked.Increment(ref billingRecency);

    private readonly Dictionary<string, long> neededApprovals = new(StringComparer.Ordinal);

    /// <summary>A priced prepare found <paramref name="binding"/> billed to a key that this thread hasn't allowed (#112). The
    /// app's lookup offers Allow for that exact binding until a newer probe or check says otherwise.</summary>
    public void NoteNeedsApproval(AgentChatBinding binding)
    {
        var at = NextBillingRecency();
        lock (gate) neededApprovals[binding.Key] = at;
    }

    /// <summary>When a priced prepare last found the binding with <paramref name="key"/> needs approval, or null.</summary>
    public long? NeedsApprovalRecency(string key)
    {
        lock (gate) return neededApprovals.TryGetValue(key, out var at) ? at : null;
    }

    /// <summary>The recency number of the newest check of any agent, 0 before one (#112): the app reads it to tell that a
    /// sign-in answer changed.</summary>
    public long LatestCheckSequence { get { lock (gate) return checkedBillings.Count == 0 ? 0 : checkedBillings.Values.Max(check => check.Sequence); } }

    /// <summary>What the newest check of <paramref name="connector"/> at <paramref name="cliPath"/> found, or null before one
    /// classified it (#112).</summary>
    public CheckedBilling? CheckedBillingFor(ConnectorId connector, string cliPath)
    {
        lock (gate) return checkedBillings.GetValueOrDefault($"{connector}:{cliPath}");
    }

    private AgentRequest? failedRequest;
    /// <summary>The request whose run produced the failure the status shows, for Try Again (#112); null without one.</summary>
    public AgentRequest? FailedRequest { get { lock (gate) return lastTerminalStatus is SessionStatus.Failed ? failedRequest : null; } }

    /// <summary>Whether the thread allowed metered billing for the busy period's own binding, which its requests run on
    /// (#112).</summary>
    private bool KeyApprovedLocked => binding is { } pinned && IsApprovedLocked(pinned);

    private bool IsApprovedLocked(AgentChatBinding approved) => keyApprovedBindings.Contains(ApprovalKeyLocked(approved.Key));

    /// <summary>Spending approval (#112), its one owner: whether this thread allowed metered billing for this binding. The
    /// chat's checks pass the pinned binding; the app passes the binding it shows for a learning or a skill draft.</summary>
    public bool IsApproved(AgentChatBinding approved) { lock (gate) return IsApprovedLocked(approved); }

    /// <summary>Allow for this thread, for one exact binding (#112): a priced action's own inline Allow. When the banner holds
    /// the thread for this same binding, the one release (<see cref="ReleaseApprovalLocked"/>) runs first, and its refusal,
    /// when the agent changed, is returned for the row to show. Either way the action's own binding is then approved, so its
    /// price can follow. An Allow for any other binding only approves that binding: it never releases held work.</summary>
    public string? Allow(AgentChatBinding binding)
    {
        string? refusal = null;
        IReadOnlyList<AgentChatScheduler.Entry> started = [];
        lock (gate)
        {
            if (approvalNeeded is { } held && held.BindingKey == binding.Key) refusal = ReleaseApprovalLocked(held, out started);
            keyApprovedBindings.Add(ApprovalKeyLocked(binding.Key));
        }
        Launch(started);
        RefreshStatusAndNotify();
        return refusal;
    }

    /// <summary>The pinned connector while busy (#112), for a request the app sends on the busy period's agent.</summary>
    public ILlmConnector? PinnedConnector { get { lock (gate) return IsBusyLocked && binding is not null ? connector : null; } }

    private string ApprovalKeyLocked(string bindingKey) => ThreadIdLocked + "\n" + bindingKey;

    private readonly AgentChatScheduler scheduler;
    private int nextRequestOrdinal;
    private int nextTurnOrdinal;
    private readonly Dictionary<string, (AgentRequest Request, string? TurnId)> pendingRequests = new(StringComparer.Ordinal);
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
    /// <summary>Turns a check stopped at a step boundary because the thread needed spending approval, in the order they
    /// stopped. Allow resumes them before the queue runs (#112).</summary>
    private readonly List<LiveRun> approvalStoppedRuns = [];
    private readonly HashSet<string> preflightingIds = new(StringComparer.Ordinal);
    private readonly HashSet<string> preflightStoppingIds = new(StringComparer.Ordinal);
    /// <summary>Requests the composer's Stop caught before they started (#112). Stop holds the queue and never loses input,
    /// so the settle path sends each back to the held queue; a caller's own cancellation isn't Stop and drops its request.</summary>
    private readonly HashSet<string> stopHeldIds = new(StringComparer.Ordinal);
    /// <summary>Moved on by the composer's Stop and by Close, and by nothing else (#112). Every chat work unit carries the
    /// epoch of the creator action that authorized it (<c>entryEpochs</c> while it waits, is promoted, checks or resumes;
    /// <c>LiveRun.Epoch</c> once it runs), and the one gate, <see cref="PassesGateLocked"/>, lets it go on only while that
    /// epoch is current. <c>stopHeldIds</c> stays beside it: the epoch can't tell a Stop-cancelled check from its caller's own
    /// cancellation, and Run on may have re-stamped the entry since.</summary>
    private long stopEpoch;
    private readonly Dictionary<string, long> entryEpochs = new(StringComparer.Ordinal);
    /// <summary>Checks registered inside the critical section that promoted them and not started yet (#112): Launch starts
    /// each once, after the caller's notification. The source is the launch's identity.</summary>
    private readonly Dictionary<string, CancellationTokenSource> pendingLaunches = new(StringComparer.Ordinal);
    private readonly Dictionary<string, CancellationTokenSource> entryCancellations = new(StringComparer.Ordinal);
    // Requests stopped while in neither preflight nor a live run; they must never start.
    private readonly HashSet<string> cancelledRequestIds = new(StringComparer.Ordinal);
    private readonly Dictionary<string, CancellationTokenRegistration> requestBindings = new(StringComparer.Ordinal);
    private AgentChatApproval? approvalNeededValue;
    /// <summary>The thread's spending approval (#112): a check found metered billing on this unapproved thread. While it is
    /// set nothing new starts: queued requests stay ordinary saved rows and run in order after Allow.</summary>
    private AgentChatApproval? approvalNeeded
    {
        get => approvalNeededValue;
        set { approvalNeededValue = value; SyncPromotionHoldLocked(); }
    }

    private void SyncPromotionHoldLocked() => scheduler.HoldsPromotion = approvalNeededValue is not null || awaitingResumeValue;

    /// <summary>Whether any work waits for the thread's approval: a queued request, an open question, or a turn its check
    /// stopped.</summary>
    // A turn that published its approval stop counts until it registers (#112), so no refresh meanwhile ends the hold.
    private bool HasApprovalWaitersLocked => scheduler.Queued.Count > 0 || pausedRuns.Count > 0 || approvalStoppedRuns.Count > 0 ||
        activeRuns.Values.Any(item => item.WaitsForApproval);

    private AgentChatApproval? NeededApprovalLocked =>
        approvalNeeded is { } needed && !keyApprovedBindings.Contains(ApprovalKeyLocked(needed.BindingKey)) && HasApprovalWaitersLocked ? needed : null;

    private AgentChatApproval? ApprovalBannerLocked => NeededApprovalLocked;

    /// <summary>The approval the thread needs while work waits for it (#112).</summary>
    public AgentChatApproval? NeededApproval { get { lock (gate) return NeededApprovalLocked; } }

    /// <summary>The one inline approval banner, derived from state: the thread needs approval while work waits for it. Not Now
    /// ends the hold, so the banner goes with it (#112).</summary>
    public AgentChatApproval? ApprovalBanner { get { lock (gate) return ApprovalBannerLocked; } }

    /// <summary>A check found metered billing on this unapproved thread: nothing new starts until Allow (#112).</summary>
    private void AwaitApprovalLocked(AgentChatApproval approval)
    {
        if (approvalNeeded is not null) return;
        approvalNeeded = approval;
    }

    /// <summary>Once nothing waits for approval, the banner and the hold go; the next request checks again.</summary>
    private void ClearApprovalIfIdleLocked()
    {
        if (approvalNeeded is null || HasApprovalWaitersLocked) return;
        approvalNeeded = null;
    }

    /// <summary>The answer's check failed or found the thread needs approval: the question opens again and the answer comes
    /// back in the app's quote with <paramref name="reason"/> (#112), never kept where nothing shows it.</summary>
    private void ReopenQuestionLocked(LiveRun live, string id, string reason)
    {
        resumingRuns.Remove(id);
        if (!scheduler.Running.Any(entry => entry.Id == id)) return;
        scheduler.Pause(id);
        HandBackAnswerLocked(live, reason);
        live.PendingQuestion = live.AnsweredQuestion;
        live.AnsweredQuestion = null;
        pausedRuns[id] = live;
    }

    /// <summary>Stop or cancellation during an answer's check (#112): the question ends with its turn, and the answer and any
    /// steers come back in the quote. Returns what starts in its place.</summary>
    private IReadOnlyList<AgentChatScheduler.Entry> EndAnsweringLocked(LiveRun live, string id)
    {
        resumingRuns.Remove(id);
        HandBackAnswerLocked(live, StoppedBeforeSentReason);
        HandBackSteersLocked(live);
        live.AnsweredQuestion = null;
        if (project.AgentThread?.Turns.FirstOrDefault(item => item.Id == live.Run.Turn.Id) is { State: AgentTurnState.Running } current)
        {
            try { RecordLocked(current with { State = AgentTurnState.Stopped }); } catch (Exception) { }
        }
        lastTerminalStatus = new SessionStatus.Stopped();
        if (approvalNeeded is null && !awaitingResume) return scheduler.Stop(id);
        scheduler.StopWithoutScheduling(id);
        return [];
    }

    /// <summary>An answer handed back is keyed by its question, carries that question, and keeps the asking turn's aim, whatever
    /// clip was open when it was given (#112).</summary>
    private void HandBackAnswerLocked(LiveRun live, string reason, Question? question = null)
    {
        if (live.PendingAnswer is { } answer)
            RefuseAnswerLocked(answer, AnswerIdentityLocked(live, question ?? live.AnsweredQuestion ?? live.PendingQuestion), reason);
        live.PendingAnswer = null;
    }

    /// <summary>Whose answer <paramref name="live"/>'s current question takes (#112): keyed by the turn and the question's
    /// ordinal, with the asking turn's aim.</summary>
    private static AnswerIdentity AnswerIdentityLocked(LiveRun live, Question? question) =>
        new(live.Run.Turn.Id, AnswerKey(live.Run.Turn.Id, live.QuestionOrdinal), question?.Text ?? "", HandBackAim(live, null));

    private void RefuseAnswerLocked(AgentRequest answer, AnswerIdentity identity, string reason) =>
        RefuseLocked(answer with { Aim = identity.Aim }, reason, identity.Key, identity.TurnId,
            identity.Question.Length == 0 ? null : identity.Question);

    /// <summary>A steer handed back keeps its own aim, else the steered turn's (#112). The admitted answer that hasn't gone out
    /// yet comes back as the answer it is, never as a steer.</summary>
    private void RefuseSteerLocked(LiveRun live, AgentRequest item, string reason)
    {
        if (live.InFlightAnswer is { } inFlight && inFlight.Acceptance == item.Acceptance)
        {
            live.InFlightAnswer = null;
            RefuseAnswerLocked(item, inFlight.Identity, reason);
            return;
        }
        RefuseLocked(item with { Aim = HandBackAim(live, item.Aim) }, reason);
    }

    private void HandBackSteersLocked(LiveRun live)
    {
        foreach (var item in live.Undispatched.Concat(live.Run.PendingSteering))
            RefuseSteerLocked(live, item, StoppedBeforeSentReason);
        live.Undispatched.Clear();
        live.Run.PendingSteering.Clear();
    }

    /// <summary>The one settle for a request that ends stopped or cancelled, wherever that lands (#112): after its check,
    /// at the start locks or while its check waited. A stopped answer ends its question and hands the answer and steers back,
    /// never reopening it. A request the composer's Stop caught goes back to the held queue, saved behind Run on
    /// (<paramref name="saved"/> when a new row was written), or comes back in the quote. Anything else, such as a
    /// caller's own cancellation, stops: its saved queued row goes (<paramref name="removedTurnId"/>) and nothing is kept
    /// to run. Returns what starts in its place.</summary>
    private IReadOnlyList<AgentChatScheduler.Entry> SettleStoppedLocked(string id, out string? removedTurnId, out bool saved)
    {
        removedTurnId = null;
        saved = false;
        var heldByStop = stopHeldIds.Remove(id);
        cancelledRequestIds.Remove(id);
        preflightStoppingIds.Remove(id);
        entryCancellations.Remove(id);
        if (resumingRuns.TryGetValue(id, out var answering) && answering.AnsweredQuestion is not null)
            return EndAnsweringLocked(answering, id);
        if (heldByStop && !resumingRuns.ContainsKey(id) && pendingRequests.ContainsKey(id))
        {
            if (EpochOfLocked(id) == stopEpoch)
            {
                // Run on released it after the Stop that caught it (SM6): it goes back to its arrival place and starts again
                // at once, without a second Run on.
                scheduler.RequeueFront(id);
                var relaunched = scheduler.Schedule();
                if (!relaunched.Any(item => item.Id == id))
                {
                    var hadRow = pendingRequests[id].TurnId is not null;
                    if (PersistQueuedLocked(id)) saved = !hadRow;
                    else
                    {
                        scheduler.RemoveQueuedWithoutScheduling(id);
                        if (pendingRequests.Remove(id, out var dropped)) RefuseLocked(dropped.Request, StoppedBeforeSentReason);
                    }
                }
                ClearApprovalIfIdleLocked();
                return relaunched;
            }
            // The composer's Stop caught it before it started: it goes back to the held queue, saved behind Run on, or
            // comes back in the quote when the chat can't hold it (#112).
            saved = RequeueStoppedLocked(id);
            ClearApprovalIfIdleLocked();
            return [];
        }
        IReadOnlyList<AgentChatScheduler.Entry> next = [];
        if (approvalNeeded is null && !awaitingResume) next = scheduler.Stop(id);
        else scheduler.StopWithoutScheduling(id);
        if (pendingRequests.Remove(id, out var pending)) removedTurnId = pending.TurnId;
        resumingRuns.Remove(id);
        ClearApprovalIfIdleLocked();
        return next;
    }

    /// <summary>The one gate (#112). Invariant: once the composer's Stop or Close has moved <c>stopEpoch</c> on, nothing
    /// authorized before it starts, is admitted, reaches the connector, pauses on a question, is recorded for approval or
    /// becomes a new request; and a run stopped on its own row (or by its caller's cancellation) does none of these either.
    /// It is asked under <c>gate</c> at exactly these points: <see cref="RegisterLaunchLocked"/> (every promotion, by the
    /// follower's own epoch), the admission critical section before <see cref="AdmitRowLocked"/> or
    /// <see cref="AdmitResumeLocked"/>, <see cref="SendWithThoughtsAsync"/> right before the connector, and the finalizer
    /// before it registers a pause, records an approval stop or turns steers into requests. Continue's resumable record isn't
    /// gated: Continue is the creator's own later action. Every notification comes after its owner's transition (notify
    /// last), so a Stop from inside one finds the work where the gate sees it.</summary>
    private bool PassesGateLocked(long epoch, LiveRun? live = null) => epoch == stopEpoch && live?.Stopping != true;

    private long EpochOfLocked(string id) => entryEpochs.TryGetValue(id, out var epoch) ? epoch : long.MinValue;

    /// <summary>Registers each promoted entry's check and its cancellation source in the critical section that promoted it
    /// (#112), so a Stop that lands before its task starts finds and cancels it; <see cref="Launch"/> starts it after the
    /// caller's notification. The gate's first point: an entry authorized before the last Stop is caught as Stop catches a
    /// check, and its one settle holds it.</summary>
    private void RegisterLaunchLocked(IReadOnlyList<AgentChatScheduler.Entry> entries)
    {
        foreach (var entry in entries)
        {
            if (!scheduler.Running.Any(item => item.Id == entry.Id) || pendingLaunches.ContainsKey(entry.Id) ||
                preflightingIds.Contains(entry.Id)) continue;
            var cts = new CancellationTokenSource();
            preflightingIds.Add(entry.Id);
            entryCancellations[entry.Id] = cts;
            pendingLaunches[entry.Id] = cts;
            if (!PassesGateLocked(EpochOfLocked(entry.Id)))
            {
                preflightStoppingIds.Add(entry.Id);
                stopHeldIds.Add(entry.Id);
            }
        }
    }

    /// <summary>Forgets a check's cancellation source only while the ID still maps to this invocation's own (G8): a
    /// relaunch of the same request has its own.</summary>
    private void ReleaseCancellationLocked(string id, CancellationTokenSource cts)
    {
        if (entryCancellations.TryGetValue(id, out var current) && ReferenceEquals(current, cts)) entryCancellations.Remove(id);
    }

    /// <summary>The Run-on hold stands only over a visible row (#112): once the last one goes, the hold ends, and a resume
    /// held behind it (a Continue) is dropped, its turn an ordinary stopped row, as Stop drops one.</summary>
    private void EndHoldIfNoVisibleRowsLocked()
    {
        if (!awaitingResume || scheduler.Queued.Any(entry => !entry.IsResume)) return;
        DropHeldResumesLocked();
        awaitingResume = false;
    }

    private void DropHeldResumesLocked()
    {
        foreach (var entry in scheduler.Queued.ToArray())
            if (entry.IsResume && resumingRuns.TryGetValue(entry.Id, out var held) && held.AnsweredQuestion is null &&
                scheduler.RemoveQueuedResume(entry.Id))
                resumingRuns.Remove(entry.Id);
    }

    /// <summary>A request the composer's Stop caught before it started returns to the front of the held queue in its own
    /// arrival place and stays saved behind Run on, as Stop does at acceptance; one the chat can't hold comes back with the
    /// stopped-before-sent reason (#112). True when a new queued row was saved.</summary>
    private bool RequeueStoppedLocked(string id)
    {
        scheduler.RequeueFront(id);
        awaitingResume = true;
        var hadRow = pendingRequests.TryGetValue(id, out var pending) && pending.TurnId is not null;
        if (PersistQueuedLocked(id)) return !hadRow;
        scheduler.RemoveQueuedWithoutScheduling(id);
        pendingRequests.Remove(id);
        RefuseLocked(pending.Request, StoppedBeforeSentReason);
        EndHoldIfNoVisibleRowsLocked();
        return false;
    }

    /// <summary>Ends a turn paused on its question: it stops, keeps its transcript, and frees its slot for the next
    /// request. Returns what starts in its place.</summary>
    private IReadOnlyList<AgentChatScheduler.Entry> StopPausedLocked(LiveRun paused)
    {
        RecordStoppedLocked(EndPausedLocked(paused));
        ClearApprovalIfIdleLocked();
        return scheduler.Schedule();
    }

    /// <summary>A paused question's owner transition (#112): the question ends, its answer and steers come back in the quote,
    /// and its slot is freed. Returns its turn's ID for the caller to save as stopped afterwards.</summary>
    private string EndPausedLocked(LiveRun paused)
    {
        pausedRuns.Remove(paused.Run.RequestId);
        var question = paused.PendingQuestion ?? paused.AnsweredQuestion;
        paused.PendingQuestion = null;
        paused.AnsweredQuestion = null;
        // Steers sent while it was asking, and an answer kept for it, come back in the quote (#112).
        HandBackAnswerLocked(paused, StoppedBeforeSentReason, question);
        HandBackSteersLocked(paused);
        scheduler.StopWithoutScheduling(paused.Run.RequestId);
        lastTerminalStatus = new SessionStatus.Stopped();
        return paused.Run.Turn.Id;
    }

    private void RecordStoppedLocked(string turnId)
    {
        if (project.AgentThread?.Turns.FirstOrDefault(item => item.Id == turnId) is { State: AgentTurnState.Running } current)
        {
            try { RecordLocked(current with { State = AgentTurnState.Stopped }); } catch (Exception) { }
        }
    }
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
        /// <summary>The steers that went out in this run, rendered into each request after their marks are checked again.</summary>
        internal List<AgentRequest> Steering { get; } = [];
        internal List<AgentRequest> PendingSteering { get; } = [];
        internal string? Feedback;
        internal string? Refusal;
        internal string? RefusedTool;
        internal bool DidMatchRetry;
        internal List<string> Claims { get; } = [];
        internal bool Asked;
        /// <summary>The marks whose pictures already went out in this run; a steer with a new mark sends its own (ADR-R48).</summary>
        internal List<AgentAim> SentMarks { get; } = [];
        /// <summary>The marks on the messages going out with the next request, in order: the turn's own, then each steer's.</summary>
        internal List<AgentAim> OutgoingMarks { get; } = [];
    }

    private sealed class LiveRun(Run run, DateTimeOffset startedAt)
    {
        internal Run Run = run;
        internal bool Stopping;
        /// <summary>The stop epoch of the creator action that started this run (#112): the gate compares it.</summary>
        internal long Epoch = long.MinValue;
        /// <summary>A fresh request's own text until its first connector send (#112). A run stopped before that send ends
        /// stopped, and this comes back in the quote, so its input is never lost.</summary>
        internal AgentRequest? UnsentRequest;
        // Published its approval stop and hasn't registered yet (#112).
        internal bool WaitsForApproval;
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
        /// <summary>The answer going out as the turn resumes, and the question it answers (#112). A check that fails or
        /// needs spending approval reopens the question; Stop ends it. Either way the answer comes back in the
        /// quote.</summary>
        internal AgentRequest? PendingAnswer;
        /// <summary>How many questions this run has paused on; the latest names its answer's key (#112).</summary>
        internal int QuestionOrdinal;
        /// <summary>The admitted answer still waiting to go out, by its acceptance, and whose answer it is (#112). The send gate
        /// consumes it; until then a Stop or refusal hands it back as an answer, never as a steer.</summary>
        internal (long? Acceptance, AnswerIdentity Identity)? InFlightAnswer;
        internal Question? AnsweredQuestion;
        /// <summary>The steers (and an answer) taken for the next request that haven't reached the connector yet. A stop hands
        /// them back to the composer with the pending ones (#112).</summary>
        internal readonly List<AgentRequest> Undispatched = [];
    }

    /// <summary>A session whose every busy period runs on one connector: the provider always gives this binding.</summary>
    public AgentChatSession(ClipProject project, string sharedRoot, ILlmConnector connector, string model, Effort effort = Effort.High,
        int stepBudget = 8, AgentMode defaultMode = AgentMode.Propose, (decimal Minimum, decimal Maximum)? estimatedUSD = null,
        Context? context = null, string? projectPath = null, string? cache = null,
        Func<string, IReadOnlyList<double>, CancellationToken, IReadOnlyList<HarnessFrame>>? decodeFrames = null,
        HarnessMusicLibrary? music = null, Func<ClipProject, string, IReadOnlyList<string>, JsonElement>? check = null,
        Func<DateTimeOffset>? now = null, Func<TimeSpan, CancellationToken, Task>? delay = null, AgentChatWorkers? agentWorkers = null)
        : this(project, sharedRoot, Fixed(connector, new(connector.Id, model, Effort: effort, EstimatedUSD: estimatedUSD, DefaultMode: defaultMode)),
            stepBudget, context, projectPath, cache, decodeFrames, music, check, now, delay, agentWorkers)
    {
    }

    private static Func<AgentChatProvision> Fixed(ILlmConnector connector, AgentChatBinding binding)
    {
        var bound = new AgentChatProvision.Bound(binding, connector);
        return () => bound;
    }

    /// <summary>
    /// One session per chat (#112): the app makes it when the chat attaches and never replaces it. <paramref name="provider"/>
    /// is read only at each idle → busy edge, and its binding is pinned until the session is idle again.
    /// </summary>
    public AgentChatSession(ClipProject project, string sharedRoot, Func<AgentChatProvision> provider, int stepBudget = 8,
        Context? context = null, string? projectPath = null, string? cache = null,
        Func<string, IReadOnlyList<double>, CancellationToken, IReadOnlyList<HarnessFrame>>? decodeFrames = null,
        HarnessMusicLibrary? music = null, Func<ClipProject, string, IReadOnlyList<string>, JsonElement>? check = null,
        Func<DateTimeOffset>? now = null, Func<TimeSpan, CancellationToken, Task>? delay = null, AgentChatWorkers? agentWorkers = null)
    {
        this.project = project;
        this.agentWorkers = agentWorkers ?? new();
        scheduler = new(AgentChatScheduler.DefaultMaxConcurrent);
        this.sharedRoot = sharedRoot;
        this.provider = provider;
        // It starts unbound: only an idle → busy edge reads the provider (#112).
        connector = new UnboundConnector("");
        model = "";
        effort = Effort.High;
        defaultMode = AgentMode.Propose;
        this.stepBudget = Math.Max(1, stepBudget);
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

    private void RestorePersistedQueuedTurns()
    {
        var queuedTurns = (project.AgentThread?.Turns ?? []).Where(turn => turn.State == AgentTurnState.Queued).ToArray();
        if (queuedTurns.Length == 0) return;
        foreach (var turn in queuedTurns)
        {
            var scope = AgentChatScope.Resolve(turn.Request, project, OpenClipIdLocked);
            // Saved requests take acceptance numbers in file order before any new send (#112); none are written back.
            pendingRequests[turn.Id] = (AcceptedLocked(turn.Request), turn.Id);
            entryEpochs[turn.Id] = stopEpoch;
            scheduler.EnqueueWithoutScheduling(new(turn.Id, scope));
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
                    var updated = AgentTurns.RemoveQueued(project, turnId, PinnedTurnIdsLocked);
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

    /// <summary>
    /// Returns the reason when the request is refused inline and nothing was queued or sent. <paramref name="startsNewTurn"/>
    /// (an edit sent from Notes) never answers a waiting question: it is its own request, like a skill.
    /// <paramref name="onAccepted"/> runs once the request is admitted, queued or started.
    /// </summary>
    public async Task<string?> SendAsync(AgentRequest request, CancellationToken ct = default, bool startsNewTurn = false, Action? onAccepted = null)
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
            var stamped = AcceptedLocked(request) with { Aim = request.Aim ?? AgentAim.Clip(open) };
            var scope = AgentChatScope.Resolve(stamped, project, open);

            if (!startsNewTurn && stamped.Skill is null && stamped.StyleKit is null && MatchingPausedQuestionLocked(scope) is { } paused)
            {
                answerTurnId = paused.Run.Turn.Id;
                request = stamped;
            }
            // The idle → busy edge reads the provider; a send while the queue is held is saved without it (#112).
            else if (approvalNeeded is null && !awaitingResume && AdmitBindingLocked() is { } refused)
            {
                refusal = refused;
            }
            else
            {
                var requestId = AllocateRequestIdLocked();
                ownRequestId = requestId;
                ownScope = scope;
                pendingRequests[requestId] = (stamped, null);
                entryEpochs[requestId] = stopEpoch;
                var entry = new AgentChatScheduler.Entry(requestId, scope);
                if (approvalNeeded is not null || awaitingResume)
                {
                    // Nothing new starts while the thread needs spending approval or the saved queue waits for Run on.
                    scheduler.EnqueueWithoutScheduling(entry);
                }
                else
                {
                    started = scheduler.Enqueue(entry);
                }
                // Its check is registered with the promotion, so a Stop from onAccepted below finds and holds it (#112).
                RegisterLaunchLocked(started);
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

        // An answer it turned into keeps its refusal (#112), as when the question closed meanwhile.
        if (answerTurnId is not null) return await AnswerAsync(answerTurnId, request, ct, onAccepted);
        if (refusal is not null)
        {
            Launch(started);
            RefreshStatusAndNotify();
            return refusal;
        }

        if (queuedTurnSaved) OnChange?.Invoke();
        if (ownRequestId is not null) BindCancellation(ownRequestId, ct);
        // Before the launch: a started request runs on another thread and must not read what the app drops on acceptance
        // (a sent note). The app already holds the queued row, through OnChange above.
        onAccepted?.Invoke();
        Launch(started);
        RefreshStatusAndNotify();
        if (shouldWait && ownRequestId is not null && ownScope is not null && started.Any(item => item.Id == ownRequestId))
            await WaitForEntryAsync(ownRequestId, ownScope, ct);
        return null;
    }

    /// <summary>Whether a request that is running, checking or waiting on a question could still publish over this change's clips:
    /// the change card acts on any other change while other clips' turns run (#110 under #112).</summary>
    public bool MayPublishOver(string turnId, string changeId)
    {
        lock (gate)
        {
            var scope = AgentChatScope.Resolve(new AgentRequest("", [], AgentAim.Change(turnId, changeId)), project);
            return scheduler.Running.Concat(scheduler.Paused).Any(entry => entry.Scope.Overlaps(scope));
        }
    }

    /// Returns the reason when the request is refused inline and nothing was queued or sent.
    /// <summary>Steers the turn running on the request's clip, or sends it when none runs there. <paramref name="onAccepted"/>
    /// runs once it is accepted, before anything can hand it back (#112).</summary>
    public Task<string?> SteerAsync(AgentRequest request, CancellationToken ct = default, Action? onAccepted = null)
    {
        // A cancelled caller never adds work, to a running turn or to the queue.
        if (ct.IsCancellationRequested) return Task.FromResult<string?>(null);
        var steered = false;
        lock (gate)
        {
            var open = OpenClipIdLocked;
            var stamped = request.Aim is null && open is not null ? request with { Aim = AgentAim.Clip(open) } : request;
            var scope = AgentChatScope.Resolve(stamped, project, open);
            if (SteeringTargetLocked(scope) is { } target)
            {
                if (ct.IsCancellationRequested) return Task.FromResult<string?>(null);
                target.Run.PendingSteering.Add(AcceptedLocked(request));
                steered = true;
            }
        }
        if (!steered) return SendAsync(request, ct, onAccepted: onAccepted);
        onAccepted?.Invoke();
        return Task.FromResult<string?>(null);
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
            // A removed resume leaves its turn an ordinary stopped row (#112).
            resumingRuns.Remove(id);
            entryEpochs.Remove(id);
            EndHoldIfNoVisibleRowsLocked();
            ClearApprovalIfIdleLocked();
            started = [.. started, .. scheduler.Schedule()];
            RegisterLaunchLocked(started);
        }
        if (removedTurnId is not null) RemovePersistedQueuedTurn(removedTurnId);
        Launch(started);
        RefreshStatusAndNotify();
        return true;
    }

    /// <summary>
    /// Run on (#112): the saved queue's one action. It carries the key of the binding its header named, and is refused when
    /// the agent changed since, so the header shows the new one. Returns the refusal, or null.
    /// </summary>
    public string? ResumeQueued(string? binding = null)
    {
        IReadOnlyList<AgentChatScheduler.Entry> started = [];
        string? refusal = null;
        lock (gate)
        {
            if (!awaitingResume) return null;
            // The edge, the busy check and the schedule share this one critical section (#112).
            if (approvalNeeded is null) refusal = AdmitBindingLocked(binding);
            if (refusal is null)
            {
                awaitingResume = false;
                // Run on is a creator action (#112): everything it releases carries its epoch, a Stop-caught check that is
                // still unwinding included, so that check's settle starts it again instead of holding it.
                foreach (var id in stopHeldIds) entryEpochs[id] = stopEpoch;
                foreach (var item in scheduler.Queued.ToArray())
                {
                    entryEpochs[item.Id] = stopEpoch;
                    if (pendingRequests.TryGetValue(item.Id, out var pending))
                    {
                        var scope = AgentChatScope.Resolve(pending.Request, project, OpenClipIdLocked);
                        scheduler.UpdateQueuedEntry(item.Id, scope);
                    }
                }
                if (approvalNeeded is null) started = scheduler.Schedule();
                RegisterLaunchLocked(started);
            }
        }
        Launch(started);
        RefreshStatusAndNotify();
        return refusal;
    }

    /// <summary>The composer's Stop (#112): one press reaches idle. Running and checking requests stop, open questions end,
    /// and queued requests stay saved behind the queue header's Run on, so nothing more goes to the agent. A Stop with nothing
    /// busy does nothing.</summary>
    /// <remarks>Every owner transition happens in one critical section before anything notifies: the stop epoch moves on (so
    /// the gate refuses everything authorized before it, wherever it is between owners), the queue's hold is set, every run
    /// is marked stopping, every check is caught and every open question ends. Then the cancellations run and the chat
    /// notifies once, at the end.</remarks>
    public void Stop()
    {
        List<(HarnessHttp? Harness, CancellationTokenSource? HarnessCts, CancellationTokenSource? RunCts)> toCancel;
        List<string> ended = [];
        // Under the gate only: a running turn stops at once, never behind another clip's save.
        lock (gate)
        {
            if (!IsBusyLocked) return;
            stopEpoch++;
            // A held resume is dropped: its turn stays an ordinary stopped row.
            DropHeldResumesLocked();
            // Turns a check stopped for approval become ordinary stopped rows, so a later Allow never revives a turn from
            // before this Stop. Continue keeps them: it is the creator's own later action.
            approvalStoppedRuns.Clear();
            if (scheduler.Queued.Count > 0) awaitingResume = true;
            toCancel = CollectStopLocked(cancelActiveStepTokens: false);
            foreach (var question in pausedRuns.Values.ToArray()) ended.Add(EndPausedLocked(question));
        }
        // The ended questions' rows are saved after every owner transition, under the commit gate as every save is.
        if (ended.Count > 0)
        {
            lock (commitGate)
            lock (gate)
                foreach (var turnId in ended) RecordStoppedLocked(turnId);
        }
        CancelStopped(toCancel);
        RefreshStatusAndNotify();
        FinishIdleIfNeeded();
    }

    public void Dispose() => Close();

    public void Close()
    {
        List<(HarnessHttp? Harness, CancellationTokenSource? HarnessCts, CancellationTokenSource? RunCts)> toCancel = [];
        CancellationTokenRegistration[] bindings;
        lock (gate)
        {
            // Closing is the strongest stop: nothing authorized before it goes on (#112).
            stopEpoch++;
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
            approvalStoppedRuns.Clear();
            pendingRequests.Clear();
            approvalNeeded = null;
            awaitingResume = false;
            scheduler.Close();
            lastTerminalStatus = new SessionStatus.Idle();
            cancelledRequestIds.Clear();
            stopHeldIds.Clear();
            entryEpochs.Clear();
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

    /// <summary>Stop's marks, under <c>gate</c>: every check is caught (and held, since Stop caught it), every promoted entry
    /// not started yet must never start, and every run stops. Returns what to cancel once the locks are released.</summary>
    private List<(HarnessHttp? Harness, CancellationTokenSource? HarnessCts, CancellationTokenSource? RunCts)> CollectStopLocked(bool cancelActiveStepTokens)
    {
        List<(HarnessHttp? Harness, CancellationTokenSource? HarnessCts, CancellationTokenSource? RunCts)> toCancel = [];
        foreach (var id in preflightingIds)
        {
            preflightStoppingIds.Add(id);
            stopHeldIds.Add(id);
            if (entryCancellations.TryGetValue(id, out var cts)) toCancel.Add((null, null, cts));
        }
        foreach (var entry in scheduler.Running)
        {
            if (preflightingIds.Contains(entry.Id) || activeRuns.ContainsKey(entry.Id)) continue;
            if (pendingRequests.ContainsKey(entry.Id) || resumingRuns.ContainsKey(entry.Id))
            {
                cancelledRequestIds.Add(entry.Id);
                stopHeldIds.Add(entry.Id);
            }
        }
        foreach (var live in activeRuns.Values)
        {
            live.Stopping = true;
            toCancel.Add((live.ActiveHarness, live.HarnessCancellation, cancelActiveStepTokens ? live.RunCancellation : null));
        }
        return toCancel;
    }

    private static void CancelStopped(List<(HarnessHttp? Harness, CancellationTokenSource? HarnessCts, CancellationTokenSource? RunCts)> toCancel)
    {
        foreach (var item in toCancel)
        {
            item.Harness?.Dispose();
            try { item.HarnessCts?.Cancel(); } catch (ObjectDisposedException) { }
            try { item.RunCts?.Cancel(); } catch (ObjectDisposedException) { }
        }
    }

    public void Stop(string turnId)
    {
        HarnessHttp? harnessToDispose = null;
        CancellationTokenSource? harnessCts = null;
        IReadOnlyList<AgentChatScheduler.Entry> started = [];
        var changed = false;
        var paused = false;

        // A running turn stops at once, never behind another clip's save.
        lock (gate)
        {
            if (activeRuns.Values.FirstOrDefault(item => item.Run.Turn.Id == turnId) is { } live)
            {
                live.Stopping = true;
                harnessToDispose = live.ActiveHarness;
                harnessCts = live.HarnessCancellation;
                changed = true;
            }
            else paused = pausedRuns.Values.Any(item => item.Run.Turn.Id == turnId);
        }
        if (paused)
        {
            lock (commitGate)
            lock (gate)
            {
                if (pausedRuns.Values.FirstOrDefault(item => item.Run.Turn.Id == turnId) is { } question)
                {
                    started = StopPausedLocked(question);
                    changed = true;
                }
            }
        }

        harnessToDispose?.Dispose();
        try { harnessCts?.Cancel(); } catch (ObjectDisposedException) { }
        if (started.Count > 0) Launch(started);
        if (changed) RefreshStatusAndNotify();
        if (changed) FinishIdleIfNeeded();
    }

    /// <summary>Answers an open question. Returns the reason when the answer is refused and nothing was sent; null once it is
    /// accepted and sent (#112). While the thread needs spending approval it is refused, so it comes back to the composer.</summary>
    /// <remarks><paramref name="onAccepted"/> runs once the answer is taken, before its check can hand anything back.</remarks>
    public async Task<string?> AnswerAsync(string turnId, AgentRequest answer, CancellationToken ct = default, Action? onAccepted = null)
    {
        // A cancelled caller leaves the question open and sends nothing.
        if (ct.IsCancellationRequested) return null;
        var shouldWait = false;
        AgentChatScheduler.Entry? resumed = null;
        lock (commitGate)
        lock (gate)
        {
            if (ct.IsCancellationRequested) return null;
            if (pausedRuns.Values.FirstOrDefault(item => item.Run.Turn.Id == turnId && item.PendingQuestion is not null) is not { } paused ||
                project.AgentThread?.Turns.FirstOrDefault(item => item.Id == turnId) is not { } current)
                return QuestionClosedReason;
            paused.Run.Turn = current;
            // The thread needs spending approval: nothing is sent, and the answer comes back to the composer (#112).
            if (approvalNeeded is not null) return AnswerAfterApprovalReason;
            // The paused turn kept its slot, so the answer resumes at once and never queues.
            if (scheduler.Resume(paused.Run.RequestId) is not { } entry) return null;
            resumed = entry;
            shouldWait = !IsRunningLocked;
            pausedRuns.Remove(paused.Run.RequestId);
            paused.AnsweredQuestion = paused.PendingQuestion;
            paused.PendingQuestion = null;
            paused.PendingAnswer = AcceptedLocked(answer);
            resumingRuns[paused.Run.RequestId] = paused;
            entryEpochs[entry.Id] = stopEpoch;
            // Its check is registered with the resume, so a Stop from onAccepted finds and settles it (#112).
            RegisterLaunchLocked([entry]);
        }
        if (resumed is null)
        {
            RefreshStatusAndNotify();
            return null;
        }
        onAccepted?.Invoke();
        // Its run is tied to the caller's cancellation the same way an ordinary send is.
        BindCancellation(resumed.Id, ct);
        Launch([resumed]);
        RefreshStatusAndNotify();
        if (shouldWait) await WaitForEntryAsync(resumed.Id, resumed.Scope, ct);
        return null;
    }

    /// <summary>
    /// Allow or Not Now on the thread's approval banner. Allow approves the thread for the agent the banner showed, resumes in
    /// the order they stopped the turns its check stopped, then runs the queue in order; a turn the creator stopped stays
    /// stopped. Not Now ends the hold and drops nothing. Returns the reason when Allow is refused because the agent changed
    /// since the banner showed it (#112); the hold then ends and the queue header shows the new agent.
    /// </summary>
    public async Task<string?> RespondAsync(AgentChatApproval approval, bool allow, CancellationToken ct = default)
    {
        IReadOnlyList<AgentChatScheduler.Entry> started = [];
        string? refusal = null;
        lock (gate)
        {
            // Another clip can still be checking its connector when the creator answers; the answer
            // applies to the thread, so it must not wait for that check or be dropped by it.
            if (approvalNeeded != approval || approval.ThreadId != ThreadIdLocked) return null;
            if (!allow) EndApprovalHoldLocked();
            // Allow is the edge that releases held work: it carries the binding the banner showed (#112).
            else refusal = ReleaseApprovalLocked(approval, out started);
        }
        if (!allow || refusal is not null)
        {
            RefreshStatusAndNotify();
            return refusal;
        }
        Launch(started);
        RefreshStatusAndNotify();
        foreach (var entry in started)
            await WaitForEntryAsync(entry.Id, entry.Scope, ct);
        return null;
    }

    /// <summary>The approval hold's one release (#112), for the banner's Allow and for a row's Allow of the held binding, under
    /// <c>gate</c>. It checks the agent again: when it changed, Allow is refused and the hold ends as Not Now ends it.
    /// Otherwise, in this one critical section, the key is approved, the hold clears, the turns its check stopped resume in
    /// order, and the queue runs, unless Stop's hold stands: then everything waits for Run on. Invariant:
    /// <c>approvalNeeded</c> is never left set with its key approved.</summary>
    private string? ReleaseApprovalLocked(AgentChatApproval approval, out IReadOnlyList<AgentChatScheduler.Entry> started)
    {
        started = [];
        if (AdmitBindingLocked(approval.BindingKey) is { } refused)
        {
            EndApprovalHoldLocked();
            return refused;
        }
        lastTerminalStatus = new SessionStatus.Idle();
        keyApprovedBindings.Add(ApprovalKeyLocked(approval.BindingKey));
        approvalNeeded = null;
        ResumeApprovalStoppedRunsLocked();
        if (!awaitingResume)
        {
            // Allow is a creator action: what it releases carries its epoch.
            foreach (var item in scheduler.Queued) entryEpochs[item.Id] = stopEpoch;
            started = scheduler.Schedule();
        }
        RegisterLaunchLocked(started);
        return null;
    }

    /// <summary>Puts each turn a check stopped for approval at the front of the queue, in the order they stopped, ahead of
    /// every queued request. One whose row left the history is refused as a stale Resume, as <see cref="ResumeAsync"/>
    /// refuses it.</summary>
    private void ResumeApprovalStoppedRunsLocked()
    {
        var stopped = approvalStoppedRuns.ToArray();
        approvalStoppedRuns.Clear();
        var resumes = new List<LiveRun>();
        foreach (var live in stopped)
        {
            if (ReferenceEquals(resumableRun, live)) resumableRun = null;
            if (project.AgentThread?.Turns.FirstOrDefault(item => item.Id == live.Run.Turn.Id) is not { } current)
            {
                RefuseLocked(live.Run.Turn.Request, StaleResumeReason);
                continue;
            }
            live.Run.Turn = current;
            resumes.Add(live);
        }
        for (var index = resumes.Count - 1; index >= 0; index--)
        {
            var live = resumes[index];
            resumingRuns[live.Run.RequestId] = live;
            entryEpochs[live.Run.RequestId] = stopEpoch;
            scheduler.EnqueueFrontWithoutScheduling(new(live.Run.RequestId, live.Run.Scope, IsResume: true));
        }
    }

    public async Task ResumeAsync(AgentRequest? answer = null, CancellationToken ct = default)
    {
        string? pausedTurnId = null;
        LiveRun? resumable = null;
        IReadOnlyList<AgentChatScheduler.Entry> started = [];
        var refreshOnly = false;
        // One critical section (#112, W5): the edge, the checks and the enqueue happen together.
        lock (gate)
        {
            if (SnapshotOpenQuestionsLocked().FirstOrDefault() is { } firstQuestion)
            {
                if (answer is null) return;
                pausedTurnId = firstQuestion.TurnId;
            }
            else
            {
                if (IsRunningLocked || resumableRun is not { } live) return;
                if (approvalNeeded is not null)
                {
                    // Nothing starts while the thread needs spending approval: the banner stays and the turn stays
                    // resumable.
                    refreshOnly = true;
                }
                else if (AdmitBindingLocked() is { } refused)
                {
                    // The agent the creator now has can't start: the turn stays resumable and the reason shows.
                    lastTerminalStatus = new SessionStatus.Unavailable(new ConnectorStatus.Unavailable(refused));
                    refreshOnly = true;
                }
                else if (project.AgentThread?.Turns.FirstOrDefault(item => item.Id == live.Run.Turn.Id) is not { } current)
                {
                    // Its row left the history: the Resume is stale, and nothing is saved or put back.
                    resumableRun = null;
                    approvalStoppedRuns.Remove(live);
                    RefuseLocked(live.Run.Turn.Request, StaleResumeReason);
                    refreshOnly = true;
                }
                else
                {
                    if (status is SessionStatus.Waiting && answer is null) return;
                    resumableRun = null;
                    approvalStoppedRuns.Remove(live);
                    live.Run.Turn = current;
                    if (answer is not null) live.Run.PendingSteering.Add(answer);
                    resumable = live;
                    resumingRuns[live.Run.RequestId] = live;
                    entryEpochs[live.Run.RequestId] = stopEpoch;
                    started = scheduler.EnqueueFront(new(live.Run.RequestId, live.Run.Scope, IsResume: true));
                    RegisterLaunchLocked(started);
                }
            }
        }
        if (refreshOnly)
        {
            RefreshStatusAndNotify();
            // A Continue that admitted a binding and then found nothing to start leaves no pin behind (#112).
            FinishIdleIfNeeded();
        }
        else if (pausedTurnId is not null && answer is not null) await AnswerAsync(pausedTurnId, answer, ct);
        else if (resumable is not null)
        {
            Launch(started);
            RefreshStatusAndNotify();
            if (started.Any(item => item.Id == resumable.Run.RequestId)) await WaitForEntryAsync(resumable.Run.RequestId, resumable.Run.Scope, ct);
        }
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

    private bool IsRunningLocked => activeRuns.Count > 0 || preflightingIds.Count > 0;

    /// <summary>Busy (#112), the one derivation: work runs, checks its connector, was promoted and not yet launched, resumes,
    /// waits unheld in the queue, or a question is open. Held work (waiting for approval or for Run on, a held resume
    /// included) isn't busy and pins nothing.</summary>
    private bool IsBusyLocked => scheduler.Running.Count > 0 || scheduler.Paused.Count > 0 || activeRuns.Count > 0
        || preflightingIds.Count > 0 || pausedRuns.Count > 0 || (scheduler.Queued.Count > 0 && !scheduler.HoldsPromotion);

    /// <summary>Whether the session is busy; while it is, the pinned <see cref="Binding"/> stands (#112).</summary>
    public bool IsBusy { get { lock (gate) return IsBusyLocked; } }

    /// <summary>Refused when the agent changed between what the banner or queue header showed and what it would run on.</summary>
    public const string AgentChangedReason = "The agent changed. Check where these will run, then try again.";

    /// <summary>A connector check that failed unexpectedly (#112).</summary>
    public const string UncheckedConnectorReason = "VoxClip couldn't check this agent. Try again.";

    /// <summary>
    /// The idle → busy edge (#112), under <c>gate</c>: reads the app's provider and pins its binding until the session is idle
    /// again. While busy the pinned binding stands, whatever the provider says. An action that showed a binding (Allow,
    /// Run on) carries its key and is refused on any mismatch. A stale Unavailable status clears here.
    /// </summary>
    private string? AdmitBindingLocked(string? expected = null)
    {
        if (IsBusyLocked)
        {
            // A busy period always began at an edge that pinned its binding; the provider is never read while busy.
            if (binding is not { } pinned)
            {
                System.Diagnostics.Debug.Fail("A busy chat session has no pinned binding.");
                return AgentChangedReason;
            }
            return expected is not null && expected != pinned.Key ? AgentChangedReason : null;
        }
        switch (provider())
        {
            case AgentChatProvision.Refused refused:
                return refused.Reason;
            case AgentChatProvision.Bound next:
                if (expected is not null && expected != next.Binding.Key) return AgentChangedReason;
                binding = next.Binding;
                lastBinding = next.Binding;
                connector = next.Connector;
                model = next.Binding.Model;
                effort = next.Binding.Effort;
                defaultMode = next.Binding.DefaultMode;
                estimatedUSD = next.Binding.EstimatedUSD;
                if (lastTerminalStatus is SessionStatus.Unavailable) lastTerminalStatus = new SessionStatus.Idle();
                return null;
            default:
                return AgentChangedReason;
        }
    }

    /// <summary>Not Now, or an Allow for an agent that changed (#112): the hold ends. Turns their check stopped stay ordinary
    /// stopped rows, queued requests stay saved and wait for Run on, and the approval clears so the next check asks
    /// again.</summary>
    private void EndApprovalHoldLocked()
    {
        foreach (var live in approvalStoppedRuns)
            if (ReferenceEquals(resumableRun, live)) resumableRun = null;
        approvalStoppedRuns.Clear();
        if (scheduler.Queued.Count > 0) awaitingResume = true;
        approvalNeeded = null;
    }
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
                live.Stopping));
        }
        return list;
    }

    private IReadOnlyList<AgentChatActivity.QueuedTurn> SnapshotQueuedRequestsLocked()
    {
        var list = new List<AgentChatActivity.QueuedTurn>();
        foreach (var item in scheduler.QueuedItems())
        {
            if (pendingRequests.TryGetValue(item.Entry.Id, out var pending))
                list.Add(new(item.Entry.Id, pending.Request, item.Entry.Scope, item.Placement));
            else if (resumingRuns.TryGetValue(item.Entry.Id, out var resuming))
                list.Add(new(item.Entry.Id, resuming.Run.Turn.Request, item.Entry.Scope, item.Placement));
        }
        return list;
    }

    private IReadOnlyList<AgentChatActivity.PausedQuestion> SnapshotOpenQuestionsLocked()
    {
        var list = new List<AgentChatActivity.PausedQuestion>();
        foreach (var entry in scheduler.Paused)
        {
            if (pausedRuns.TryGetValue(entry.Id, out var paused) && paused.PendingQuestion is { } question)
                list.Add(new(paused.Run.Turn.Id, paused.Run.RequestId, paused.Run.Scope, question,
                    AnswerKey(paused.Run.Turn.Id, paused.QuestionOrdinal)));
        }
        return list;
    }

    private LiveRun? MatchingPausedQuestionLocked(AgentChatScope scope)
    {
        foreach (var entry in scheduler.Paused)
            if (pausedRuns.TryGetValue(entry.Id, out var paused) && paused.PendingQuestion is not null && paused.Run.Scope == scope) return paused;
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

    /// <summary>Starts each check registered for <paramref name="entries"/>, once, after the caller's notification (#112).
    /// An entry a caller promoted without registering is registered here, under the same gate.</summary>
    private void Launch(IReadOnlyList<AgentChatScheduler.Entry> entries)
    {
        if (entries.Count == 0) return;
        List<(AgentChatScheduler.Entry Entry, CancellationTokenSource Cts, bool Cancelled)> starting = [];
        lock (gate)
        {
            RegisterLaunchLocked(entries);
            foreach (var entry in entries)
                if (pendingLaunches.Remove(entry.Id, out var cts))
                    starting.Add((entry, cts, cancelledRequestIds.Contains(entry.Id) || preflightStoppingIds.Contains(entry.Id)));
        }
        foreach (var (entry, cts, cancelled) in starting)
        {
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
                // Every failure of the check settles (#112): one after Stop or cancellation, whatever it is, counts as Stop;
                // any other ends like a failed check, so nothing is left checking.
                catch (Exception error)
                {
                    if (cts.IsCancellationRequested || error is OperationCanceledException ||
                        error is LlmException { Error.Kind: LlmErrorKind.Cancelled })
                    {
                        blocker = null;
                        cancelledDuringPreflight = true;
                    }
                    else blocker = new SessionStatus.Unavailable(new ConnectorStatus.Unavailable(UncheckedConnectorReason));
                }
            }

            bool wasStopping;
            lock (gate)
            {
                // The gate's second point (#112), after the check: a Stop since the action that authorized it settles it as
                // Stop does.
                if (!PassesGateLocked(EpochOfLocked(entry.Id))) stopHeldIds.Add(entry.Id);
                wasStopping = preflightStoppingIds.Remove(entry.Id) | cancelledRequestIds.Remove(entry.Id) |
                              !PassesGateLocked(EpochOfLocked(entry.Id));
                preflightingIds.Remove(entry.Id);
            }

            if (wasStopping || cancelledDuringPreflight || cts.IsCancellationRequested)
            {
                string? removedTurnId = null;
                IReadOnlyList<AgentChatScheduler.Entry> nextEntries = [];
                var heldSaved = false;
                lock (commitGate)
                lock (gate)
                {
                    nextEntries = SettleStoppedLocked(entry.Id, out removedTurnId, out heldSaved);
                    RegisterLaunchLocked(nextEntries);
                }
                if (removedTurnId is not null) RemovePersistedQueuedTurn(removedTurnId);
                if (heldSaved) OnChange?.Invoke();
                // Run on released it after the Stop that caught it (SM6): it starts again, so no Stopped is said over it.
                if (!nextEntries.Any(item => item.Id == entry.Id)) SetPreflightStatus(new SessionStatus.Stopped());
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
                    if (KeyApprovedLocked) blocker = null;
            }

            if (blocker is not null)
            {
                string? removedTurnId = null;
                IReadOnlyList<AgentChatScheduler.Entry> nextEntries = [];
                var requeuedSaved = false;
                var approvedMeanwhile = false;
                SessionStatus? shown = blocker;
                lock (commitGate)
                lock (gate)
                {
                    if (cancelledRequestIds.Contains(entry.Id) || cts.IsCancellationRequested)
                    {
                        // Stopped while it waited for this gate, whatever its check found (#112): never save it for approval,
                        // keep it to resume or reopen its question.
                        nextEntries = SettleStoppedLocked(entry.Id, out removedTurnId, out var heldSaved);
                        if (heldSaved) requeuedSaved = true;
                        // Relaunched by a Run on since the Stop (SM6): it starts again, so no Stopped is said over it.
                        shown = nextEntries.Any(item => item.Id == entry.Id) ? null : new SessionStatus.Stopped();
                    }
                    else if (blocker is SessionStatus.ApprovalRequired approval)
                    {
                        if (KeyApprovedLocked)
                        {
                            // Allow landed while this check waited for the commit gate: it runs without asking.
                            approvedMeanwhile = true;
                        }
                        else
                        {
                            shown = null;
                            requeuedSaved = true;
                            nextEntries = HoldForApprovalLocked(entry.Id, approval.Approval);
                        }
                    }
                    else if (resumingRuns.TryGetValue(entry.Id, out var answering) && answering.AnsweredQuestion is not null)
                    {
                        // The answer's check failed: the turn goes back to its open question and the answer comes back.
                        ReopenQuestionLocked(answering, entry.Id, CheckFailedReason);
                    }
                    else
                    {
                        if (approvalNeeded is null && !awaitingResume)
                            nextEntries = scheduler.Stop(entry.Id);
                        else
                            scheduler.StopWithoutScheduling(entry.Id);
                        if (pendingRequests.Remove(entry.Id, out var pending))
                        {
                            removedTurnId = pending.TurnId;
                            // A request whose check failed comes back in the quote, never consumed (#112).
                            RefuseLocked(pending.Request, CheckFailedReason);
                        }
                        // A Resume whose check failed stays stopped where it was; Resume tries it again.
                        if (resumingRuns.Remove(entry.Id, out var resuming)) resumableRun = resuming;
                        ClearApprovalIfIdleLocked();
                    }
                    if (!approvedMeanwhile) ReleaseCancellationLocked(entry.Id, cts);
                }
                if (!approvedMeanwhile)
                {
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
            }

            LiveRun? live = null;
            var markCut = false;
            IReadOnlyList<AgentChatScheduler.Entry> fallbackNext = [];
            var refusedAtStart = false;
            var staleResume = false;
            var fullAtStart = false;
            var reservedRow = false;
            var heldAtStart = false;
            var stopHeldSaved = false;
            string? refusedTurnId = null;
            // The commit gate keeps a save that is publishing a proposal from overwriting the row reserved here.
            lock (commitGate)
            lock (gate)
            {
                if (cancelledRequestIds.Contains(entry.Id) || cts.IsCancellationRequested || !PassesGateLocked(EpochOfLocked(entry.Id)))
                {
                    // Stopped between its check and its run: never start it. A stopped answer ends its question (#112). The gate
                    // at admission: a Stop since the authorizing action holds it as Stop does.
                    if (!PassesGateLocked(EpochOfLocked(entry.Id))) stopHeldIds.Add(entry.Id);
                    refusedAtStart = true;
                    fallbackNext = SettleStoppedLocked(entry.Id, out refusedTurnId, out stopHeldSaved);
                }
                else if (approvalNeeded is { } held && !KeyApprovedLocked)
                {
                    // Read under the start's own locks: while the thread needs approval nothing starts, even when this
                    // request's own check found plan billing (#112).
                    fallbackNext = HoldForApprovalLocked(entry.Id, held);
                    heldAtStart = true;
                    ReleaseCancellationLocked(entry.Id, cts);
                }
                else if (resumingRuns.Remove(entry.Id, out var resuming))
                {
                    var turns = project.AgentThread?.Turns.ToArray() ?? [];
                    var idx = Array.FindIndex(turns, item => item.Id == resuming.Run.Turn.Id);
                    if (idx < 0)
                    {
                        // Its row left the history before the Resume could start: refuse the stale Resume. Nothing is
                        // saved, so no old row or bought event comes back.
                        staleResume = true;
                        if (approvalNeeded is null && !awaitingResume)
                            fallbackNext = scheduler.Stop(entry.Id);
                        else
                            scheduler.StopWithoutScheduling(entry.Id);
                        ReleaseCancellationLocked(entry.Id, cts);
                        RefuseLocked(resuming.Run.Turn.Request, StaleResumeReason);
                    }
                    else if (!AdmitResumeLocked(entry.Id, resuming, turns[idx] with
                             {
                                 // A resume on another agent names it on its row as it goes out (#112).
                                 State = AgentTurnState.Running, Connector = LlmCatalog.WireId(connector.Id), Model = model,
                             }))
                    {
                        // The row can't hold the new stamp: the resume is refused and handed back before anything is sent,
                        // and its last valid checkpoint stays.
                        staleResume = true;
                        if (approvalNeeded is null && !awaitingResume)
                            fallbackNext = scheduler.Stop(entry.Id);
                        else
                            scheduler.StopWithoutScheduling(entry.Id);
                        ReleaseCancellationLocked(entry.Id, cts);
                        // An answer keeps its question's key and text (#112); a Continue hands back the request it resumed.
                        if (resuming.PendingAnswer is not null) HandBackAnswerLocked(resuming, ChatFullReason);
                        else RefuseLocked(resuming.Run.Turn.Request, ChatFullReason);
                        foreach (var steer in resuming.Run.PendingSteering)
                            RefuseSteerLocked(resuming, steer, ChatFullReason);
                        resuming.Run.PendingSteering.Clear();
                    }
                    else
                    {
                        resuming.Stopping = false;
                        resuming.RunCancellation = cts;
                        resuming.Run.Turn = project.AgentThread!.Turns.First(item => item.Id == resuming.Run.Turn.Id);
                        // The answer goes out first, ahead of anything steered in meanwhile, and stays an answer until it
                        // does (#112).
                        if (resuming.PendingAnswer is { } answer)
                        {
                            resuming.InFlightAnswer = (answer.Acceptance, AnswerIdentityLocked(resuming, resuming.AnsweredQuestion));
                            resuming.Run.PendingSteering.Insert(0, answer);
                        }
                        resuming.PendingAnswer = null;
                        resuming.AnsweredQuestion = null;
                        live = resuming;
                    }
                }
                else if (pendingRequests.Remove(entry.Id, out var pending))
                {
                    var turnId = pending.TurnId ?? AllocateTurnIdLocked();
                    var createdAt = pending.TurnId is { } persistedId
                        ? project.AgentThread?.Turns.FirstOrDefault(item => item.Id == persistedId)?.CreatedAt ?? now()
                        : now();
                    // A queued request re-checks its mark when it goes out, not when it was queued (ADR-R48).
                    (var request, markCut) = RecheckMark(pending.Request);
                    var turn = new AgentTurn(turnId, AgentTurnKind.Agent, createdAt, request,
                        LlmCatalog.WireId(connector.Id), model, "", [], AgentTurnState.Running, [], [], []);
                    if (!(reservedRow = AdmitRowLocked(turn)))
                    {
                        // The chat can't save the running row: refuse the request into the quote before anything is
                        // sent, even with a free slot. A saved queued row goes with it, so nothing on disk waits for an
                        // entry the scheduler no longer has, and no request is both quoted and saved.
                        RefuseLocked(pending.Request, ChatFullReason);
                        refusedTurnId = pending.TurnId;
                        fullAtStart = true;
                        fallbackNext = scheduler.Stop(entry.Id);
                        ReleaseCancellationLocked(entry.Id, cts);
                    }
                    else
                    {
                        var run = new Run(turn, AgentAimBounds.ResolveRange(request.Aim, project), entry.Id, entry.Scope);
                        live = new LiveRun(run, now()) { RunCancellation = cts, UnsentRequest = pending.Request };
                    }
                }
                else
                {
                    if (approvalNeeded is null && !awaitingResume)
                        fallbackNext = scheduler.Stop(entry.Id);
                    else
                        scheduler.StopWithoutScheduling(entry.Id);
                    ReleaseCancellationLocked(entry.Id, cts);
                }
                if (live is not null)
                {
                    // A run carries its entry's epoch; an entry with none never passes the gate.
                    live.Epoch = EpochOfLocked(entry.Id);
                    entryEpochs.Remove(entry.Id);
                    activeRuns[entry.Id] = live;
                }
                RegisterLaunchLocked(fallbackNext);
            }

            if (markCut) MarkCut?.Invoke();
            if (reservedRow) OnChange?.Invoke();
            if (fullAtStart && refusedTurnId is not null) RemovePersistedQueuedTurn(refusedTurnId);

            if (refusedAtStart)
            {
                if (refusedTurnId is not null) RemovePersistedQueuedTurn(refusedTurnId);
                // Relaunched by a Run on since the Stop (SM6): it starts again, so no Stopped is said over it.
                if (!fallbackNext.Any(item => item.Id == entry.Id)) SetPreflightStatus(new SessionStatus.Stopped());
            }
            if (heldAtStart || stopHeldSaved) OnChange?.Invoke();
            if (staleResume || fullAtStart || heldAtStart) RefreshStatusAndNotify();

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
            lock (gate) ReleaseCancellationLocked(entry.Id, cts);
            cts.Dispose();
        }
    }

    private async Task ExecuteAsync(LiveRun live, CancellationToken ct)
    {
        var run = live.Run;
        if (run.SentMarks.Count == 0 && run.OutgoingMarks.Count == 0 && run.Turn.Request.Aim is { Kind: AgentAimKind.Mark } own) run.OutgoingMarks.Add(own);
        var harness = connector.Id is ConnectorId.ClaudeCode or ConnectorId.Codex && connector is LlmConnector;
        var harnessName = connector.Id == ConnectorId.Codex ? "Codex" : "Claude Code";
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        var usage = new List<LlmUsage?>();
        LastRequestMetrics = null;
        Next = [];
        SessionStatus outcome = new SessionStatus.Stopped();
        Question? pausedOnQuestion = null;
        var resumable = false;
        var waitsForApproval = false;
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
                var checkedBlocker = index > 0 ? HeldBlocker(await PreflightAsync(ct)) : null;
                // Stop is checked again after the check's await: a turn the creator stopped meanwhile ends stopped and never
                // waits for approval (#112).
                if (live.Stopping || ct.IsCancellationRequested) break;
                if (checkedBlocker is { } blocker)
                {
                    var approvedMeanwhile = false;
                    var stoppedMeanwhile = false;
                    if (blocker is SessionStatus.ApprovalRequired approval)
                    {
                        // Checked again where the wait is published: Allow or Stop can land while the check runs.
                        lock (gate)
                        {
                            if (live.Stopping) stoppedMeanwhile = true;
                            else if (KeyApprovedLocked) approvedMeanwhile = true;
                            else
                            {
                                // The thread needs spending approval: the turn stops at this step boundary, as main stops
                                // it, and Allow resumes it (#112).
                                AwaitApprovalLocked(approval.Approval);
                                waitsForApproval = true;
                                live.WaitsForApproval = true;
                            }
                        }
                    }
                    if (stoppedMeanwhile) break;
                    if (!approvedMeanwhile)
                    {
                        outcome = blocker;
                        resumable = true;
                        Finish(live, blocker);
                        return;
                    }
                }
                Retarget(live.Run);
                AgentRequest[] pendingSteers;
                lock (gate)
                {
                    pendingSteers = [.. live.Run.PendingSteering];
                    live.Run.PendingSteering.Clear();
                    live.Undispatched.AddRange(pendingSteers);
                    live.Progress = live.Run.Turn.Summary;
                    live.Step = index + 1;
                }
                // Each steer re-checks its mark as it goes out; the composer hears about a cut mark outside the lock.
                var steers = pendingSteers.Select(Outgoing).ToArray();
                lock (gate)
                {
                    live.Run.Steering.AddRange(steers);
                    live.Run.OutgoingMarks.AddRange(steers.Select(addition => addition.Aim).OfType<AgentAim>().Where(aim => aim.Kind == AgentAimKind.Mark));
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
                        var marked = await NewMarkImagesAsync(live, ct);
                        if (live.Stopping || ct.IsCancellationRequested) break;
                        // Whether it went to build with a mark: a recheck can drop a mark whose frame was cut.
                        var carriesMarks = CarriesMarks(live.Run, marked);
                        var attempts = new List<AgentStaleBuild.Attempt>();
                        raw = await CompleteAsync(async movedAt =>
                        {
                            // Checked against the live project right before it goes out: an edit made while the request was
                            // built (a cut marked frame), or after it was built and before the connector got it, builds it
                            // again from the edited project. The shared rule decides (Q6); each network retry starts its
                            // count again.
                            if (movedAt is not { } dispatched) attempts.Clear();
                            else
                            {
                                attempts[^1] = attempts[^1] with { Dispatched = dispatched };
                                if (AgentStaleBuild.Decide(attempts) == AgentStaleBuild.Decision.Refuse) throw new StaleBuildException(carriesMarks);
                            }
                            while (true)
                            {
                                var revision = ProjectRevision;
                                marked = RecheckMarks(live.Run, marked);
                                var request = await MakeRequestAsync(live.Run, ct);
                                attempts.Add(new(attempts.Count + 1, revision, ProjectRevision));
                                switch (AgentStaleBuild.Decide(attempts))
                                {
                                    case AgentStaleBuild.Decision.Send:
                                        return (marked.Count > 0 ? request with { Images = marked.Select(picture => picture.Image).ToArray() } : request, revision);
                                    case AgentStaleBuild.Decision.Refuse:
                                        // Still changing after the last allowed rebuild (other turns saving): never sent stale.
                                        throw new StaleBuildException(carriesMarks);
                                }
                            }
                        }, live, ct);
                    }
                    usage.Add(raw.Usage);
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
                if (reply.Learn is not null) RecordLearning(reply.Learn, live.Run.Turn);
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
            // Its reservation did nothing, so it goes; a row that holds anything keeps it and fails.
            SettleUnsaved(live, stopped: false);
        }
        catch (Exception error)
        {
            outcome = live.Stopping || ct.IsCancellationRequested ? new SessionStatus.Stopped() : Failure(error, live.Run.Turn);
            resumable = outcome is not SessionStatus.Stopped;
            try { Finish(live, outcome); }
            catch (Exception)
            {
                saveFailed = true;
                SettleUnsaved(live, outcome is SessionStatus.Stopped);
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

                if (pausedOnQuestion is not null && !PassesGateLocked(live.Epoch, live))
                {
                    // Stopped while its question was being saved (#112): the question ends with the turn, as Stop ends an
                    // open one, and anything steered meanwhile comes back.
                    live.WaitsForApproval = false;
                    nextEntries = StopPausedLocked(live);
                    shouldLaunchNext = nextEntries.Count > 0 && approvalNeeded is null;
                }
                else if (pausedOnQuestion is not null)
                {
                    live.QuestionOrdinal++;
                    live.PendingQuestion = pausedOnQuestion;
                    pausedRuns[live.Run.RequestId] = live;
                    lastTerminalStatus = outcome;
                    // It keeps its slot while the question is open, so nothing else starts here.
                    scheduler.Pause(live.Run.RequestId);
                }
                else
                {
                    var selfResume = false;
                    if (resumable && !saveFailed)
                    {
                        // A row the creator stopped while it settled stays stopped (#112): Allow never resumes it.
                        if (waitsForApproval && PassesGateLocked(live.Epoch, live))
                        {
                            // Allow can land after this turn published its wait and before it joins the list: then it sees the
                            // thread approved and resumes itself through Allow's path. After Not Now it is an ordinary stopped
                            // row (#112).
                            if (KeyApprovedLocked) selfResume = true;
                            else if (approvalNeeded is not null) approvalStoppedRuns.Add(live);
                        }
                        resumableRun = live;
                    }
                    live.WaitsForApproval = false;
                    var undelivered = live.Undispatched.Concat(live.Run.PendingSteering).ToArray();
                    var droppedSteering = new List<AgentRequest>();
                    live.Undispatched.Clear();
                    live.Run.PendingSteering.Clear();
                    // A stop hands back every steer and answer it caught before they went out, into the quote (#112),
                    // even when it landed after the turn finished: nothing goes to the agent after Stop.
                    var stopping = outcome is SessionStatus.Stopped || !PassesGateLocked(live.Epoch, live);
                    if (stopping)
                    {
                        // A fresh request stopped before it ever reached the connector comes back too: its row ends stopped.
                        if (live.UnsentRequest is { } unsent) RefuseLocked(unsent, StoppedBeforeSentReason);
                        live.UnsentRequest = null;
                        foreach (var item in undelivered) RefuseSteerLocked(live, item, StoppedBeforeSentReason);
                    }
                    if (undelivered.Length > 0 && !stopping)
                    {
                        for (var idx = undelivered.Length - 1; idx >= 0; idx--)
                        {
                            // A turn that ends without sending its admitted answer hands it back as the answer (#112).
                            if (live.InFlightAnswer is { } inFlight && inFlight.Acceptance == undelivered[idx].Acceptance)
                            {
                                live.InFlightAnswer = null;
                                RefuseAnswerLocked(undelivered[idx], inFlight.Identity, CheckFailedReason);
                                continue;
                            }
                            var open = OpenClipIdLocked;
                            var stamped = undelivered[idx] with { Aim = undelivered[idx].Aim ?? live.Run.Turn.Request.Aim ?? AgentAim.Clip(open) };
                            var scope = AgentChatScope.Resolve(stamped, project, open);
                            var reqId = AllocateRequestIdLocked();
                            pendingRequests[reqId] = (stamped, null);
                            // A steer turned into a request inherits its run's epoch.
                            entryEpochs[reqId] = live.Epoch;
                            scheduler.EnqueueFrontWithoutScheduling(new(reqId, scope));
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
                    foreach (var item in droppedSteering) RefuseSteerLocked(live, item, ChatFullReason);
                    // A turn its check stopped for spending approval shows as stopped; the banner asks for the approval.
                    lastTerminalStatus = waitsForApproval ? new SessionStatus.Stopped() : outcome;
                    // Try Again resends the request whose run failed, never another that ran beside it (#112).
                    if (outcome is SessionStatus.Failed) failedRequest = live.Run.Turn.Request;
                    if (selfResume)
                    {
                        approvalStoppedRuns.Add(live);
                        ResumeApprovalStoppedRunsLocked();
                    }
                    nextEntries = scheduler.Finish(live.Run.RequestId);
                    shouldLaunchNext = nextEntries.Count > 0 && approvalNeeded is null;
                    // Each follower's check is registered here, by its own epoch; it starts after the terminal notification.
                    if (shouldLaunchNext) RegisterLaunchLocked(nextEntries);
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
            var marked = await NewMarkImagesAsync(live, turnToken);
            var attempts = new List<AgentStaleBuild.Attempt>();
            // Whether it went to build with a mark: a recheck can drop a mark whose frame was cut.
            var carriesMarks = CarriesMarks(live.Run, marked);
            RawCompletion answer;
            while (true)
            {
                // Checked against the project the instruction is built from; an edit in between, or before the connector
                // gets it, builds it again.
                bool keyApproved;
                string instruction;
                long revision;
                while (true)
                {
                    revision = ProjectRevision;
                    marked = RecheckMarks(live.Run, marked);
                    var learnings = LearningsBlock(live.Run.Turn);
                    lock (gate)
                    {
                        keyApproved = KeyApprovedLocked;
                        var aim = AimContext(live.Run);
                        instruction = prompt.HarnessInstruction(live.Run.Turn, History(live.Run.Turn.Id), aim, SteeringJson(live.Run),
                            ReviewLevel, ModeLocked == AgentMode.Claude, NotesBlock(live.Run.Turn.Request, aim), project.StyleKit, learnings);
                        // The shared rule decides (Q6): still changing after the last allowed rebuild is refused, never sent
                        // from a stale project.
                        attempts.Add(new(attempts.Count + 1, revision, projectRevision));
                        var decision = AgentStaleBuild.Decide(attempts);
                        if (decision == AgentStaleBuild.Decision.Send) break;
                        if (decision == AgentStaleBuild.Decision.Refuse) throw new StaleBuildException(carriesMarks);
                    }
                }
                var request = new LlmRequest(LlmFeature.AgentChat, prompt.HarnessSystem, null, instruction, "agent_turn",
                    prompt.HarnessSchema, 4096, effort, TimeSpan.FromSeconds(120), null, "agent-chat-session-v1")
                    { AgentChatKeyApproved = keyApproved, HarnessConnection = host.Connection };
                if (marked.Count > 0) request = request with { Images = marked.Select(picture => picture.Image).ToArray() };
                try
                {
                    answer = await SendWithThoughtsAsync(request, live, turnToken, revision);
                    break;
                }
                catch (ProjectMovedException moved)
                {
                    attempts[^1] = attempts[^1] with { Dispatched = moved.Revision };
                    if (AgentStaleBuild.Decide(attempts) == AgentStaleBuild.Decision.Refuse) throw new StaleBuildException(carriesMarks);
                }
            }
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

    /// <summary>Sends the step's request, trying again after a network error or timeout. Each attempt builds the request again,
    /// so a mark whose frame was cut during the wait goes without it.</summary>
    private async Task<RawCompletion> CompleteAsync(Func<long?, Task<(LlmRequest Request, long Revision)>> build, LiveRun live, CancellationToken ct)
    {
        lock (gate) live.ActiveStep = new(0, null, "connector", null, now());
        RefreshStatusAndNotify();
        try { return await CompleteWithRetriesAsync(build, live, ct); }
        finally
        {
            lock (gate) live.ActiveStep = null;
            RefreshStatusAndNotify();
        }
    }

    private async Task<RawCompletion> CompleteWithRetriesAsync(Func<long?, Task<(LlmRequest Request, long Revision)>> build, LiveRun live,
        CancellationToken ct)
    {
        foreach (var seconds in new[] { 2, 8, 30 })
        {
            try { return await SendBuiltAsync(build, live, ct); }
            catch (LlmException error) when (error.Error.Kind is LlmErrorKind.Network or LlmErrorKind.Timeout)
            {
                if (live.Stopping) throw new OperationCanceledException();
                await delay(TimeSpan.FromSeconds(seconds), ct);
                if (live.Stopping) throw new OperationCanceledException();
            }
        }
        return await SendBuiltAsync(build, live, ct);
    }

    /// <summary>Builds the request and hands it to the connector. When the project moved after the build and before the
    /// handoff, it builds again from the edited project (#112).</summary>
    private async Task<RawCompletion> SendBuiltAsync(Func<long?, Task<(LlmRequest Request, long Revision)>> build, LiveRun live,
        CancellationToken ct)
    {
        var built = await build(null);
        while (true)
        {
            try { return await SendWithThoughtsAsync(built.Request, live, ct, built.Revision); }
            catch (ProjectMovedException moved) { built = await build(moved.Revision); }
        }
    }

    /// <summary>Sends a request built at <paramref name="builtAt"/>. The revision is compared and the connector is invoked
    /// under one lock, so no project update lands between the check and the dispatch (#112); only the network wait runs
    /// outside it.</summary>
    private async Task<RawCompletion> SendWithThoughtsAsync(LlmRequest request, LiveRun live, CancellationToken ct, long builtAt)
    {
        var attempt = new object();
        var context = SynchronizationContext.Current;
        try
        {
            Task<RawCompletion> sending;
            lock (gate)
            {
                // Stop and cancellation are checked again right before the request goes out: nothing reaches the connector
                // after a stop, whatever was awaited while the request was built (#112).
                // The gate's third point (#112).
                if (!PassesGateLocked(live.Epoch, live) || ct.IsCancellationRequested) throw new OperationCanceledException(ct);
                if (projectRevision != builtAt) throw new ProjectMovedException(projectRevision);
                live.Undispatched.Clear();
                live.UnsentRequest = null;
                live.InFlightAnswer = null;
                live.ThoughtAttempt = attempt;
                sending = connector.SendAsync(request with { OnThought = PublishAsync }, model, ct);
            }
            return await sending;
        }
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

    private SessionStatus Failure(Exception error, AgentTurn turn) => error is StaleBuildException stale
        ? new SessionStatus.Failed(stale.CarriesMarks ? MarkCutReason : StaleBuildReason)
        : (error as LlmException)?.Error.Kind switch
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

    /// <summary>The thread needs spending approval (#112): nothing new starts until Allow. An answer's question opens again
    /// and the answer comes back in the quote, a Resume stays stopped for Allow to resume, and a request is
    /// requeued at the front and saved as an ordinary queued row, or refused when the chat can't hold it. Returns what
    /// starts instead.</summary>
    private IReadOnlyList<AgentChatScheduler.Entry> HoldForApprovalLocked(string entryId, AgentChatApproval approval)
    {
        AwaitApprovalLocked(approval);
        if (resumingRuns.TryGetValue(entryId, out var answering) && answering.AnsweredQuestion is not null)
        {
            // The question opens again in the slot it kept, and the answer comes back in the quote.
            ReopenQuestionLocked(answering, entryId, AnswerAfterApprovalReason);
        }
        else if (resumingRuns.Remove(entryId, out var resuming))
        {
            // A Resume stays stopped and resumable, as main does, and Allow resumes it.
            scheduler.StopWithoutScheduling(entryId);
            approvalStoppedRuns.Add(resuming);
            resumableRun = resuming;
        }
        else
        {
            scheduler.RequeueFront(entryId);
            if (!PersistQueuedLocked(entryId))
            {
                // The chat can't hold it while it waits; drop it rather than keep it only in memory, and refuse it on its
                // own line so another turn's status can't hide the reason.
                scheduler.RemoveQueuedWithoutScheduling(entryId);
                if (pendingRequests.Remove(entryId, out var dropped)) RefuseLocked(dropped.Request, ChatFullReason);
            }
        }
        ClearApprovalIfIdleLocked();
        return scheduler.Schedule();
    }

    /// <summary>A step's check read together with the thread's approval hold (#112): while the thread needs approval the
    /// next step doesn't start, even when this run's own check found plan billing.</summary>
    private SessionStatus? HeldBlocker(SessionStatus? blocker)
    {
        if (blocker is not null) return blocker;
        lock (gate)
            return approvalNeeded is { } held && !KeyApprovedLocked ? new SessionStatus.ApprovalRequired(held) : null;
    }

    /// <summary>
    /// What agent chat can do with a connector in <paramref name="status"/> and the selected <paramref name="model"/>.
    /// Preflight and the chat composer both read it, so a send the session would refuse is disabled before the draft leaves the composer.
    /// A ready local server with no model selected reads as <see cref="ConnectorStatus.NoModels"/> ("Choose a model for …").
    /// </summary>
    public static ConnectorStatus ChatAvailability(ConnectorStatus status, ConnectorId connector, string? model) =>
        status is ConnectorStatus.Ready && connector.IsLocalServer() && string.IsNullOrWhiteSpace(model) ? new ConnectorStatus.NoModels() : status;

    private async Task<SessionStatus?> PreflightAsync(CancellationToken ct)
    {
        if (connector.Id is not (ConnectorId.ClaudeCode or ConnectorId.Codex or ConnectorId.Anthropic or ConnectorId.OpenAI or ConnectorId.Ollama or ConnectorId.LmStudio))
            return new SessionStatus.Unavailable(new ConnectorStatus.Unavailable("This connector isn't available for agent chat."));
        var availability = ChatAvailability(await connector.GetStatusAsync(ct), connector.Id, model);
        if (availability is not ConnectorStatus.Ready) return new SessionStatus.Unavailable(availability);
        if (connector.Id.IsLocalServer()) return null;
        var usesKey = connector.Id is ConnectorId.ClaudeCode or ConnectorId.Codex ? AgentChatApproval.UsesKey(connector.KnownCliAuthMethod, connector.Id) : true;
        lock (gate)
        {
            // The billing line follows what this check found, never the app's earlier probe (#112). It is set before any
            // refusal, so a sign-in the check can't classify shows "billing unknown", never the plan an earlier probe saw.
            var label = AgentChatBinding.BillingLabel(connector.Id, usesKey);
            if (binding is { } pinned && pinned.ConnectorId == connector.Id) binding = pinned with { Billing = label };
            if ((binding ?? lastBinding) is { } checkedBinding && checkedBinding.ConnectorId == connector.Id)
                checkedBillings[$"{connector.Id}:{checkedBinding.CliPath}"] =
                    new(connector.Id, checkedBinding.Key, label, NextBillingRecency(), checkedBinding.CliPath, usesKey);
            if (usesKey is null) return new SessionStatus.Unavailable(new ConnectorStatus.Unavailable("VoxClip couldn't tell how this connector is signed in."));
            return usesKey == true && !KeyApprovedLocked
                ? new SessionStatus.ApprovalRequired(new(connector.Id, model, estimatedUSD, ThreadIdLocked, lastBinding?.Key ?? ""))
                : null;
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
        Save(live.Run.Turn);
    }

    public const string ChatFullReason = "This chat is full. Start a new chat or remove queued requests.";
    /// <summary>A steer or answer a stop caught before it went out comes back with this (#112).</summary>
    public const string StoppedBeforeSentReason = "Stopped before this went out, so nothing was sent. Send it again.";
    /// <summary>An answer to a question that is no longer open (#112).</summary>
    public const string QuestionClosedReason = "This question is no longer open, so nothing was sent.";

    /// <summary>A request or answer whose connector check failed comes back with this in the quote (#112).</summary>
    public const string CheckFailedReason = "The agent couldn't take this, so nothing was sent. Send it again.";

    /// <summary>An answer sent while the thread needs spending approval comes back with this (#112).</summary>
    public const string AnswerAfterApprovalReason = "Answer the key approval first, then send this again.";
    public const string MarkCutReason = "The marked frame was cut. Mark it again.";
    public const string StaleBuildReason = "The project kept changing while this request was prepared, so nothing was sent. Try again.";

    /// <summary>A request the project kept changing under, even after the last allowed rebuild: it is refused, never sent
    /// stale (#112).</summary>
    /// <summary>The project moved after the request was built and before the connector got it, to
    /// <paramref name="revision"/>: it is built again, as the shared rule decides.</summary>
    private sealed class ProjectMovedException(long revision) : Exception("The project changed before the request went out.")
    {
        public long Revision { get; } = revision;
    }

    private sealed class StaleBuildException(bool carriesMarks) : Exception("The project kept changing while the request was built.")
    {
        internal bool CarriesMarks { get; } = carriesMarks;
    }
    public const string StaleResumeReason = "This request is no longer in the chat history, so it can't resume. Send it again to start over.";

    /// <summary>A request refused after <see cref="SendAsync"/> returned, as when its preflight can't save it while it
    /// waits. The app quotes it with its reason and its own Edit and Dismiss; it never shares a status with other turns.
    /// No request is both refused here and kept as a saved row.</summary>
    /// <param name="Request">The request as the creator sent it.</param>
    /// <param name="Reason">Why it didn't go out, in the composer's words.</param>
    /// <param name="Key">Names the request for as long as the app shows it: an answer by its question, so a retry replaces
    /// it (#112).</param>
    /// <param name="Sequence">The order the chat accepted it in (#112).</param>
    /// <param name="QuestionTurnId">For an answer, the turn whose question it answered; null for anything else (#112).</param>
    /// <param name="Question">For an answer, that question's text, so the app can send it again as a request that carries
    /// the question once the question has ended (#112).</param>
    public sealed record RefusedRequest(AgentRequest Request, string Reason, string Key, long Sequence, string? QuestionTurnId = null,
        string? Question = null);

    private readonly List<RefusedRequest> refusedRequests = [];
    private long acceptanceClock;

    /// <summary>The next number in the order the chat accepts requests in (#112). The app takes one for a request refused
    /// before it was accepted, so everything handed back shares one order.</summary>
    public long NextSequence() => Interlocked.Increment(ref acceptanceClock);

    private AgentRequest AcceptedLocked(AgentRequest request) => request.Acceptance is null ? request with { Acceptance = NextSequence() } : request;

    /// <summary>The key the app shows an unsent answer to <paramref name="turnId"/>'s question under.</summary>
    public static string AnswerKey(string turnId, int ordinal) =>
        "answer-" + turnId + "-" + ordinal.ToString(System.Globalization.CultureInfo.InvariantCulture);

    /// <summary>An answer's identity (#112), from acceptance until the send gate consumes it: the asking turn, its question's
    /// key and text, and the asking turn's aim. An answer refused or stopped before it went out comes back with it.</summary>
    public sealed record AnswerIdentity(string TurnId, string Key, string Question, AgentAim? Aim);

    /// <summary>A refusal returned before the chat accepted the request (#112): its reason and, when the chat took the request
    /// as an answer, the question it answered.</summary>
    public sealed record Refusal(string Reason, AnswerIdentity? Answer);

    /// <summary><see cref="SendAsync"/> with the whole refusal (#112): when the chat takes the request as the answer to an open
    /// question, a returned refusal names that question, so the app keeps it an answer.</summary>
    public async Task<Refusal?> SubmitAsync(AgentRequest request, CancellationToken ct = default, bool startsNewTurn = false,
        Action? onAccepted = null)
    {
        if (ct.IsCancellationRequested) return null;
        string? turnId = null;
        AgentRequest aimed;
        lock (gate)
        {
            var open = OpenClipIdLocked;
            aimed = request with { Aim = request.Aim ?? AgentAim.Clip(open) };
            if (!startsNewTurn && aimed.Skill is null && aimed.StyleKit is null &&
                MatchingPausedQuestionLocked(AgentChatScope.Resolve(aimed, project, open)) is { } paused)
                turnId = paused.Run.Turn.Id;
        }
        if (turnId is not null) return await SubmitAnswerAsync(turnId, aimed, ct, onAccepted);
        return await SendAsync(request, ct, startsNewTurn, onAccepted) is { } reason ? new(reason, null) : null;
    }

    /// <summary><see cref="SteerAsync"/> with the whole refusal (#112); a steer with no running turn to steer is sent, possibly
    /// as an answer.</summary>
    public async Task<Refusal?> SubmitSteerAsync(AgentRequest request, CancellationToken ct = default, Action? onAccepted = null)
    {
        bool steers;
        lock (gate)
        {
            var open = OpenClipIdLocked;
            var stamped = request.Aim is null && open is not null ? request with { Aim = AgentAim.Clip(open) } : request;
            steers = SteeringTargetLocked(AgentChatScope.Resolve(stamped, project, open)) is not null;
        }
        if (!steers) return await SubmitAsync(request, ct, onAccepted: onAccepted);
        return await SteerAsync(request, ct, onAccepted) is { } reason ? new(reason, null) : null;
    }

    /// <summary><see cref="AnswerAsync"/> with the whole refusal (#112): it names the question while that question is open.</summary>
    public async Task<Refusal?> SubmitAnswerAsync(string turnId, AgentRequest answer, CancellationToken ct = default, Action? onAccepted = null)
    {
        AnswerIdentity? identity;
        lock (gate)
            identity = pausedRuns.Values.FirstOrDefault(item => item.Run.Turn.Id == turnId && item.PendingQuestion is not null) is { } paused
                ? AnswerIdentityLocked(paused, paused.PendingQuestion) : null;
        return await AnswerAsync(turnId, answer, ct, onAccepted) is { } reason ? new(reason, identity) : null;
    }

    private void RefuseLocked(AgentRequest request, string reason, string? key = null, string? questionTurnId = null, string? question = null)
    {
        var sequence = request.Acceptance ?? NextSequence();
        refusedRequests.Add(new(request, reason, key ?? "request-" + sequence.ToString(System.Globalization.CultureInfo.InvariantCulture), sequence,
            questionTurnId, question));
    }

    /// <summary>The aim a steer or an answer handed back from <paramref name="live"/> keeps (#112): its own, otherwise the
    /// steered or asking turn's, so Edit sends it to the same clip whatever is open then.</summary>
    private static AgentAim? HandBackAim(LiveRun live, AgentAim? own) =>
        own ?? live.Run.Turn.Request.Aim ?? (live.Run.Scope.TargetClipId is { } clip ? AgentAim.Clip(clip) : null);

    /// <summary>The requests refused since the last call, in the order the chat accepted them.</summary>
    public IReadOnlyList<RefusedRequest> TakeRefusedRequests()
    {
        lock (gate)
        {
            var taken = refusedRequests.OrderBy(item => item.Sequence).ToArray();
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
        // The file keeps the queue's order (#112): the row goes before the saved row of the next request queued after it.
        var before = scheduler.Queued.SkipWhile(entry => entry.Id != requestId).Skip(1)
            .Select(entry => pendingRequests.TryGetValue(entry.Id, out var later) ? later.TurnId : null)
            .FirstOrDefault(id => id is not null);
        try { RecordLocked(queuedTurn, before); }
        catch (Exception) { return false; }
        pendingRequests[requestId] = (pending.Request, turnId);
        return true;
    }

    /// <summary>
    /// Rows history retention must keep whole: a resume's row from the moment Resume is accepted until its run ends, and
    /// every running turn's row. Every save of this thread passes them, the app's edits included.
    /// </summary>
    public IReadOnlySet<string> PinnedTurnIds { get { lock (gate) return PinnedTurnIdsLocked; } }

    private HashSet<string> PinnedTurnIdsLocked =>
        resumingRuns.Values.Select(live => live.Run.Turn.Id).Concat(activeRuns.Values.Select(live => live.Run.Turn.Id)).ToHashSet(StringComparer.Ordinal);

    /// <summary>A resume's stamped row, through the same bounded pass as a fresh turn's, with the row pinned while it is
    /// saved (#112).</summary>
    private bool AdmitResumeLocked(string requestId, LiveRun resuming, AgentTurn stamped)
    {
        resumingRuns[requestId] = resuming;
        try { project = AgentTurns.Resume(stamped, project, PinnedTurnIdsLocked); }
        catch (Exception) { return false; }
        finally { resumingRuns.Remove(requestId); }
        projectRevision++;
        return true;
    }

    /// <summary>Saves a new or promoted turn's running row now, under the commit gate and the gate and before anything is
    /// sent, on both the step loop and the CLI session, so two requests can't claim the same last free row (#112). A promoted
    /// row keeps what its saved queued row holds. A transition that can't be saved never sends: false for any save failure.
    /// A run that ends without a saved terminal state settles its row again.</summary>
    private bool AdmitRowLocked(AgentTurn turn)
    {
        if (project.AgentThread?.Turns.FirstOrDefault(existing => existing.Id == turn.Id) is { } current)
            turn = turn with { Events = current.Events, Offers = current.Offers };
        try { RecordLocked(turn); }
        catch (Exception) { return false; }
        return true;
    }

    /// <summary>The run ended without a saved terminal state (#112): its terminal save failed, or a CLI couldn't reach
    /// VoxClip's tools. The row falls back to its last saved checkpoint with a terminal state, or goes when it is an empty
    /// reservation, so no saved row is left running without a live run. Its paid events and changes stay.</summary>
    private void SettleUnsaved(LiveRun live, bool stopped)
    {
        var settled = false;
        lock (commitGate)
        lock (gate)
        {
            try
            {
                var next = AgentTurns.SettleUnsaved(project, live.Run.Turn.Id, stopped, now(), PinnedTurnIdsLocked);
                if (!ReferenceEquals(next, project))
                {
                    project = next;
                    projectRevision++;
                    settled = true;
                }
            }
            catch (Exception) { }
        }
        if (settled) OnChange?.Invoke();
    }

    private void RecordLocked(AgentTurn turn, string? queuedBefore = null)
    {
        var thread = project.AgentThread ?? new AgentThread(ThreadIdLocked, ModeLocked, []);
        project = AgentTurns.Record(turn, project with { AgentThread = thread }, thread.Id, PinnedTurnIdsLocked, queuedBefore);
        projectRevision++;
    }

    private ClipProject? Save(AgentTurn turn, ClipProject? candidate = null, bool appliedProposal = false)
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
                previous = project;
                checkpoint = AgentTurns.Record(turn, basis with { AgentThread = thread }, thread.Id, PinnedTurnIdsLocked);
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
            ClearApprovalIfIdleLocked();
            if (PrimaryLiveRunLocked() is { } primary)
                status = new SessionStatus.Running(primary.Progress, primary.Step);
            else if (ApprovalBannerLocked is { } banner)
                status = new SessionStatus.ApprovalRequired(banner);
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
            // The one place a busy period ends (#112): the drain settled with nothing left, so the next edge reads the
            // provider again.
            if (binding is not null && !IsBusyLocked) binding = null;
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
            if (run.PendingSteering.LastOrDefault(addition => addition.Aim is not null)?.Aim is not { } steered) return;
            aim = Sendable(steered);
            if (aim == run.Turn.Request.Aim) return;
            snapshot = project;
        }
        run.Turn = run.Turn with { Request = run.Turn.Request with { Aim = aim } };
        run.Range = AgentAimBounds.ResolveRange(aim, snapshot);
        if (publish) Save(run.Turn);
    }

    /// <summary>A mark goes out at its source frame's place on the clip clock; a mark whose frame was cut goes out as the
    /// clip aim, with no image or coordinates (ADR-R48).</summary>
    private AgentAim Sendable(AgentAim aim) =>
        aim.Kind != AgentAimKind.Mark ? aim : aim.ResolvingMark(Project) ?? AgentAim.Clip(aim.ClipId);

    /// <summary>A queued message or steer re-checks its mark when it goes out, not when it was queued: a mark whose frame was cut
    /// meanwhile goes as the clip aim, with no image or coordinates, and the composer says so.</summary>
    private AgentRequest Outgoing(AgentRequest request)
    {
        var (outgoing, cut) = RecheckMark(request);
        if (cut) MarkCut?.Invoke();
        return outgoing;
    }

    /// <summary>The request as it goes out, and whether its mark's frame was cut since. Raises nothing, so it can run under
    /// the session's lock.</summary>
    private (AgentRequest Request, bool Cut) RecheckMark(AgentRequest request)
    {
        if (request.Aim is not { Kind: AgentAimKind.Mark } aim) return (request, false);
        var sendable = Sendable(aim);
        return (request with { Aim = sendable }, sendable.Kind != AgentAimKind.Mark);
    }

    private JsonNode AimContext(Run run) =>
        run.Range?.Context ?? AgentAimContext.Build(run.Turn.Request.Aim ?? AgentAim.Clip(run.Scope.TargetClipId ?? OpenClipId), Project);

    private static JsonArray SteeringJson(Run run) =>
        new(run.Steering.Select(addition => JsonSerializer.SerializeToNode(addition, Wire.AgentRequest)).ToArray());

    /// <summary>Every request checks the run's marks again as it goes out, retries included: the turn's own, each steer's and
    /// each picture's. A mark whose frame was cut since goes as its clip aim, with no picture or coordinates, and the composer
    /// says so (ADR-R48).</summary>
    private static bool CarriesMarks(Run run, IReadOnlyList<(AgentAim Aim, LlmImage Image)> pictures) =>
        pictures.Count > 0 || run.OutgoingMarks.Count > 0 || run.SentMarks.Count > 0;

    private IReadOnlyList<(AgentAim Aim, LlmImage Image)> RecheckMarks(Run run, IReadOnlyList<(AgentAim Aim, LlmImage Image)> pictures)
    {
        var cut = false;
        AgentAim? Recheck(AgentAim? aim)
        {
            if (aim is not { Kind: AgentAimKind.Mark } mark) return aim;
            var sendable = Sendable(mark);
            cut |= sendable.Kind != AgentAimKind.Mark;
            return sendable;
        }
        if (Recheck(run.Turn.Request.Aim) is var own && own != run.Turn.Request.Aim)
            run.Turn = run.Turn with { Request = run.Turn.Request with { Aim = own } };
        for (var index = 0; index < run.Steering.Count; index++)
            if (Recheck(run.Steering[index].Aim) is var aim && aim != run.Steering[index].Aim) run.Steering[index] = run.Steering[index] with { Aim = aim };
        var kept = pictures.Where(picture => Sendable(picture.Aim).Kind == AgentAimKind.Mark).ToArray();
        cut |= kept.Length != pictures.Count;
        if (cut) MarkCut?.Invoke();
        return kept;
    }

    private AgentReviewLevel reviewLevel = AgentReviewLevel.Balanced;
    /// <summary>The creator's review level, read at each step, never cached from the last send (#112). Safe to call from any
    /// thread.</summary>
    public Func<AgentReviewLevel>? ReadReviewLevel { get; set; }
    public AgentReviewLevel ReviewLevel
    {
        get => ReadReviewLevel?.Invoke() ?? reviewLevel;
        set => reviewLevel = value;
    }

    /// <summary>Each marked picture travels with the message that carried the mark: the first message or a steer, at any step,
    /// in order, at most <see cref="MaxMarkPictures"/> per request. Each picture goes once per run. Without an image, the step's prompt
    /// still carries the mark's time and coordinates; marks past the cap go that way and the composer says so.</summary>
    private async Task<IReadOnlyList<(AgentAim Aim, LlmImage Image)>> NewMarkImagesAsync(LiveRun live, CancellationToken ct)
    {
        var run = live.Run;
        var marks = new List<AgentAim>();
        foreach (var aim in run.OutgoingMarks)
            if (!run.SentMarks.Any(aim.IsSameMark) && !marks.Any(aim.IsSameMark)) marks.Add(aim);
        run.OutgoingMarks.Clear();
        if (marks.Count == 0) return [];
        var images = new List<(AgentAim Aim, LlmImage Image)>();
        foreach (var aim in marks.Take(MaxMarkPictures))
            if (Sendable(aim).Kind == AgentAimKind.Mark && await MarkImageAsync(aim, live, ct) is { } image) images.Add((aim, image));
        // Only a mark whose picture goes out counts as sent: one past the cap sends its picture when it is steered again.
        run.SentMarks.AddRange(images.Select(picture => picture.Aim));
        if (marks.Count > MaxMarkPictures) PicturesCapped?.Invoke();
        return images;
    }

    private async Task<LlmImage?> MarkImageAsync(AgentAim? aim, LiveRun live, CancellationToken ct)
    {
        if (aim is not { Kind: AgentAimKind.Mark, Shape: { } shape } || shape.Region() is null ||
            !connector.SupportsImages || MarkedFrame is not { } capture || live.Stopping || ct.IsCancellationRequested) return null;
        var image = await capture(aim, ct);
        return !live.Stopping && !ct.IsCancellationRequested && image is { MediaType: "image/jpeg", Width: > 0 and <= 320, Height: > 0 and <= 320 } ? image : null;
    }

    private string NotesBlock(AgentRequest request, JsonNode aim)
    {
        if (Project.Notes is not { Count: > 0 }) return "";
        if (request.Aim?.Kind == AgentAimKind.Words && aim["words"] is JsonArray { Count: > 0 } words)
            return RecordingNotes.RequestBlock(Project, (words.Min(word => word!["start"]!.GetValue<double>()),
                words.Max(word => word!["end"]!.GetValue<double>())));
        var aimStart = aim["start"]?.GetValue<double>() ?? aim["seconds"]?.GetValue<double>();
        if (aimStart is { } edited && request.Aim is { } target && AgentAimContext.Timeline(Project, target.ClipId) is { } timeline)
        {
            var first = timeline.SourceTime(edited);
            var last = timeline.SourceTime(aim["end"]?.GetValue<double>() ?? edited);
            return RecordingNotes.RequestBlock(Project, (Math.Min(first, last), Math.Max(first, last)));
        }
        var attached = request.Context.FirstOrDefault(context => context.Kind == AgentContextKind.TimeRange);
        (double, double)? range = (attached?.StartSeconds ?? LiveContext.Playhead) is { } start && double.IsFinite(start)
            ? (start, Math.Max(start, attached?.EndSeconds is { } end && double.IsFinite(end) ? end : start)) : null;
        return RecordingNotes.RequestBlock(Project, range);
    }

    private IReadOnlyList<string> SkillNames(LearningsStore store) =>
        [.. SkillLibrary.Load(sharedRoot, store.Data).Entries.Where(entry => entry.Reason is null).Select(entry => entry.Name)];

    private JsonObject? LearningsBlock(AgentTurn turn) =>
        Learnings is { } store ? AgentLearning.RequestBlock(turn.Id, SkillNames(store), Project.AgentThread) : null;

    /// <summary>Stores a valid offer from the turn's final step. An invalid offer, or a learnings file VoxClip can't read, drops it.</summary>
    private void RecordLearning(JsonNode learn, AgentTurn turn)
    {
        if (Learnings is not { } store) return;
        var turns = (Project.AgentThread?.Turns ?? []).ToList();
        var index = turns.FindIndex(item => item.Id == turn.Id);
        if (index >= 0) turns[index] = turn;
        else turns.Add(turn);
        if (AgentLearning.Read(learn, SkillNames(store).ToHashSet(StringComparer.Ordinal), turns) is not { } offer) return;
        try { store.Add(offer, Project.Id, turn.Id, turn.Connector, turn.Model, now()); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    private async Task<LlmRequest> MakeRequestAsync(Run run, CancellationToken ct)
    {
        var snapshot = Project;
        var message = run.Turn.Request with { StyleKit = run.Turn.Request.StyleKit ?? snapshot.StyleKit };
        var digest = await DigestAsync(run, ct);
        bool keyApproved;
        lock (gate) keyApproved = KeyApprovedLocked;
        var aim = AimContext(run);
        var instruction = prompt.Instruction(digest, History(run.Turn.Id), message,
            aim, run.Results, SteeringJson(run), run.Feedback, ReviewLevel, Mode == AgentMode.Claude, NotesBlock(run.Turn.Request, aim),
            LearningsBlock(run.Turn));
        return new(LlmFeature.AgentChat, prompt.System, null, instruction, prompt.SchemaName, prompt.Schema, 4096,
            effort, TimeSpan.FromSeconds(120), null, "agent-chat-v3") { Images = run.Images, AgentChatKeyApproved = keyApproved };
    }
}
