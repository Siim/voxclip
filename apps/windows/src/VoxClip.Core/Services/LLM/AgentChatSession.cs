#pragma warning disable CS1591
using System.Collections.Immutable;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Logging;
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
    public bool IsRunning { get { lock (gate) return IsRunningLocked; } }

    public IReadOnlyList<AgentChatActivity.RunningTurn> RunningTurns
    {
        get { lock (gate) return SnapshotRunningTurnsLocked(); }
    }

    public IReadOnlyList<AgentChatActivity.QueuedTurn> QueuedRequests
    {
        get { lock (gate) return SnapshotQueuedRequestsLocked(); }
    }

    /// <summary>The questions still open (#114, #112), derived from the project: a turn this session recorded a question for
    /// ended with it, and no later turn other than a queued one overlaps its scope (its clip, or the full take). Another
    /// clip's later turn leaves it open; a full-take turn closes every one. Queued and held rows never close one.</summary>
    public IReadOnlyList<AgentChatActivity.OpenQuestion> OpenQuestions
    {
        get { lock (gate) return OpenQuestionsLocked(null); }
    }

    /// <summary>The card under a turn this session recorded a question for, open or not, while the project's copy of the turn
    /// is the one that ended with it (#114 W5). A closed card stays in the transcript, disabled.</summary>
    public AgentChatActivity.OpenQuestion? AskedCard(AgentTurn turn)
    {
        lock (gate)
        {
            var key = TurnKey.Of(turn);
            return questions.TryGetValue(key, out var question) && Ended(turn, question)
                ? new AgentChatActivity.OpenQuestion(key, QuestionScopeLocked(turn), question) : null;
        }
    }

    /// <summary><see cref="OpenQuestions"/>, leaving out one turn: an answer's own row, so it never closes the question it
    /// answers.</summary>
    private List<AgentChatActivity.OpenQuestion> OpenQuestionsLocked(string? ignoredTurnId)
    {
        List<AgentChatActivity.OpenQuestion> open = [];
        if (questions.Count == 0 || project.AgentThread?.Turns is not { } turns) return open;
        for (var index = 0; index < turns.Count; index++)
        {
            var turn = turns[index];
            var key = TurnKey.Of(turn);
            if (!questions.TryGetValue(key, out var question) || !Ended(turn, question)) continue;
            var scope = QuestionScopeLocked(turn);
            var closed = false;
            // A later row closes it only once its request went out: one stopped or failed before its connector changes nothing
            // (r18 V4, the same rule as history).
            // An answer that went out keeps it closed while its row survives, whichever clip a steer moved it to (r20 Z4).
            for (var later = index + 1; later < turns.Count && !closed; later++)
                closed = turns[later].State != AgentTurnState.Queued && turns[later].Id != ignoredTurnId && !NeverSent(turns[later]) &&
                    (QuestionScopeLocked(turns[later]).Overlaps(scope) ||
                     answeredQuestions.TryGetValue(TurnKey.Of(turns[later]), out var answered) && answered == key);
            if (!closed) open.Add(new(key, scope, question));
        }
        return open;
    }

    private AgentChatScope QuestionScopeLocked(AgentTurn turn) => AgentChatScope.Resolve(turn.Request, project, OpenClipIdLocked);

    /// <summary>A turn instance: its ID and its creation time in whole milliseconds, rounded as a save writes it. A turn
    /// that reuses an undone turn's ID is another turn (#114 V3).</summary>
    public readonly record struct TurnKey(string Id, long CreatedAtMs)
    {
        public static TurnKey Of(AgentTurn turn) =>
            new(turn.Id, (turn.CreatedAt.UtcTicks + TimeSpan.TicksPerMillisecond / 2) / TimeSpan.TicksPerMillisecond);
    }

    /// <summary>A question a turn ended with. The turn is finished: the answer is the next request, built from the project
    /// as it is then and sent to the agent selected then (#114 round 8).</summary>
    /// <param name="Turn">The turn that asked.</param>
    /// <param name="Question">What it asked.</param>
    public sealed record AskedQuestion(TurnKey Turn, Question Question);

    /// <summary>An accepted steer, with its aimed row as it was then (#114 V3). The steered revision is checked against it: a
    /// row kept, chosen or undone meanwhile makes the revision stale. Its acceptance number is the request's.</summary>
    private sealed record Steer(AgentRequest Request, AgentChange? Row);

    internal static AgentChange? AimedChange(AgentAim? aim, ClipProject project) =>
        aim is { Kind: AgentAimKind.Change, TurnId: { } turnId, ChangeId: { } changeId }
            ? project.AgentThread?.Turns.FirstOrDefault(turn => turn.Id == turnId)?.Changes.FirstOrDefault(change => change.Id == changeId)
            : null;

    /// <summary>A request waiting to go out (#112): the request and its saved queued row. Session only: the question it
    /// answers, bound when it was accepted (#114 XM4), and for a steer turned into a request, its aimed row as it was when
    /// the steer was accepted (#114 V3). A reload reopens a saved row as an ordinary request.</summary>
    private sealed record PendingRequest(AgentRequest Request, string? TurnId, AskedQuestion? Answers = null, Steer? Steer = null);

    /// <summary>The questions turns ended with in this session, by turn instance. The answer options live only here; each card
    /// stays with its turn while it is open (#114 round 9, #112).</summary>
    private readonly Dictionary<TurnKey, Question> questions = [];
    public IReadOnlyDictionary<TurnKey, Question> Questions { get { lock (gate) return new Dictionary<TurnKey, Question>(questions); } }

    /// <summary>Whether the project's copy of a turn is the one that ended with <paramref name="question"/>: finished (it has a
    /// completion time and isn't running), with the question in its saved summary. Any review state counts, so a turn with
    /// one row undone keeps its question. A restored snapshot from before the question, such as a stopped running copy, has
    /// no completion time (#114 W5, A1). The cards only supply the answer options for a turn this confirms.</summary>
    public static bool Ended(AgentTurn turn, Question question) =>
        turn.CompletedAt is not null && turn.State != AgentTurnState.Running
        && turn.Summary.Contains(string.Concat(question.Text.Trim().EnumerateRunes().Take(600)), StringComparison.Ordinal);

    /// <summary>Whether a request that hasn't gone out yet overlaps <paramref name="scope"/> (#112, #114): one checking its
    /// agent, promoted and not yet started, queued, or held for approval or behind Run on. The full take overlaps every
    /// clip.</summary>
    public bool HasWaitingRequests(AgentChatScope scope)
    {
        lock (gate) return HasWaitingRequestsLocked(scope);
    }

    private bool HasWaitingRequestsLocked(AgentChatScope scope) =>
        scheduler.Running.Where(entry => !activeRuns.ContainsKey(entry.Id)).Concat(scheduler.Queued).Any(entry => entry.Scope.Overlaps(scope))
        || approvalStoppedRuns.Any(item => item.Run.Scope.Overlaps(scope));

    /// <summary>Whether a request admitted and running overlaps <paramref name="scope"/> (r17 R5). A question on that scope
    /// waits for it as for a waiting request: an Undo can restore a snapshot without the running answer's row, and the card
    /// must not answer twice.</summary>
    public bool HasRunningRequests(AgentChatScope scope)
    {
        lock (gate) return HasRunningRequestsLocked(scope);
    }

    private bool HasRunningRequestsLocked(AgentChatScope scope) => RunningScopesLocked().Any(running => running.Overlaps(scope));

    /// <summary>The scopes admitted requests work on: a run a delivered steer moved works on the scope its committed aim says
    /// (r20 Z1); the scheduler keeps the slot it was admitted to.</summary>
    private IEnumerable<AgentChatScope> RunningScopesLocked() =>
        scheduler.Running.Select(entry => activeRuns.TryGetValue(entry.Id, out var live) ? live.CommittedScope : null).OfType<AgentChatScope>();

    /// <summary>The scope of a request admitted and running that overlaps <paramref name="scope"/>: that scope itself first,
    /// then the full take, then another clip (r18 RULEHOLES5). A question card it blocks names it.</summary>
    public AgentChatScope? RunningScope(AgentChatScope scope)
    {
        lock (gate)
        {
            var running = RunningScopesLocked().Where(item => item.Overlaps(scope)).ToArray();
            return running.FirstOrDefault(item => item == scope)
                ?? running.FirstOrDefault(item => item is AgentChatScope.WholeProject) ?? running.FirstOrDefault();
        }
    }

    /// <summary>The aims of the requests being checked or worked on (#114 R8, #112): each running turn's as its steers
    /// retarget it, and each request still checking its agent.</summary>
    public IReadOnlyList<AgentAim> WorkingAims
    {
        get
        {
            lock (gate)
                return [.. scheduler.Running.Select(entry =>
                    activeRuns.TryGetValue(entry.Id, out var live) ? live.Run.Turn.Request.Aim
                    : !preflightingIds.Contains(entry.Id) ? null
                    : pendingRequests.TryGetValue(entry.Id, out var pending) ? pending.Request.Aim
                    : resumingRuns.TryGetValue(entry.Id, out var resuming) ? resuming.Run.Turn.Request.Aim : null).OfType<AgentAim>()];
        }
    }

    /// <summary>The turns a run owns right now (#112, #114 round 7): an Undo or Redo restore keeps only these running. A turn
    /// stopped for approval or one Continue can resume is a stopped row, never kept running.</summary>
    public IReadOnlySet<string> RunningTurnIds
    {
        get { lock (gate) return activeRuns.Values.Select(live => live.Run.Turn.Id).ToHashSet(StringComparer.Ordinal); }
    }

    /// <summary>The scope an admitted run answering <paramref name="turn"/>'s question works on, or null when no run answers it
    /// (r21 A3). Session state, not rows: while that run is active its card stays closed and a typed message never answers
    /// the question again, even after a steer moved the run to another clip and an Undo restored a snapshot without its row.
    /// After the run ends, the row link (r20 Z4) and the Undo and Redo rules decide.</summary>
    public AgentChatScope? AnsweringScope(TurnKey turn)
    {
        lock (gate) return AnsweringScopeLocked(turn);
    }

    private AgentChatScope? AnsweringScopeLocked(TurnKey turn) =>
        activeRuns.Values.FirstOrDefault(live => live.Run.Answers == turn)?.CommittedScope;

    /// <summary>Whether an answer to <paramref name="turn"/>'s question waits to go out: queued, checking or held (#112). A held
    /// one keeps its card closed until Run on sends it or its row is removed.</summary>
    public bool IsAnswerWaiting(TurnKey turn)
    {
        lock (gate)
            return pendingRequests.Any(pair => pair.Value.Answers?.Turn == turn &&
                (scheduler.Queued.Any(entry => entry.Id == pair.Key) || preflightingIds.Contains(pair.Key)));
    }

    /// <summary>The saved rows of the requests not admitted yet (#112, r17 R3): promoted or checking (still saved as queued
    /// until admission), queued or held, in the order they were accepted, so a check promoted past a blocked request keeps
    /// its saved place (r18 S8). A restored snapshot's queued rows are replaced by these, so Undo never brings back a request
    /// that ran or was removed, and never drops one that still waits.</summary>
    public IReadOnlyList<string> QueuedTurnIds
    {
        get
        {
            // Only saved requests not admitted yet are ordered: an admitted run never takes a waiting row's place (r19 W4).
            lock (gate)
                return [.. scheduler.InAcceptanceOrder([.. scheduler.Running.Concat(scheduler.Queued)
                        .Where(entry => pendingRequests.TryGetValue(entry.Id, out var pending) && pending.TurnId is not null)])
                    .Select(entry => pendingRequests[entry.Id].TurnId!)];
        }
    }

    /// <summary>The header of the quote of requests that weren't sent: “Not sent: “…””, quoting each in order (#114 X1).</summary>
    public static string NotSentNotice(IEnumerable<string> texts) => "Not sent: " + string.Join(", ", texts.Select(text => $"“{text}”"));

    /// <summary>The answer as it goes out: it carries the question it answers (#114 round 8).</summary>
    internal static string AnswerMessage(string question, string answer) => $"You asked: “{question}” My answer: {answer}";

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
            var questions = OpenQuestionsLocked(null);
            if (PrimaryLiveRunLocked() is { } primary)
            {
                return new(status, primary.Run.Turn.Id, primary.StartedAt, null, primary.ActiveStep, primary.FinishedSteps, visible)
                {
                    ThoughtSummary = primary.ThoughtSummary,
                    RunningTurns = running,
                    QueuedTurns = queued,
                    OpenQuestions = questions,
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
                OpenQuestions = questions,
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
    /// <summary>The scene switch as it was when the session was made (scene plan package 5).</summary>
    private readonly bool scenes = AgentScenes.Enabled;
    private AgentMode defaultMode;
    private readonly string? projectPath;
    private readonly string? cache;
    private readonly Func<string, IReadOnlyList<double>, CancellationToken, IReadOnlyList<HarnessFrame>>? decodeFrames;
    public Func<AgentAim, CancellationToken, Task<LlmImage?>>? MarkedFrame { get; set; }
    /// <summary>Test seam: awaited just before a Claude Code or Codex session's tool host starts listening. It can throw, as a
    /// listener that can't start does (r19 U5).</summary>
    internal Func<CancellationToken, Task>? StartingToolHost { get; set; }
    /// <summary>Called when a queued message or steer goes out without its mark because the marked frame was cut meanwhile,
    /// with the aim it went out with instead: the mark's clip, or the full take. It is about that message, never the
    /// composer's aim (#114 H1).</summary>
    public Action<AgentAim>? MarkCut { get; set; }
    /// <summary>Why the chat can't write its project now, or null (r25 E1): the app's one predicate. Nothing starts while it
    /// gives a reason, and a request's first send asks it again right before it goes out. Read under the session's lock,
    /// so it only reads state.</summary>
    public Func<string?>? WriteReason { get; set; }
    /// <summary>The editor's acceptance of a resume's running row, before the session publishes it (ACCEPTANCE2). Null keeps
    /// the Core path. A null result, or a result whose row is not running, leaves the saved row stopped and the resume held.</summary>
    public Func<ClipProject, ClipProject?>? AcceptResume { get; set; }
    /// <summary>Whether the editor holds a run's running row, asked at the connector gate right before a request's first
    /// send (r24 D8, r25 E1 II7). False means the editor couldn't take it: the run stops there and a request that never
    /// went out waits behind Run on with its row instead of going out unrecorded. Read under the session's lock.</summary>
    public Func<string, bool>? AdmitsRunningRow { get; set; }
    /// <summary>Called when a request goes out with more marks than it carries pictures for, with how many pictures went and
    /// how many marks went as their positions only, counted after the final check (#114 H1, I1). Never for a connector that
    /// takes no images.</summary>
    public Action<int, int>? PicturesCapped { get; set; }
    /// <summary>Called when a mark's picture couldn't be taken for a request that goes out, with that mark: Claude gets its
    /// position (#114 I4).</summary>
    public Action<AgentAim>? PictureUnavailable { get; set; }
    /// <summary>Where an observer's exception is logged. An observer never changes what the session does (#114 I3, I6).</summary>
    public ILog? Log { get; set; }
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
    /// <summary>The failed run's row, and the question card its request answered, if it was an answer (r19 W2).</summary>
    private (string TurnId, TurnKey? Answers)? failedRun;
    /// <summary>The request whose run produced the failure the status shows, for Try Again (#112); null without one.</summary>
    public AgentRequest? FailedRequest { get { lock (gate) return lastTerminalStatus is SessionStatus.Failed ? failedRequest : null; } }

    /// <summary>Whether Try Again still offers to send an answer to <paramref name="turn"/>'s question that never went out
    /// (r19 W2): the failed run answered that card, its request never reached its connector, and its row is still in the
    /// thread. The card waits for Try Again, so the question is never answered twice. Once Try Again isn't offered any more,
    /// or the row is gone, the card answers again (r18 V4).</summary>
    public bool AnswerAwaitsTryAgain(TurnKey turn)
    {
        lock (gate)
            return status is SessionStatus.Failed && FailedRequest is not null && failedRun is { } failed && failed.Answers == turn &&
                unsentTurnIds.Contains(failed.TurnId) && project.AgentThread?.Turns.Any(row => row.Id == failed.TurnId) == true;
    }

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
    private readonly Dictionary<string, PendingRequest> pendingRequests = new(StringComparer.Ordinal);
    private bool awaitingResumeValue;
    private bool awaitingResume
    {
        get => awaitingResumeValue;
        set { awaitingResumeValue = value; SyncPromotionHoldLocked(); }
    }
    public bool NeedsResume { get { lock (gate) return awaitingResume && scheduler.Queued.Count > 0; } }
    /// <summary>Whether Continue has a turn to resume now. The button shows by this, and a click takes exactly the turns
    /// <see cref="ContinueCoversLocked"/> covers.</summary>
    public bool OffersContinue { get { lock (gate) return !IsRunningLocked && approvalNeeded is null && resumableRuns.Any(ContinueCoversLocked); } }

    /// <summary>The one rule for what Continue covers. A turn held because the chat couldn't write its project keeps its
    /// checkpoint and its Continue until it resumes (r25 E1, JJ6). A turn that ran out of steps or was blocked keeps it until the
    /// creator sends something new instead. A failed turn belongs to Try Again: it is covered only while its failure is what the
    /// chat shows, and never because Continue is there for another turn.</summary>
    private bool ContinueCoversLocked(LiveRun live) => live.Failed
        ? live.StoppedIn == workPeriod && (lastTerminalStatus is SessionStatus.ModelUnavailable || FailedRequest is not null)
            && !resumableRuns.Any(other => !other.Failed && ContinueCoversLocked(other))
        : live.HeldForWrite || live.StoppedIn == workPeriod;
    private readonly Dictionary<string, LiveRun> activeRuns = new(StringComparer.Ordinal);
    private readonly Dictionary<string, LiveRun> resumingRuns = new(StringComparer.Ordinal);
    /// <summary>Every Continue a write hold or a stopped check kept, in the order they were held (WRITABILITY3).</summary>
    private readonly List<LiveRun> resumableRuns = [];
    /// <summary>Moves on when the creator sends a new request to an idle chat: what stopped before it is left behind. Run on,
    /// Allow, Continue and Try Again go on with the same work.</summary>
    private long workPeriod;
    /// <summary>Turns a check stopped at a step boundary because the thread needed spending approval, in the order they
    /// stopped. Allow resumes them before the queue runs (#112).</summary>
    private readonly List<LiveRun> approvalStoppedRuns = [];
    private readonly HashSet<string> preflightingIds = new(StringComparer.Ordinal);
    private readonly HashSet<string> preflightStoppingIds = new(StringComparer.Ordinal);
    /// <summary>Requests the composer's Stop caught before they started (#112). Stop holds the queue and never loses input,
    /// so the settle path sends each back to the held queue; a caller's own cancellation isn't Stop and drops its request.</summary>
    private readonly HashSet<string> stopHeldIds = new(StringComparer.Ordinal);
    /// <summary>A caller's own cancellation during the check (EE5). It wins over Stop: the request is quoted, never held
    /// behind Run on.</summary>
    private readonly HashSet<string> callerCancelledIds = new(StringComparer.Ordinal);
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

    /// <summary>Whether any work waits for the thread's approval: a queued request or a turn its check stopped.</summary>
    // A turn that published its approval stop counts until it registers (#112), so no refresh meanwhile ends the hold.
    private bool HasApprovalWaitersLocked => scheduler.Queued.Count > 0 || approvalStoppedRuns.Count > 0 ||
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

    /// <summary>A steer handed back keeps its own aim, else the steered turn's (#112).</summary>
    private void RefuseSteerLocked(LiveRun live, AgentRequest item, string reason) =>
        RefuseLocked(item with { Aim = HandBackAim(live, item.Aim) }, reason);

    /// <summary>Hands back every steer <paramref name="live"/> caught before it went out, in the order they were accepted, with
    /// <paramref name="reason"/> (#112).</summary>
    private void HandBackSteersLocked(LiveRun live, string reason = StoppedBeforeSentReason)
    {
        foreach (var item in TakeUndeliveredLocked(live)) RefuseSteerLocked(live, item.Request, reason);
    }

    /// <summary>Takes every steer accepted for <paramref name="live"/> that never went out, in the order they were accepted:
    /// those the cycle guard deferred, those taken for the next request, then those still waiting.</summary>
    private static Steer[] TakeUndeliveredLocked(LiveRun live)
    {
        Steer[] undelivered = [.. live.Deferred, .. live.Undispatched, .. live.Run.PendingSteering];
        live.Deferred.Clear();
        live.Undispatched.Clear();
        live.Run.PendingSteering.Clear();
        return undelivered;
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
        var callerCancelled = callerCancelledIds.Remove(id);
        var heldByStop = stopHeldIds.Remove(id) && !callerCancelled;
        cancelledRequestIds.Remove(id);
        preflightStoppingIds.Remove(id);
        entryCancellations.Remove(id);
        if (heldByStop && !resumingRuns.ContainsKey(id) && pendingRequests.ContainsKey(id))
        {
            if (EpochOfLocked(id) == stopEpoch)
            {
                // Run on released it after the Stop that caught it (SM6): it goes back to its arrival place and starts again
                // at once, without a second Run on.
                scheduler.RequeueFront(id);
                var relaunched = ScheduleReleasedLocked();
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
        if (approvalNeeded is null && !awaitingResume) next = StopReleasedLocked(id);
        else scheduler.StopWithoutScheduling(id);
        // A caller's own cancellation touches only its request and sets no hold: it leaves with its saved row and comes back
        // in the quote (#114 A6).
        if (pendingRequests.Remove(id, out var pending))
        {
            removedTurnId = pending.TurnId;
            RefuseLocked(pending.Request, StoppedBeforeSentReason);
        }
        resumingRuns.Remove(id);
        ClearApprovalIfIdleLocked();
        EndHoldIfNoVisibleRowsLocked();
        return next;
    }

    /// <summary>The one gate (#112). Invariant: once the composer's Stop or Close has moved <c>stopEpoch</c> on, nothing
    /// authorized before it starts, is admitted, reaches the connector, opens a question, is recorded for approval or
    /// becomes a new request; and a run stopped on its own row (or by its caller's cancellation) does none of these either.
    /// It is asked under <c>gate</c> at exactly these points: <see cref="RegisterLaunchLocked"/> (every promotion, by the
    /// follower's own epoch), the admission critical section before <see cref="AdmitRowLocked"/> or
    /// <see cref="AdmitResumeLocked"/>, <see cref="SendWithThoughtsAsync"/> right before the connector, and the finalizer
    /// before it opens the turn's question, records an approval stop or turns steers into requests. Continue's resumable record isn't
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
            if (entry.IsResume && resumingRuns.ContainsKey(entry.Id) && scheduler.RemoveQueuedResume(entry.Id))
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
        if (pending is not null) RefuseLocked(pending.Request, StoppedBeforeSentReason);
        EndHoldIfNoVisibleRowsLocked();
        return false;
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
    // The turns whose request crossed its connector gate in this session (r17 R1, r18 V1). With unsentTurnIds they decide which
    // turns' text outbound history may carry; a turn in neither, from before this session, falls back to its saved shape.
    // Session-only: the schema stays at v10.
    private readonly HashSet<string> reachedConnectorTurnIds = new(StringComparer.Ordinal);
    // The question each answer whose request crossed its gate answered (r20 Z4), by the answer row's turn instance. While that
    // row survives, its question stays closed, wherever a delivered steer moved the row; an Undo that removes the row opens it
    // again. Session-only, like the questions themselves.
    private readonly Dictionary<TurnKey, TurnKey> answeredQuestions = [];
    // The turns this session admitted whose request hasn't crossed its connector gate (r18 V1): added at admission, removed at
    // the gate. Whatever their state (running, checking, stopped, failed before the connector), their text never went out, so
    // no other request's history carries it.
    private readonly HashSet<string> unsentTurnIds = new(StringComparer.Ordinal);
    /// <summary>The aim each running row is saved with (r19 W1). It has exactly two writers: admission writes the request's
    /// own aim (a resume, the aim its row already has), and the connector gate writes the aim of what went out. Every row
    /// record reads it through <see cref="SavedAimLocked"/>, so a step-start, tool-call, question, Stop or error save never
    /// writes the run's working aim. A run's entry goes when the run does.</summary>
    private readonly Dictionary<string, SavedAim> savedAims = new(StringComparer.Ordinal);
    private sealed record SavedAim(AgentAim? Aim);
    private readonly List<EntryWaiter> entryWaiters = [];
    private sealed class ScopeWaiter(AgentChatScheduler.Entry target, TaskCompletionSource<bool> done)
    {
        internal string RequestId => Target.Id;
        internal AgentChatScheduler.Entry Target { get; } = target;
        internal TaskCompletionSource<bool> Done { get; } = done;
    }
    private readonly List<ScopeWaiter> scopeWaiters = [];

    private sealed class Run(AgentTurn turn, AgentAimBounds.Range? range, string requestId = "", AgentChatScope? scope = null)
    {
        internal string RequestId = requestId;
        internal AgentChatScope Scope = scope ?? new AgentChatScope.WholeProject();
        public AgentAimBounds.Range? Range { get; set; } = range;
        internal AgentTurn Turn = turn;
        internal (ClipProject Project, string ClipId, IReadOnlyList<string> Targets)? Checked;
        internal JsonArray Results { get; } = [];
        internal IReadOnlyList<LlmImage> Images = [];
        /// <summary>The results of the looks whose pictures wait in <see cref="Images"/>.</summary>
        internal List<JsonObject> WaitingLooks { get; } = [];
        /// <summary>The steers that went out in this run, rendered into each request after their marks are checked again.</summary>
        internal List<AgentRequest> Steering { get; } = [];
        /// <summary>Steers accepted for this run that the next step hasn't taken yet, each with its aimed row (#112, #114 V3).</summary>
        internal List<Steer> PendingSteering { get; } = [];
        internal string? Feedback;
        internal string? Refusal;
        internal string? RefusedTool;
        internal bool DidMatchRetry;
        internal List<string> Claims { get; } = [];
        /// <summary>The marks whose pictures already went out in this run; a steer with a new mark sends its own (ADR-R48).</summary>
        internal List<AgentAim> SentMarks { get; } = [];
        /// <summary>The marks on the messages going out with the next request, in order: the turn's own, then each steer's.</summary>
        internal List<AgentAim> OutgoingMarks { get; } = [];
        /// <summary>The aimed change as it was when the turn (or its latest steer) took aim. A revision of a row kept, chosen
        /// or undone since then is stale (#114 T4).</summary>
        internal AgentChange? AimedChange;
        /// <summary>The question this turn's request answers: it goes out with the answer (#114 round 8).</summary>
        internal string? Question;
        /// <summary>The card whose question <see cref="Question"/> is (r19 W2).</summary>
        internal TurnKey? Answers;
        /// <summary>The message's own aim when it was a mark: the mark, or its clip once its frame is cut. It goes out with the
        /// message whatever aim a steer moves the run to, so "this" still has its place (#114 J3).</summary>
        internal AgentAim? OwnAim;
    }

    private sealed class LiveRun(Run run, DateTimeOffset startedAt)
    {
        internal Run Run = run;
        /// <summary>The request parts that last went out, or that admission gave the run (r20 Z1, Z2): its aim, the aim's range
        /// and the aimed change. A step retargeted for steers that never crossed the gate gives them back when the run ends, so
        /// Continue, a hand-back, a converted steer and Try Again read what the row says.</summary>
        internal Bounds Committed = Bounds.Of(run);
        /// <summary>The scope the committed aim works on: the admitted scope until the gate commits another aim.</summary>
        internal AgentChatScope CommittedScope = run.Scope;
        internal bool Stopping;
        /// <summary>The stop epoch of the creator action that started this run (#112): the gate compares it.</summary>
        internal long Epoch = long.MinValue;
        /// <summary>A fresh request's own text until its first connector send (#112). A run stopped before that send ends
        /// stopped, and this comes back in the quote, so its input is never lost.</summary>
        internal AgentRequest? UnsentRequest;
        /// <summary>The question and the aimed row a request carried when it was admitted, kept until the connector gate so a
        /// write hold can put the same request back (REGRESSIONS1).</summary>
        internal AskedQuestion? UnsentAnswers;
        internal Steer? UnsentSteer;
        /// <summary>Stopped because the chat couldn't write its project (r25 E1): an unsent request waits again behind Run on,
        /// and a Continue keeps its checkpoint.</summary>
        internal bool HeldForWrite;
        /// <summary>The work period this turn stopped in, and whether it failed: what <see cref="ContinueCoversLocked"/> reads.</summary>
        internal long StoppedIn;
        internal bool Failed;
        /// <summary>Started by Continue or an approval's resume.</summary>
        internal bool Resumed;
        /// <summary>Something went out since this admission (r25 E1): only the first send of an admission asks whether the
        /// project can be written and holds the run's row. Later steps rely on the pause, which stops a run at once when the
        /// project can't be written, so a short hold such as a project switch never cuts a turn in half.</summary>
        internal bool SentSinceAdmission;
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
        /// <summary>The steers taken for the next request that haven't reached the connector yet. A stop hands them back to the
        /// composer with the pending ones (#112); they count as sent only when that request goes out (#114 Y5).</summary>
        internal readonly List<Steer> Undispatched = [];
        /// <summary>Steers the cycle guard kept out of this turn, because moving it would leave two turns waiting on each other
        /// (#145). They are no part of any request the turn sends, so the gate never clears them: each becomes its own request
        /// when the turn ends, or is handed back.</summary>
        internal readonly List<Steer> Deferred = [];
        /// <summary>Steers taken for the request being built. They join <see cref="Run.Steering"/> only when that request
        /// crosses the connector gate, so a build that fails first leaves the run as it was (#145).</summary>
        internal readonly List<AgentRequest> StagedSteering = [];
        /// <summary>The notices about this run's request being prepared: a cut mark, a picture that couldn't be taken, pictures
        /// past the limit. They are told only when that request goes out, and dropped when it doesn't (#114 I4). Each run keeps
        /// its own, so one run's Stop drops only its notices.</summary>
        internal readonly List<Action> Provisional = [];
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
            // Saved requests take fresh acceptance numbers in file order before any new send (#112); none are written back,
            // and a number an earlier session left on an in-memory row means nothing to this one.
            var request = turn.Request with { Acceptance = NextSequence() };
            pendingRequests[turn.Id] = new(request, turn.Id);
            entryEpochs[turn.Id] = stopEpoch;
            scheduler.EnqueueWithoutScheduling(AgentChatScheduler.Entry.For(turn.Id, request, scope), request.Acceptance);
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
    /// Returns the reason when the request is refused inline and nothing was queued or sent. <paramref name="onAccepted"/> runs
    /// once the request is admitted, queued or started.
    /// </summary>
    /// <remarks>An answer is an ordinary request that carries its question (#114 round 8): <paramref name="answering"/> is a
    /// question card's own turn, and the card's answer answers it while it is open. Without a card, a request answers only when
    /// its scope overlaps exactly one open question and nothing waits on that question's scope. A skill, a style kit or a new
    /// turn (<paramref name="startsNewTurn"/>, an edit sent from Notes) never answers: it is its own request.</remarks>
    public async Task<string?> SendAsync(AgentRequest request, CancellationToken ct = default, bool startsNewTurn = false, Action? onAccepted = null,
        TurnKey? answering = null, AgentRequest? retries = null)
    {
        if (ct.IsCancellationRequested) return null;
        bool shouldWait;
        IReadOnlyList<AgentChatScheduler.Entry> started = [];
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

            // Bound now, while the creator sees the question (#114 XM4); whether it still carries it is decided as it goes out.
            var answers = startsNewTurn || stamped.Skill is not null || stamped.StyleKit is not null ? null : QuestionAnsweredByLocked(scope, answering);
            // The idle → busy edge reads the provider; a send while the queue is held is saved without it (#112).
            if (approvalNeeded is null && !awaitingResume && AdmitBindingLocked() is { } refused)
            {
                refusal = refused;
            }
            else
            {
                // A new request to an idle chat leaves what stopped before it behind.
                if (retries is null && !IsBusyLocked && approvalNeeded is null && !awaitingResume) workPeriod++;
                var requestId = AllocateRequestIdLocked();
                ownRequestId = requestId;
                ownScope = scope;
                pendingRequests[requestId] = new(stamped, null, answers);
                entryEpochs[requestId] = stopEpoch;
                var entry = AgentChatScheduler.Entry.For(requestId, stamped, scope);
                if (approvalNeeded is not null || awaitingResume)
                {
                    // Nothing new starts while the thread needs spending approval or the saved queue waits for Run on.
                    scheduler.EnqueueWithoutScheduling(entry, stamped.Acceptance);
                }
                else
                {
                    scheduler.EnqueueWithoutScheduling(entry, stamped.Acceptance);
                    started = ScheduleReleasedLocked();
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
                // Try Again took the failed request over as it was accepted, so Continue never sends that one again.
                if (refusal is null && retries is not null) resumableRuns.RemoveAll(live => ReferenceEquals(live.Run.Turn.Request, retries));
            }
        }

        if (refusal is not null)
        {
            Launch(started);
            RefreshStatusAndNotify();
            return refusal;
        }

        if (queuedTurnSaved) Notify(OnChange);
        if (ownRequestId is not null) BindCancellation(ownRequestId, ct);
        // Before the launch: a started request runs on another thread and must not read what the app drops on acceptance
        // (a sent note). The app already holds the queued row, through OnChange above.
        // An observer that throws never changes what the session does (#114 I3, decision 4).
        Notify(onAccepted);
        Launch(started);
        RefreshStatusAndNotify();
        if (shouldWait && ownRequestId is not null && ownScope is not null && started.Any(item => item.Id == ownRequestId))
            await WaitForEntryAsync(ownRequestId, ownScope, ct);
        return null;
    }

    /// <summary>The open question a request accepted now answers (#114 XM4, #112): the card's own while it is open; without a
    /// card, the one open question the request's scope overlaps, when it is the only one, nothing waits on its scope and no
    /// run answers it (r21 A3).</summary>
    private AskedQuestion? QuestionAnsweredByLocked(AgentChatScope scope, TurnKey? card)
    {
        var open = OpenQuestionsLocked(null);
        if (card is { } key) return open.FirstOrDefault(item => item.Turn == key) is { } carded ? new(carded.Turn, carded.Question) : null;
        var overlapping = open.Where(item => item.Scope.Overlaps(scope)).ToArray();
        return overlapping is [var only] && !HasWaitingRequestsLocked(only.Scope) && !HasRunningRequestsLocked(only.Scope)
            && AnsweringScopeLocked(only.Turn) is null ? new(only.Turn, only.Question) : null;
    }

    /// <summary>Whether a request that is running or checking could still publish over this change's clips, or the change
    /// belongs to a turn that still runs, whatever clip a steer moved that turn to: deciding on it would end the turn's row
    /// under it. The change card acts on any other change while other clips' turns run (#110 under #112).</summary>
    public bool MayPublishOver(string turnId, string changeId)
    {
        lock (gate)
        {
            var scope = AgentChatScope.Resolve(new AgentRequest("", [], AgentAim.Change(turnId, changeId)), project);
            return activeRuns.Values.Any(live => live.Run.Turn.Id == turnId) || scheduler.Running.Any(entry => entry.Scope.Overlaps(scope));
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
                // The steer's aimed row is recorded now, while the creator can still act on it (#114 V3).
                target.Run.PendingSteering.Add(new(AcceptedLocked(request), AimedChange(request.Aim, project)));
                steered = true;
            }
        }
        if (!steered) return SendAsync(request, ct, onAccepted: onAccepted);
        // An observer that throws never changes what the session does (#114 I3, decision 4).
        Notify(onAccepted);
        return Task.FromResult<string?>(null);
    }

    public bool RemoveQueued(string id) => RemoveQueued(id, quote: false);

    /// <summary>Takes a queued request out with its saved row. × removes it silently; the caller's own cancellation quotes it
    /// once, in the order it was accepted, before anyone is told (r17 R13).</summary>
    private bool RemoveQueued(string id, bool quote)
    {
        RemovedQueued? removed;
        lock (gate) removed = RemoveQueuedLocked(id, quote);
        if (removed is null) return false;
        FinishRemoveQueued(removed);
        return true;
    }

    /// <summary>What a queued request's removal leaves to do outside the gate: its saved row goes, and the next work starts.</summary>
    private sealed record RemovedQueued(IReadOnlyList<AgentChatScheduler.Entry> Started, string? TurnId);

    private RemovedQueued? RemoveQueuedLocked(string id, bool quote)
    {
        IReadOnlyList<AgentChatScheduler.Entry> started;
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
        if (!removed) return null;
        string? removedTurnId = null;
        if (pendingRequests.Remove(id, out var pending))
        {
            removedTurnId = pending.TurnId;
            // Its row leaves with it, so the quote names no saved row (r23 FF5).
            if (quote) RefuseLocked(pending.Request, StoppedBeforeSentReason);
        }
        // A removed resume leaves its turn an ordinary stopped row (#112).
        resumingRuns.Remove(id);
        entryEpochs.Remove(id);
        EndHoldIfNoVisibleRowsLocked();
        ClearApprovalIfIdleLocked();
        started = [.. started, .. ScheduleReleasedLocked()];
        RegisterLaunchLocked(started);
        return new(started, removedTurnId);
    }

    private void FinishRemoveQueued(RemovedQueued removed)
    {
        if (removed.TurnId is not null) RemovePersistedQueuedTurn(removed.TurnId);
        Launch(removed.Started);
        RefreshStatusAndNotify();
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
                if (approvalNeeded is null) started = ScheduleReleasedLocked();
                RegisterLaunchLocked(started);
            }
        }
        Launch(started);
        RefreshStatusAndNotify();
        return refusal;
    }

    /// <summary>The composer's Stop (#112): one press reaches idle. Running and checking requests stop, and queued requests
    /// stay saved behind the queue header's Run on, so nothing more goes to the agent. A question ended its turn, so Stop
    /// leaves it open (#114). A Stop with nothing busy does nothing.</summary>
    /// <remarks>Every owner transition happens in one critical section before anything notifies: the stop epoch moves on (so
    /// the gate refuses everything authorized before it, wherever it is between owners), the queue's hold is set, every run
    /// is marked stopping and every check is caught. Then the cancellations run and the chat notifies once, at the
    /// end.</remarks>
    public void Stop()
    {
        List<(HarnessHttp? Harness, CancellationTokenSource? HarnessCts, CancellationTokenSource? RunCts)> toCancel;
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
            CancelScopeWaitsLocked();
            toCancel = CollectStopLocked(cancelActiveStepTokens: false);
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
            resumingRuns.Clear();
            resumableRuns.Clear();
            approvalStoppedRuns.Clear();
            pendingRequests.Clear();
            // A question's card lives only in the session that asked it (#114); the schema keeps no question.
            questions.Clear();
            answeredQuestions.Clear();
            approvalNeeded = null;
            awaitingResume = false;
            CancelScopeWaitsLocked();
            scheduler.Close();
            lastTerminalStatus = new SessionStatus.Idle();
            cancelledRequestIds.Clear();
            callerCancelledIds.Clear();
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
        var changed = false;

        // A running turn stops at once, never behind another clip's save.
        lock (gate)
        {
            if (activeRuns.Values.FirstOrDefault(item => item.Run.Turn.Id == turnId) is { } live)
            {
                live.Stopping = true;
                CancelScopeWaitsLocked(live.Run.RequestId);
                harnessToDispose = live.ActiveHarness;
                harnessCts = live.HarnessCancellation;
                changed = true;
            }
        }

        harnessToDispose?.Dispose();
        try { harnessCts?.Cancel(); } catch (ObjectDisposedException) { }
        if (changed) RefreshStatusAndNotify();
        if (changed) FinishIdleIfNeeded();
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
            started = ScheduleReleasedLocked();
        }
        RegisterLaunchLocked(started);
        return null;
    }

    /// <summary>A look's result once Continue dropped its pictures, which never went out (review 2 of the finished picture,
    /// finding H), as on the Mac.</summary>
    internal const string NotShownAfterContinue = "Not shown: the request was continued, so these frames were never sent. Look again to see them.";

    /// <summary>Continue starts without pictures, as on the Mac: a look's pictures that waited for the next request may show a
    /// project the creator changed while the turn was paused, so they are dropped and each such look's result says it
    /// wasn't shown.</summary>
    private static void DropWaitingPictures(LiveRun live)
    {
        foreach (var look in live.Run.WaitingLooks) look["notShown"] = NotShownAfterContinue;
        live.Run.Images = [];
        live.Run.WaitingLooks.Clear();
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
            resumableRuns.RemoveAll(item => item.Run.Turn.Id == live.Run.Turn.Id);
            if (project.AgentThread?.Turns.FirstOrDefault(item => item.Id == live.Run.Turn.Id) is not { } current)
            {
                RefuseLocked(live.Run.Turn.Request, StaleResumeReason);
                continue;
            }
            live.Run.Turn = current;
            DropWaitingPictures(live);
            SyncResumeScopeLocked(live);
            resumes.Add(live);
        }
        for (var index = resumes.Count - 1; index >= 0; index--)
        {
            var live = resumes[index];
            resumingRuns[live.Run.RequestId] = live;
            entryEpochs[live.Run.RequestId] = stopEpoch;
            scheduler.EnqueueFrontWithoutScheduling(AgentChatScheduler.Entry.For(live.Run.RequestId, live.Run.Turn.Request, live.Run.Scope, isResume: true, live.Run.Turn.Id));
        }
    }

    /// <summary>Continue (#112): resumes the turn that ran out of steps or was blocked mid-run, found by its ID wherever it is in
    /// the thread (#114 Z13). A question ended its turn, so there is nothing to continue after one.</summary>
    public async Task ResumeAsync(CancellationToken ct = default)
    {
        List<LiveRun> valid = [];
        IReadOnlyList<AgentChatScheduler.Entry> started = [];
        var refreshOnly = false;
        // One critical section (#112, W5): the edge, the checks and the enqueue happen together.
        lock (gate)
        {
            var runs = resumableRuns.Where(ContinueCoversLocked).ToArray();
            if (IsRunningLocked || runs.Length == 0) return;
            if (approvalNeeded is not null)
            {
                // Nothing starts while the thread needs spending approval: the banner stays and every turn stays resumable.
                refreshOnly = true;
            }
            else if (AdmitBindingLocked() is { } refused)
            {
                // The agent the creator now has can't start: every turn stays resumable and the reason shows.
                lastTerminalStatus = new SessionStatus.Unavailable(new ConnectorStatus.Unavailable(refused));
                refreshOnly = true;
            }
            else
            {
                resumableRuns.Clear();
                foreach (var live in runs)
                {
                    approvalStoppedRuns.RemoveAll(item => item.Run.Turn.Id == live.Run.Turn.Id);
                    if (project.AgentThread?.Turns.FirstOrDefault(item => item.Id == live.Run.Turn.Id) is not { } current)
                    {
                        // Its row left the history: the Resume is stale, and nothing is saved or put back.
                        RefuseLocked(live.Run.Turn.Request, StaleResumeReason);
                        continue;
                    }
                    live.Run.Turn = current;
                    DropWaitingPictures(live);
                    SyncResumeScopeLocked(live);
                    valid.Add(live);
                }
                // Front insertion in reverse leaves the original order at the head of the queue, as an approval's resume does.
                for (var index = valid.Count - 1; index >= 0; index--)
                {
                    var live = valid[index];
                    resumingRuns[live.Run.RequestId] = live;
                    entryEpochs[live.Run.RequestId] = stopEpoch;
                    scheduler.EnqueueFrontWithoutScheduling(AgentChatScheduler.Entry.For(live.Run.RequestId, live.Run.Turn.Request, live.Run.Scope, isResume: true, live.Run.Turn.Id));
                }
                started = ScheduleReleasedLocked();
                RegisterLaunchLocked(started);
                if (valid.Count == 0) refreshOnly = true;
            }
        }
        if (refreshOnly)
        {
            RefreshStatusAndNotify();
            // A Continue that admitted a binding and then found nothing to start leaves no pin behind (#112).
            FinishIdleIfNeeded();
        }
        else if (valid.Count > 0)
        {
            Launch(started);
            RefreshStatusAndNotify();
            if (started.Count == 0) FinishIdleIfNeeded();
            foreach (var entry in started) await WaitForEntryAsync(entry.Id, entry.Scope, ct);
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
        StoppedEntry? stopped;
        lock (gate) stopped = StopEntryLocked(requestId, cancelActiveStepToken);
        FinishStopEntry(stopped);
    }

    /// <summary>What stopping a checking or running request leaves to do outside the gate: its harness and tokens.</summary>
    private sealed record StoppedEntry(HarnessHttp? Harness, CancellationTokenSource? HarnessCancellation, CancellationTokenSource? RunCancellation);

    private StoppedEntry? StopEntryLocked(string requestId, bool cancelActiveStepToken)
    {
        if (preflightingIds.Contains(requestId))
        {
            preflightStoppingIds.Add(requestId);
            entryCancellations.TryGetValue(requestId, out var checkCts);
            return new(null, null, checkCts);
        }
        if (activeRuns.TryGetValue(requestId, out var live))
        {
            live.Stopping = true;
            CancelScopeWaitsLocked(requestId);
            return new(live.ActiveHarness, live.HarnessCancellation, cancelActiveStepToken ? live.RunCancellation : null);
        }
        if (scheduler.Running.Any(entry => entry.Id == requestId) &&
            (pendingRequests.ContainsKey(requestId) || resumingRuns.ContainsKey(requestId)))
        {
            // Started but not yet launched, or between its check and its run: it must never start.
            cancelledRequestIds.Add(requestId);
            entryCancellations.TryGetValue(requestId, out var startCts);
            return new(null, null, startCts);
        }
        return null;
    }

    private void FinishStopEntry(StoppedEntry? stopped)
    {
        if (stopped is null) return;
        stopped.Harness?.Dispose();
        try { stopped.HarnessCancellation?.Cancel(); } catch (ObjectDisposedException) { }
        try { stopped.RunCancellation?.Cancel(); } catch (ObjectDisposedException) { }
        RefreshStatusAndNotify();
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

    /// <summary>Test seam: runs as a caller's cancellation starts, before it decides anything (r22 B4).</summary>
    internal Action<string>? CancellingRequest { get; set; }

    private void CancelRequest(string requestId)
    {
        // The caller's cancellation touches only its own request: one still queued leaves with its saved row and comes back
        // in the quote (#114 A6, r17 R13). Closing unbinds the tokens first, so it never takes this path. Queued or running
        // is one decision under the gate (r22 B4), so a check that passes and yields meanwhile can't fall between the two;
        // the saved row, the tokens and the notices are handled after it.
        CancellingRequest?.Invoke(requestId);
        RemovedQueued? removed = null;
        StoppedEntry? stopped = null;
        lock (gate)
        {
            removed = RemoveQueuedLocked(requestId, quote: true);
            if (removed is null)
            {
                callerCancelledIds.Add(requestId);
                stopHeldIds.Remove(requestId);
                stopped = StopEntryLocked(requestId, cancelActiveStepToken: true);
            }
        }
        if (removed is not null) FinishRemoveQueued(removed);
        else FinishStopEntry(stopped);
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
    /// or waits unheld in the queue. A question ends its turn, so it keeps nothing busy (#114). Held work (waiting for
    /// approval or for Run on, a held resume included) isn't busy and pins nothing.</summary>
    private bool IsBusyLocked => scheduler.Running.Count > 0 || activeRuns.Count > 0
        || preflightingIds.Count > 0 || (scheduler.Queued.Count > 0 && !scheduler.HoldsPromotion);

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
            resumableRuns.RemoveAll(item => item.Run.Turn.Id == live.Run.Turn.Id);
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
                live.CommittedScope,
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

    private LiveRun? SteeringTargetLocked(AgentChatScope scope)
    {
        // The run working on that clip now, as its Working row says (its committed scope, r21 A7), then the run admitted
        // there, then the latest run.
        foreach (var entry in scheduler.Running)
            if (activeRuns.TryGetValue(entry.Id, out var live) && !live.Stopping && live.CommittedScope == scope) return live;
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

    /// <summary>The next <c>q&lt;N&gt;</c> request id that is not already a scheduler key. A queued row loaded from a file
    /// uses its turn id as its key, and a hand-edited row can be named <c>q1</c> (KK9).</summary>
    private string AllocateRequestIdLocked()
    {
        string id;
        do id = $"q{++nextRequestOrdinal}";
        while (pendingRequests.ContainsKey(id) || scheduler.Holds(id) || activeRuns.ContainsKey(id) || resumingRuns.ContainsKey(id));
        return id;
    }

    /// <summary>How new turn IDs are made (r25 E7). The app's are unique across a document's versions; tests keep sequential
    /// ones.</summary>
    public AgentTurnIds TurnIds { get; set; } = AgentTurnIds.Standard;

    private string AllocateTurnIdLocked()
    {
        var turns = project.AgentThread?.Turns ?? [];
        var existingMax = turns.Select(turn => AgentTurnIds.Ordinal(turn.Id) ?? 0).DefaultIfEmpty().Max();
        nextTurnOrdinal = Math.Max(nextTurnOrdinal, existingMax) + 1;
        var taken = turns.Select(turn => turn.Id).ToHashSet(StringComparer.Ordinal);
        var id = TurnIds.Make(nextTurnOrdinal);
        while (taken.Contains(id)) id = TurnIds.Make(++nextTurnOrdinal);
        return id;
    }

    /// <summary>Starts each check registered for <paramref name="entries"/>, once, after the caller's notification (#112).
    /// Every promotion registers inside its own lock; the registration here only covers an entry that missed that lock.</summary>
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

    /// <summary>Whether the gate must commit the delivered aim: it differs from the saved aim, or the row as it is now doesn't
    /// carry it, because an Undo restored an older row or took it away (r20 Z1, r21 A4). Only the running row counts (r24
    /// D8): a queued row with the same aim is the request before it was admitted.</summary>
    private bool RowNeedsCommitLocked(LiveRun live)
    {
        var delivered = live.Run.Turn.Request.Aim;
        if (SavedAimLocked(live.Run.Turn) != delivered) return true;
        var row = project.AgentThread?.Turns.FirstOrDefault(turn => turn.Id == live.Run.Turn.Id);
        return row is not { State: AgentTurnState.Running } || row.Request.Aim != delivered;
    }

    /// <summary><paramref name="turnId"/> when the chat still keeps that row, else null: the saved row a quote may name.</summary>
    private string? KeptRowLocked(string turnId) => project.AgentThread?.Turns.Any(turn => turn.Id == turnId) == true ? turnId : null;

    /// <summary>The chat can't write its project (r25 E1): nothing starts. A resume stays stopped and resumable, keeping its
    /// checkpoint and its Continue; a request goes back to the front of the queue behind Run on and is saved as an ordinary
    /// queued row (an answer keeps its question), or refused when the chat can't hold it. Returns what starts instead.</summary>
    private IReadOnlyList<AgentChatScheduler.Entry> HoldUnwritableLocked(string entryId)
    {
        if (resumingRuns.Remove(entryId, out var resuming))
        {
            scheduler.StopWithoutScheduling(entryId);
            resuming.HeldForWrite = true;
            RecordResumableLocked(resuming);
            return ScheduleReleasedLocked();
        }
        awaitingResume = true;
        scheduler.RequeueFront(entryId);
        if (!PersistQueuedLocked(entryId))
        {
            scheduler.RemoveQueuedWithoutScheduling(entryId);
            if (pendingRequests.Remove(entryId, out var dropped)) RefuseLocked(dropped.Request, ChatFullReason);
            EndHoldIfNoVisibleRowsLocked();
        }
        return ScheduleReleasedLocked();
    }

    /// <summary>A request admitted, then stopped before it went out because the chat couldn't write its project (r25 E1): it
    /// waits again at its place behind Run on, with its row under its own ID (r25 E7), rather than in the quote.</summary>
    private void HoldUnsentLocked(LiveRun live, AgentRequest request)
    {
        var id = live.Run.RequestId;
        var turnId = live.Run.Turn.Id;
        unsentTurnIds.Remove(turnId);
        savedAims.Remove(turnId);
        var existing = project.AgentThread?.Turns.FirstOrDefault(turn => turn.Id == turnId);
        var preservedCreatedAt = existing?.CreatedAt ?? live.Run.Turn.CreatedAt;
        var preservedOffers = existing is { Offers.Count: > 0 } ? existing.Offers : live.Run.Turn.Offers;
        var preservedEvents = (existing?.Events ?? []).Concat(live.Run.Turn.Events.Where(item => existing?.Events.Contains(item) != true)).ToArray();
        pendingRequests[id] = new PendingRequest(request, turnId, live.UnsentAnswers, live.UnsentSteer);
        var beforeRemove = project;
        var beforeRevision = projectRevision;
        if (project.AgentThread is { } thread && thread.Turns.Any(turn => turn.Id == turnId && turn.State != AgentTurnState.Queued))
        {
            project = project with { AgentThread = thread with { Turns = [.. thread.Turns.Where(turn => turn.Id != turnId)] } };
            projectRevision++;
        }
        // Its run leaves the scheduler first, so the request goes back as itself (r25 E7).
        scheduler.StopWithoutScheduling(id);
        scheduler.EnqueueWithoutScheduling(AgentChatScheduler.Entry.For(id, request, AgentChatScope.Resolve(request, project, OpenClipIdLocked)), request.Acceptance);
        awaitingResume = true;
        if (PersistQueuedLocked(id, preservedCreatedAt, preservedEvents, preservedOffers)) return;
        // A full chat must not drop a receipt that lived on the admitted row.
        project = beforeRemove;
        projectRevision = beforeRevision;
        scheduler.RemoveQueuedWithoutScheduling(id);
        pendingRequests.Remove(id);
        RefuseLocked(request, ChatFullReason, KeptRowLocked(turnId));
        EndHoldIfNoVisibleRowsLocked();
    }

    /// <summary>The chat can't write its project now (r25 E1): work in flight stops at once, as Stop does, before any further
    /// step, send or charge, and waiting work goes behind Run on. A request admitted but not yet sent waits again at its
    /// place behind Run on, with its row, rather than in the quote, and a Continue keeps its checkpoint. True when it
    /// stopped anything.</summary>
    /// <summary>Replaces the held resume for this turn, or appends it, so two pauses keep both (WRITABILITY3). Turns no Continue
    /// can cover any more go; <see cref="ContinueCoversLocked"/> decides which of the rest it covers.</summary>
    private void RecordResumableLocked(LiveRun live, bool failed = false)
    {
        // A failure is never a hold, even when the project stopped being writable as it was saved.
        if (failed) live.HeldForWrite = false;
        live.Failed = failed;
        live.StoppedIn = workPeriod;
        resumableRuns.RemoveAll(item => !item.HeldForWrite && item.StoppedIn != workPeriod);
        var index = resumableRuns.FindIndex(item => item.Run.Turn.Id == live.Run.Turn.Id);
        if (index >= 0) resumableRuns[index] = live;
        else resumableRuns.Add(live);
    }

    /// <summary>Resumes in scheduler order: running, then queued, then any the scheduler no longer lists.</summary>
    private List<LiveRun> OrderedResumesLocked()
    {
        var ordered = new List<LiveRun>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        foreach (var entry in scheduler.Running.Concat(scheduler.Queued))
            if (resumingRuns.TryGetValue(entry.Id, out var live) && seen.Add(entry.Id)) ordered.Add(live);
        foreach (var pair in resumingRuns)
            if (seen.Add(pair.Key)) ordered.Add(pair.Value);
        return ordered;
    }

    public bool PauseForUnwritable()
    {
        bool busy;
        List<LiveRun> waiting;
        lock (gate)
        {
            // A Continue waiting or in its check keeps its checkpoint and its Continue (JJ6), though Stop drops it.
            // Every one of them is kept: Stop clears the scheduler's copies, so they are snapshotted first (WRITABILITY3).
            waiting = OrderedResumesLocked();
            foreach (var live in waiting) live.HeldForWrite = true;
            foreach (var live in activeRuns.Values) live.HeldForWrite = true;
            busy = IsBusyLocked;
            if (!busy && scheduler.Queued.Count > 0) awaitingResume = true;
        }
        if (busy) Stop();
        lock (gate)
            foreach (var live in waiting) RecordResumableLocked(live);
        RefreshStatusAndNotify();
        return busy;
    }

    /// <summary>Whether a request that passed its check must wait for an earlier-accepted request now waiting that overlaps
    /// it (r21 A1).</summary>
    private bool YieldsToEarlierLocked(AgentChatScheduler.Entry entry) =>
        pendingRequests.TryGetValue(entry.Id, out var mine) && mine.Request.Acceptance is { } number &&
        scheduler.Queued.Any(other => !other.IsResume && other.Overlaps(entry) &&
            pendingRequests.TryGetValue(other.Id, out var waiting) && waiting.Request.Acceptance < number);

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
                // Stop does. The id stays in preflightingIds until the commit gate, so idle can't open in that gap.
                // A caller's cancellation wins over Stop (EE5): it is not held behind Run on.
                if (!PassesGateLocked(EpochOfLocked(entry.Id)) && !callerCancelledIds.Contains(entry.Id))
                    stopHeldIds.Add(entry.Id);
                wasStopping = preflightStoppingIds.Contains(entry.Id) || cancelledRequestIds.Contains(entry.Id) ||
                              callerCancelledIds.Contains(entry.Id) || !PassesGateLocked(EpochOfLocked(entry.Id));
            }

            if (wasStopping || cancelledDuringPreflight || cts.IsCancellationRequested)
            {
                string? removedTurnId = null;
                IReadOnlyList<AgentChatScheduler.Entry> nextEntries = [];
                var heldSaved = false;
                lock (commitGate)
                lock (gate)
                {
                    preflightingIds.Remove(entry.Id);
                    nextEntries = SettleStoppedLocked(entry.Id, out removedTurnId, out heldSaved);
                    RegisterLaunchLocked(nextEntries);
                }
                if (removedTurnId is not null) RemovePersistedQueuedTurn(removedTurnId);
                if (heldSaved) Notify(OnChange);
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
                    if (!PassesGateLocked(EpochOfLocked(entry.Id)) && !callerCancelledIds.Contains(entry.Id))
                        stopHeldIds.Add(entry.Id);
                    if (preflightStoppingIds.Contains(entry.Id) || cancelledRequestIds.Contains(entry.Id) ||
                        callerCancelledIds.Contains(entry.Id) || cts.IsCancellationRequested ||
                        !PassesGateLocked(EpochOfLocked(entry.Id)))
                    {
                        // Stopped while it waited for this gate, whatever its check found (#112): never save it for approval;
                        // it waits behind Run on, or stays stopped to resume.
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
                    else
                    {
                        if (approvalNeeded is null && !awaitingResume)
                            nextEntries = StopReleasedLocked(entry.Id);
                        else
                            scheduler.StopWithoutScheduling(entry.Id);
                        if (pendingRequests.Remove(entry.Id, out var pending))
                        {
                            removedTurnId = pending.TurnId;
                            // A request whose check failed comes back in the quote, never consumed (#112).
                            RefuseLocked(pending.Request, CheckFailedReason);
                        }
                        // A Resume whose check failed stays stopped where it was; Resume tries it again.
                        if (resumingRuns.Remove(entry.Id, out var resuming)) RecordResumableLocked(resuming);
                        ClearApprovalIfIdleLocked();
                    }
                    if (!approvedMeanwhile)
                    {
                        preflightingIds.Remove(entry.Id);
                        RegisterLaunchLocked(nextEntries);
                        ReleaseCancellationLocked(entry.Id, cts);
                    }
                }
                if (!approvedMeanwhile)
                {
                    if (removedTurnId is not null) RemovePersistedQueuedTurn(removedTurnId);
                    if (requeuedSaved) Notify(OnChange);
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
            IReadOnlyList<AgentChatScheduler.Entry> fallbackNext = [];
            var refusedAtStart = false;
            var staleResume = false;
            var heldResume = false;
            var fullAtStart = false;
            var reservedRow = false;
            var heldAtStart = false;
            var yielded = false;
            var yieldSaved = false;
            var stopHeldSaved = false;
            string? refusedTurnId = null;
            // The commit gate keeps a save that is publishing a proposal from overwriting the row reserved here.
            lock (commitGate)
            lock (gate)
            {
                preflightingIds.Remove(entry.Id);
                if (preflightStoppingIds.Contains(entry.Id) || cancelledRequestIds.Contains(entry.Id) ||
                    callerCancelledIds.Contains(entry.Id) || cts.IsCancellationRequested ||
                    !PassesGateLocked(EpochOfLocked(entry.Id)))
                {
                    // Stopped between its check and its run: never start it. A stopped answer ends its question (#112). The gate
                    // at admission: a Stop since the authorizing action holds it as Stop does. A caller's cancellation is not Stop.
                    if (!PassesGateLocked(EpochOfLocked(entry.Id)) && !callerCancelledIds.Contains(entry.Id))
                        stopHeldIds.Add(entry.Id);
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
                else if (WriteReason?.Invoke() is not null)
                {
                    // Nothing starts while the chat can't write its project (r25 E1).
                    fallbackNext = HoldUnwritableLocked(entry.Id);
                    heldAtStart = true;
                    ReleaseCancellationLocked(entry.Id, cts);
                }
                else if (YieldsToEarlierLocked(entry))
                {
                    // On each scope, requests start in the order they were accepted (r21 A1): a checked request yields to an
                    // earlier-accepted one now waiting on an overlapping scope, such as a steer converted while this check
                    // was out. It goes back to its own place with its ID, number and authorization, and the earlier one
                    // starts first. Nothing admitted is ever moved. It is saved as it goes back (r22 B1): a request that
                    // started its check at once had no saved row, and one the chat can't hold comes back with the
                    // chat-full reason rather than waiting in memory only.
                    scheduler.RequeueFront(entry.Id);
                    ReleaseCancellationLocked(entry.Id, cts);
                    var hadRow = pendingRequests.TryGetValue(entry.Id, out var waiting) && waiting.TurnId is not null;
                    if (PersistQueuedLocked(entry.Id)) yieldSaved = !hadRow;
                    else
                    {
                        scheduler.RemoveQueuedWithoutScheduling(entry.Id);
                        // No row could be saved for it, so the quote names none (r23 FF5).
                        if (pendingRequests.Remove(entry.Id, out var dropped)) RefuseLocked(dropped.Request, ChatFullReason);
                    }
                    fallbackNext = ScheduleReleasedLocked();
                    yielded = true;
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
                            fallbackNext = StopReleasedLocked(entry.Id);
                        else
                            scheduler.StopWithoutScheduling(entry.Id);
                        ReleaseCancellationLocked(entry.Id, cts);
                        RefuseLocked(resuming.Run.Turn.Request, StaleResumeReason);
                    }
                    else switch (AdmitResumeLocked(entry.Id, resuming, turns[idx] with
                             {
                                 // A resume on another agent names it on its row as it goes out (#112).
                                 State = AgentTurnState.Running, Connector = LlmCatalog.WireId(connector.Id), Model = model,
                             }))
                    {
                    case ResumeAdmit.Held:
                        heldResume = true;
                        if (approvalNeeded is null && !awaitingResume)
                            fallbackNext = StopReleasedLocked(entry.Id);
                        else
                            scheduler.StopWithoutScheduling(entry.Id);
                        ReleaseCancellationLocked(entry.Id, cts);
                        break;
                    case ResumeAdmit.Full:
                        // The row can't hold the new stamp: the resume is refused and handed back before anything is sent,
                        // and its last valid checkpoint stays.
                        staleResume = true;
                        if (approvalNeeded is null && !awaitingResume)
                            fallbackNext = StopReleasedLocked(entry.Id);
                        else
                            scheduler.StopWithoutScheduling(entry.Id);
                        ReleaseCancellationLocked(entry.Id, cts);
                        // A Continue hands back the request it resumed, and the steers it caught.
                        RefuseLocked(resuming.Run.Turn.Request, ChatFullReason);
                        foreach (var steer in resuming.Run.PendingSteering)
                            RefuseSteerLocked(resuming, steer.Request, ChatFullReason);
                        resuming.Run.PendingSteering.Clear();
                        break;
                    default:
                        reservedRow = true;
                        resuming.Stopping = false;
                        resuming.Resumed = true;
                        resuming.SentSinceAdmission = false;
                        // A new admission starts clean: a write hold from the previous Continue must not make a later
                        // Stop look like another held resume (REGRESSIONS3).
                        resuming.HeldForWrite = false;
                        resuming.RunCancellation = cts;
                        resuming.Run.Turn = project.AgentThread!.Turns.First(item => item.Id == resuming.Run.Turn.Id);
                        savedAims[resuming.Run.Turn.Id] = new(resuming.Run.Turn.Request.Aim);
                        // The resumed request is what its row says: a row whose aim changed since the run ended (an Undo)
                        // takes its range and aimed change from that aim, as a fresh admission does (r20 Z2).
                        var saved = resuming.Run.Turn.Request;
                        if (saved.Aim != resuming.Committed.Aim)
                        {
                            resuming.Run.Range = AgentAimBounds.ResolveRange(saved.Aim, project);
                            resuming.Run.AimedChange = AimedChange(saved.Aim, project);
                        }
                        resuming.Committed = Bounds.Of(resuming.Run);
                        if (saved.Aim is not null) resuming.CommittedScope = AgentChatScope.Resolve(saved, project, OpenClipIdLocked);
                        live = resuming;
                        break;
                    }
                }
                else if (pendingRequests.Remove(entry.Id, out var pending))
                {
                    var turnId = pending.TurnId ?? AllocateTurnIdLocked();
                    var createdAt = pending.TurnId is { } persistedId
                        ? project.AgentThread?.Turns.FirstOrDefault(item => item.Id == persistedId)?.CreatedAt ?? now()
                        : now();
                    // A queued request re-checks its mark when it goes out, not when it was queued (ADR-R48).
                    (var request, var cut) = Outgoing(pending.Request);
                    var turn = new AgentTurn(turnId, AgentTurnKind.Agent, createdAt, request,
                        LlmCatalog.WireId(connector.Id), model, "", [], AgentTurnState.Running, [], [], []);
                    // An answer carries its question only while the question is open, read from the project before the running
                    // row is saved, and never closed by the answer's own row (#114 round 8, XM4).
                    var answered = pending.Answers is { } asked && OpenQuestionsLocked(turnId).Any(item => item.Turn == asked.Turn)
                        ? asked.Question.Text : null;
                    // Admission is the first of the row aim's two writers: the request's own aim (r19 W1).
                    savedAims[turn.Id] = new(turn.Request.Aim);
                    if (!(reservedRow = AdmitRowLocked(turn)))
                    {
                        savedAims.Remove(turn.Id);
                        // The chat can't save the running row: refuse the request into the quote before anything is
                        // sent, even with a free slot. A saved queued row goes with it, so nothing on disk waits for an
                        // entry the scheduler no longer has, and no request is both quoted and saved.
                        RefuseLocked(pending.Request, ChatFullReason);
                        refusedTurnId = pending.TurnId;
                        fullAtStart = true;
                        fallbackNext = StopReleasedLocked(entry.Id);
                        ReleaseCancellationLocked(entry.Id, cts);
                    }
                    else
                    {
                        var run = new Run(turn, AgentAimBounds.ResolveRange(request.Aim, project), entry.Id, entry.Scope)
                        {
                            Question = answered,
                            Answers = answered is null ? null : pending.Answers?.Turn,
                            // A steer that waited keeps the row it took when it was accepted (#114 V3).
                            AimedChange = pending.Steer is { } steer ? steer.Row : AimedChange(request.Aim, project),
                            OwnAim = pending.Request.Aim?.Kind == AgentAimKind.Mark ? request.Aim : null,
                        };
                        live = new LiveRun(run, now())
                        {
                            RunCancellation = cts,
                            UnsentRequest = pending.Request,
                            UnsentAnswers = pending.Answers,
                            UnsentSteer = pending.Steer,
                        };
                        if (project.AgentThread?.Turns.FirstOrDefault(item => item.Id == turn.Id) is { } admitted)
                            live.Run.Turn = admitted;
                        unsentTurnIds.Add(turn.Id);
                        // Said when the run's first request goes out, and not at all if it never does (#114 H4, I4).
                        if (cut is { } cutAim) live.Provisional.Add(() => Notify(MarkCut, cutAim));
                    }
                }
                else
                {
                    if (approvalNeeded is null && !awaitingResume)
                        fallbackNext = StopReleasedLocked(entry.Id);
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
                    scheduler.SetTurn(entry.Id, live.Run.Turn.Id);
                }
                RegisterLaunchLocked(fallbackNext);
            }

            if (reservedRow) Notify(OnChange);
            if (fullAtStart && refusedTurnId is not null) RemovePersistedQueuedTurn(refusedTurnId);

            if (refusedAtStart)
            {
                if (refusedTurnId is not null) RemovePersistedQueuedTurn(refusedTurnId);
                // Relaunched by a Run on since the Stop (SM6): it starts again, so no Stopped is said over it.
                if (!fallbackNext.Any(item => item.Id == entry.Id)) SetPreflightStatus(new SessionStatus.Stopped());
            }
            if (heldAtStart || stopHeldSaved || yieldSaved) Notify(OnChange);
            if (staleResume || fullAtStart || heldAtStart || yielded || heldResume) RefreshStatusAndNotify();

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
            lock (gate)
            {
                // A throw before the transition must not leave the id checking, and a relaunch's own source must stay.
                if (entryCancellations.TryGetValue(entry.Id, out var current) && ReferenceEquals(current, cts))
                    preflightingIds.Remove(entry.Id);
                ReleaseCancellationLocked(entry.Id, cts);
            }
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
        // The question the turn ended with (#114): its steers are quoted, never sent on.
        Question? asked = null;
        var resumable = false;
        var waitsForApproval = false;
        // A check between steps that failed (r17 R2): the turn ended before it took its steers.
        var checkFailed = false;
        var toolDiscoveryFailed = false;
        var chatFullAtGate = false;
        var quotedOriginal = false;
        var saveFailed = false;

        try
        {
            if (!harness) Save(live.Run.Turn);
            var index = 0;
            var badReply = false;
            var continuedForSteering = false;
            AgentChatReply? carriedReply = null;
            while (index < stepBudget || live.Run.Feedback is not null && live.Run.DidMatchRetry)
            {
                var steeringOnly = continuedForSteering;
                continuedForSteering = false;
                if (live.Stopping || ct.IsCancellationRequested) break;
                SessionStatus? checkedBlocker = null;
                if (index > 0)
                {
                    // A check that throws, such as a local server's malformed model entry, ends like a failed check: its
                    // steers come back in the quote with the check's reason, never sent on their own (r18 V3). One thrown
                    // after Stop or cancellation is left to the Stop check below.
                    try { checkedBlocker = HeldBlocker(await PreflightAsync(ct)); }
                    catch (Exception error) when (!ct.IsCancellationRequested && error is not OperationCanceledException &&
                                                  error is not LlmException { Error.Kind: LlmErrorKind.Cancelled })
                    {
                        checkedBlocker = new SessionStatus.Unavailable(new ConnectorStatus.Unavailable(UncheckedConnectorReason));
                    }
                }
                // Stop is checked again after the check's await, through the gate: a turn the creator stopped meanwhile ends
                // stopped, nothing more goes out even when the check said ready or asked for a key, and it never waits for
                // approval (#112, #114 Y5, I8).
                bool mayGoOn;
                lock (gate) mayGoOn = PassesGateLocked(live.Epoch, live);
                if (!mayGoOn || ct.IsCancellationRequested) break;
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
                        checkFailed = blocker is not SessionStatus.ApprovalRequired;
                        outcome = blocker;
                        resumable = true;
                        Finish(live, blocker);
                        return;
                    }
                }
                // The steers are taken before any of them is said to have lost its mark, so one accepted meanwhile waits for
                // the next request (#114 H4). Only the steers taken here move the run: they aim the request being built, and
                // reach the saved row only when it crosses the connector gate (r19 W1). A pending steer changes nothing.
                Steer[] taken;
                lock (gate)
                {
                    taken = [.. live.Run.PendingSteering];
                    live.Run.PendingSteering.Clear();
                    live.Undispatched.AddRange(taken);
                    live.Progress = live.Run.Turn.Summary;
                    live.Step = index + 1;
                }
                Retarget(live.Run, taken);
                var adopted = await AdoptSteeredScopeAsync(live, steeringOnly, ct);
                if (adopted == SteeredStep.Stopped) break;
                if (adopted == SteeredStep.FinishTurn)
                {
                    if (carriedReply is not { } earlier) break;
                    var earlyMismatch = AgentChatMatch.Missing(earlier.Say, live.Run.Turn.Changes, live.Run.Claims, [Project]);
                    Next = earlier.Next;
                    FinalizeChecks(live.Run, ct, earlyMismatch);
                    if (live.Stopping || ct.IsCancellationRequested) break;
                    if (earlier.Learn is not null) RecordLearning(earlier.Learn, live.Run.Turn);
                    outcome = new SessionStatus.Finished();
                    Finish(live, outcome);
                    return;
                }
                if (adopted == SteeredStep.BuildApply)
                {
                    // Each steer re-checks its mark as it goes out; a cut mark is said when the request goes out (#114 I4).
                    var steers = taken.Select(steer => Outgoing(steer.Request)).ToArray();
                    lock (gate)
                    {
                        live.StagedSteering.AddRange(steers.Select(item => item.Request));
                        live.Run.OutgoingMarks.AddRange(steers.Select(item => item.Request.Aim).OfType<AgentAim>().Where(aim => aim.Kind == AgentAimKind.Mark));
                        if (steers.Select(item => item.Cut).OfType<AgentAim>().FirstOrDefault() is { } cut)
                            live.Provisional.Add(() => Notify(MarkCut, cut));
                    }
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
                        var pictures = NewMarkPictures(live.Run);
                        // The picture notices are told with the step's first request, and by a retry only when what it carries
                        // changed (#114 PM1, PW2).
                        PictureCounts? told = null;
                        raw = await CompleteAsync(async _ =>
                        {
                            // Everything awaited comes first: the project digest, then the pictures. The marks are checked
                            // against the live project after that, and the request is built from that check with nothing
                            // awaited in between; a picture whose mark was cut leaves its slot to the next mark (#114 K2, K3).
                            // An edit after the build and before the connector gets it builds it again (#112).
                            var digest = await DigestAsync(live.Run, ct);
                            long revision;
                            do
                            {
                                await FillPicturesAsync(pictures, live, ct);
                                revision = ProjectRevision;
                            }
                            while (RecheckMarks(live, pictures) && pictures.HasMore && !live.Stopping && !ct.IsCancellationRequested);
                            // A run stopped or cancelled while its preparation was awaited builds nothing: the chat that
                            // supplies its context may be gone (r23 C4).
                            if (live.Stopping || ct.IsCancellationRequested) throw new OperationCanceledException(ct);
                            var counts = NotePictures(live, pictures, told);
                            var request = MakeRequest(live.Run, digest, pictures, OutboundSteering(live));
                            // Only a picture that goes out counts as sent; the gate right before the connector decides that.
                            MarkSent(live.Run, pictures);
                            told = counts;
                            return (request, revision);
                        }, live, ct);
                        // The look's pictures went out with this request and its retries; they never go again.
                        live.Run.Images = [];
                        live.Run.WaitingLooks.Clear();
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
                // A question ends its turn, finalized like a finished one: its check refreshed if stale and its refusal said.
                // The saved summary holds the question, so the transcript and the next request's history have it (#114 V1,
                // V10). The turn's slot frees, so the clip's next queued request starts. It stays on the clip of the request
                // that asked it: Finish saves the aim that went out (r17 R6, r18 V2).
                if (reply.Question is { } question && Mode != AgentMode.Claude)
                {
                    FinalizeChecks(live.Run, ct, refreshOnly: true);
                    live.Run.Turn = live.Run.Turn with { Summary = AgentChatPrompt.QuestionSummary(reply.Say, question.Text) };
                    asked = question;
                    outcome = new SessionStatus.Waiting(question);
                    Finish(live, outcome);
                    return;
                }
                // Steers accepted while the reply was on its way keep their aim until the next step takes them, after its
                // check: a check that fails quotes them and leaves the row on the aim that went out (r18 V6).
                if (!reply.Done)
                {
                    if (harness) throw AgentChatPrompt.Invalid($"The {harnessName} session did not finish its turn.");
                    continue;
                }
                // A look in the same reply as done waits until its pictures were seen: the next request carries them.
                if (!harness && live.Run.Images.Count > 0 && index < stepBudget) continue;
                bool hasSteering;
                lock (gate) hasSteering = live.Run.PendingSteering.Count > 0;
                if (!harness && hasSteering && index < stepBudget)
                {
                    continuedForSteering = true;
                    carriedReply = reply;
                    continue;
                }
                var mismatch = AgentChatMatch.Missing(reply.Say, live.Run.Turn.Changes, live.Run.Claims, [Project]);
                if (mismatch is not null && !harness && !live.Run.DidMatchRetry)
                {
                    live.Run.DidMatchRetry = true;
                    live.Run.Feedback = $"Your summary mentions {mismatch}, but no {mismatch} change was made. Fix it or correct the summary.";
                    continue;
                }
                Next = reply.Next;
                FinalizeChecks(live.Run, ct, mismatch);
                if (live.Stopping || ct.IsCancellationRequested) break;
                if (reply.Learn is not null) RecordLearning(reply.Learn, live.Run.Turn);
                outcome = new SessionStatus.Finished();
                Finish(live, outcome);
                return;
            }
            if (live.Stopping || ct.IsCancellationRequested)
            {
                outcome = new SessionStatus.Stopped();
                lock (gate)
                    resumable = live.HeldForWrite && live.Resumed && !unsentTurnIds.Contains(live.Run.Turn.Id);
                bool rowRunning;
                lock (gate)
                    rowRunning = project.AgentThread?.Turns.Any(turn => turn.Id == live.Run.Turn.Id && turn.State == AgentTurnState.Running) == true;
                // A break out of preparation never publishes a stopped row for a request that did not go out (KK10).
                if (live.HeldForWrite && (live.UnsentRequest is not null || !rowRunning)) return;
                Finish(live, outcome);
            }
            else
            {
                outcome = new SessionStatus.Budget(stepBudget);
                resumable = true;
                Finish(live, outcome);
            }
        }
        catch (ChatFullAtGateException) when (!live.Stopping && !ct.IsCancellationRequested)
        {
            // The chat couldn't hold the aim this step would go out with: the step never went, its steers come back with the
            // chat-full reason, and the row keeps the aim it had (r20 Z1).
            chatFullAtGate = true;
            outcome = new SessionStatus.Failed(ChatFullReason);
            try { Finish(live, outcome); }
            catch (Exception)
            {
                saveFailed = true;
                SettleUnsaved(live, stopped: false);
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
            // A run whose request never reached its connector has nothing to continue (r19 W2): Continue would send it a
            // second time, after its question's card could already answer again (r18 V4). Try Again resends it instead.
            // A Continue stopped because the chat couldn't write its project keeps its Continue (r25 E1, JJ6).
            lock (gate)
            {
                resumable = (outcome is not SessionStatus.Stopped || live.HeldForWrite && live.Resumed)
                    && !unsentTurnIds.Contains(live.Run.Turn.Id);
            }
            // A request held because the chat couldn't write its project never went out: its row waits again rather than
            // ending stopped (r25 E1).
            // A held resume whose row the editor never took keeps the checkpoint it had and its Continue (JJ6).
            if (outcome is SessionStatus.Stopped && live.HeldForWrite)
            {
                bool rowRunning;
                lock (gate)
                    rowRunning = project.AgentThread?.Turns.Any(turn => turn.Id == live.Run.Turn.Id && turn.State == AgentTurnState.Running) == true;
                if (live.UnsentRequest is not null || !rowRunning) return;
            }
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
                savedAims.Remove(live.Run.Turn.Id);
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

                // Notices about a request that never went out are dropped with it (#114 I4).
                live.Provisional.Clear();
                if (asked is not null && !PassesGateLocked(live.Epoch, live))
                {
                    // Stop landed while the question was being saved: it never opens (#112), and its steers come back as
                    // stopped.
                    questions.Remove(TurnKey.Of(live.Run.Turn));
                    asked = null;
                    outcome = new SessionStatus.Stopped();
                }
                {
                    // What the run sends next, if it is continued or tried again, is what its row says (r20 Z2, Z6).
                    live.Committed.Restore(live.Run);
                    live.Run.Scope = live.CommittedScope;
                    live.StagedSteering.Clear();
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
                        RecordResumableLocked(live, failed: outcome is SessionStatus.Failed or SessionStatus.ModelUnavailable);
                    }
                    live.WaitsForApproval = false;
                    var undelivered = TakeUndeliveredLocked(live);
                    var droppedSteering = new List<AgentRequest>();
                    // A stop hands back every steer it caught before they went out, into the quote (#112), even when it landed
                    // after the turn finished: nothing goes to the agent after Stop.
                    var stopping = outcome is SessionStatus.Stopped || !PassesGateLocked(live.Epoch, live);
                    if (asked is not null)
                    {
                        // A turn that ends with a question sends none of its steers on: the question comes first (#114 I6).
                        // Requests the creator queued stay and go out in order.
                        foreach (var item in undelivered) RefuseSteerLocked(live, item.Request, AskedFirstReason);
                    }
                    else if (stopping)
                    {
                        // A fresh request stopped before it ever reached the connector comes back too: its row ends stopped,
                        // and the quote names that row when the chat kept it (r24 HH5).
                        if (live.UnsentRequest is { } unsent)
                        {
                            if (live.HeldForWrite) HoldUnsentLocked(live, unsent);
                            else
                            {
                                // The quote holds this request, so the failed line must not offer it again (FF4).
                                RefuseLocked(unsent, StoppedBeforeSentReason, KeptRowLocked(live.Run.Turn.Id));
                                quotedOriginal = true;
                            }
                        }
                        live.UnsentRequest = null;
                        live.UnsentAnswers = null;
                        live.UnsentSteer = null;
                        foreach (var item in undelivered) RefuseSteerLocked(live, item.Request, StoppedBeforeSentReason);
                    }
                    else if (chatFullAtGate)
                    {
                        // Refused at its first gate, the request itself never went out: it comes back in the quote too, with
                        // its steers, and Try Again doesn't offer it a second time (r21 A2).
                        if (live.UnsentRequest is { } unsent)
                        {
                            // It carries the row it came from, kept with the aim it was admitted with (r22 DD6).
                            RefuseLocked(unsent, ChatFullReason, live.Run.Turn.Id);
                            quotedOriginal = true;
                        }
                        live.UnsentRequest = null;
                        live.UnsentAnswers = null;
                        live.UnsentSteer = null;
                        foreach (var item in undelivered) RefuseSteerLocked(live, item.Request, ChatFullReason);
                    }
                    else if (checkFailed)
                    {
                        // A failed check between steps ends the turn before it took its steers: they were meant for this
                        // turn, so they come back in the quote with the check's reason, never as requests of their own (r17
                        // R2, as main's dropsUnsent). Queued work and a key hold's steers, which wait for Allow, are untouched.
                        foreach (var item in undelivered) RefuseSteerLocked(live, item.Request, CheckFailedReason);
                    }
                    if (undelivered.Length > 0 && !stopping && asked is null && !checkFailed && !chatFullAtGate)
                    {
                        // A converted steer keeps its steer's acceptance number and waits at that place among every waiting
                        // request, whichever run finished first (r20 Z3).
                        for (var idx = undelivered.Length - 1; idx >= 0; idx--)
                        {
                            var open = OpenClipIdLocked;
                            var item = undelivered[idx];
                            var stamped = item.Request with { Aim = item.Request.Aim ?? live.Run.Turn.Request.Aim ?? AgentAim.Clip(open) };
                            var scope = AgentChatScope.Resolve(stamped, project, open);
                            var reqId = AllocateRequestIdLocked();
                            // It keeps the row it aimed at when it was accepted (#114 V3), for as long as the session holds it.
                            pendingRequests[reqId] = new(stamped, null, Steer: item);
                            // A steer turned into a request inherits its run's epoch.
                            entryEpochs[reqId] = live.Epoch;
                            scheduler.EnqueueWithoutScheduling(AgentChatScheduler.Entry.For(reqId, stamped, scope), stamped.Acceptance);
                            if (PersistQueuedLocked(reqId)) steeringSaved = true;
                            else
                            {
                                scheduler.RemoveQueuedWithoutScheduling(reqId);
                                pendingRequests.Remove(reqId);
                                droppedSteering.Insert(0, item.Request);
                            }
                        }
                    }
                    // Steering the chat can't hold is refused on its own line, not in this turn's status.
                    foreach (var item in droppedSteering) RefuseSteerLocked(live, item, ChatFullReason);
                    // A turn its check stopped for spending approval shows as stopped; the banner asks for the approval.
                    lastTerminalStatus = waitsForApproval ? new SessionStatus.Stopped() : outcome;
                    // Try Again resends the request whose run failed, never another that ran beside it (#112).
                    // A request the quote took back has nothing to resend, so no older failure stands in for it (r22 B2).
                    if (outcome is SessionStatus.Failed)
                    {
                        failedRequest = quotedOriginal ? null : live.Run.Turn.Request;
                        failedRun = quotedOriginal ? null : (live.Run.Turn.Id, live.Run.Answers);
                    }
                    if (selfResume)
                    {
                        approvalStoppedRuns.Add(live);
                        ResumeApprovalStoppedRunsLocked();
                    }
                    nextEntries = FinishReleasedLocked(live.Run.RequestId);
                    shouldLaunchNext = nextEntries.Count > 0 && approvalNeeded is null;
                    // Each follower's check is registered here, by its own epoch; it starts after the terminal notification.
                    if (shouldLaunchNext) RegisterLaunchLocked(nextEntries);
                }
            }

            if (steeringSaved) Notify(OnChange);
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

    /// <summary>The check a turn ends with. A finished turn checks the final clip unless its own check still matches; a turn
    /// that ends with a question runs a stale check again and keeps none it didn't make. Both say why a change was refused
    /// or claimed without being made (#114 V10).</summary>
    private void FinalizeChecks(Run run, CancellationToken ct, string? mismatch = null, bool refreshOnly = false)
    {
        // The explicitly checked clip, unless a later step removed it; then this turn's own clip scope, then the open clip.
        var currentProject = Project;
        var liveIds = currentProject.Edits.Clips.Select(c => c.Id).ToHashSet(StringComparer.Ordinal);
        var prior = run.Checked;
        var checkedClip = prior?.ClipId is { } checkedId && liveIds.Contains(checkedId) ? checkedId : null;
        var scopedClip = run.Scope.TargetClipId is { } scopeId && liveIds.Contains(scopeId) ? scopeId : null;
        var openClip = OpenClipId is { } openId && liveIds.Contains(openId) ? openId
            : currentProject.Edits.ActiveClipId is { } activeId && liveIds.Contains(activeId) ? activeId : null;
        var clip = checkedClip ?? scopedClip ?? openClip ?? currentProject.Edits.Clips.FirstOrDefault()?.Id;
        var explicitTargets = prior?.Targets ?? [];
        var names = explicitTargets.Concat(TimelineCheck.NamedPlatforms(run.Turn.Request.Text)
            .Except(explicitTargets, StringComparer.OrdinalIgnoreCase)).ToArray();
        var stale = prior is null || prior.Value.Project != (currentProject with { AgentThread = null }) || explicitTargets.Count != names.Length;
        if (refreshOnly ? run.Turn.Check is not null && stale : stale || run.Turn.Check is null)
        {
            run.Turn = run.Turn with { Check = null };
            if (clip is not null)
            {
                try
                {
                    var result = check is null ? HarnessTools.CheckTimeline(currentProject, clip, names, sharedRoot, projectPath)
                        : JsonNode.Parse(check(currentProject, clip, names).GetRawText());
                    run.Turn = run.Turn with { Check = ReadCheck(result) };
                }
                catch (Exception) when (!ct.IsCancellationRequested) { }
            }
        }
        if (mismatch is not null) AppendCheck(run, $"Claude said it added {mismatch}, but nothing changed there.");
        if (run.Refusal is not null) AppendCheck(run, $"Couldn't make this change: {run.Refusal}");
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
        if (StartingToolHost is { } starting) await starting(turnToken);
        using var host = new HarnessHttp(rpc);
        lock (gate)
        {
            live.ActiveHarness = host;
            live.HarnessCancellation = cancellation;
        }
        try
        {
            var pictures = NewMarkPictures(live.Run);
            PictureCounts? told = null;
            RawCompletion answer;
            while (true)
            {
                // Everything awaited comes first: the tool host, then the pictures. The marks are checked against the live
                // project after that, and the request and the tools' view of the run come from that check with nothing
                // awaited in between (#114 K2, K3). An edit after the build and before the connector gets it builds it
                // again (#112).
                long revision;
                do
                {
                    await FillPicturesAsync(pictures, live, turnToken);
                    revision = ProjectRevision;
                }
                while (RecheckMarks(live, pictures) && pictures.HasMore && !live.Stopping && !turnToken.IsCancellationRequested);
                // A run stopped or cancelled while its preparation was awaited builds nothing (r23 C4).
                if (live.Stopping || turnToken.IsCancellationRequested) throw new OperationCanceledException(turnToken);
                var counts = NotePictures(live, pictures, told);
                var learnings = LearningsBlock(live.Run.Turn);
                bool keyApproved;
                string instruction;
                lock (gate)
                {
                    keyApproved = KeyApprovedLocked;
                    var aim = AimContext(live.Run);
                    instruction = prompt.HarnessInstruction(OutgoingTurn(live.Run), History(live.Run.Turn.Id), aim, SteeringJson(OutboundSteering(live)),
                        ReviewLevel, ModeLocked == AgentMode.Claude, NotesBlock(live.Run.Turn.Request, aim), project.StyleKit, learnings);
                }
                var request = new LlmRequest(LlmFeature.AgentChat, prompt.HarnessSystem, null, instruction, "agent_turn",
                    prompt.HarnessSchema, 4096, effort, TimeSpan.FromSeconds(120), null, "agent-chat-session-v1")
                    { AgentChatKeyApproved = keyApproved, HarnessConnection = host.Connection };
                if (pictures.Images.Count > 0) request = request with { Images = pictures.Images.Select(picture => picture.Image).ToArray() };
                MarkSent(live.Run, pictures);
                told = counts;
                try
                {
                    answer = await SendWithThoughtsAsync(request, live, turnToken, revision);
                    break;
                }
                catch (ProjectMovedException)
                {
                    // Built again from the edited project, never refused (#112).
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
                // A live session gets a look's pictures in that tool's own result, once.
                live.Run.Images = [];
                live.Run.WaitingLooks.Clear();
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

    /// <summary>Builds the request and hands it to the connector. The hand-off awaits after the build, so when the project
    /// moved after the build and before the connector got it, it builds again from the edited project, never refusing it
    /// (#112).</summary>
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
        var committing = false;
        var commitLocked = false;
        try
        {
            Task<RawCompletion> sending;
            Action[] notices;
            // A commit takes the commit gate first, as every row writer does, so a save publishing a proposal can't put the
            // old row back over it (r21 A6).
            lock (gate) commitLocked = RowNeedsCommitLocked(live);
            if (commitLocked) Monitor.Enter(commitGate);
            try
            {
                lock (gate)
                {
                    // Stop and cancellation are checked again right before the request goes out: nothing reaches the connector
                    // after a stop, whatever was awaited while the request was built (#112).
                    // The project must be writable, and the editor must hold this run's row, right before an admission's
                    // first send (r25 E1, II7): an Undo of Locate, for one, can take both away after admission. Otherwise the
                    // run stops here, and a request that never went out waits behind Run on with its row.
                    if (!live.SentSinceAdmission && (WriteReason?.Invoke() is not null || AdmitsRunningRow?.Invoke(live.Run.Turn.Id) == false))
                    {
                        live.HeldForWrite = true;
                        live.Stopping = true;
                        throw new OperationCanceledException(ct);
                    }
                    // The gate's third point (#112).
                    if (!PassesGateLocked(live.Epoch, live) || ct.IsCancellationRequested) throw new OperationCanceledException(ct);
                    if (projectRevision != builtAt) throw new ProjectMovedException(projectRevision);
                    // The second of the row aim's two writers: the aim of what goes out, after rechecks, rebuilds and taken steers
                    // (r19 W1). When it differs from the saved aim or from the row as it is now (an Undo can restore an older row or
                    // take it away, r21 A4), it is committed to the row here, before the request goes out, with the same bounded
                    // record as any checkpoint and no callback; the chat hears it once the send is under way. When the chat can't
                    // hold it, the request doesn't go out (r20 Z1).
                    var delivered = live.Run.Turn.Request.Aim;
                    committing = RowNeedsCommitLocked(live);
                    // Needed only since the first look: build again and come back with the commit gate.
                    if (committing && !commitLocked) throw new ProjectMovedException(projectRevision);
                    if (committing)
                    {
                        var before = savedAims.GetValueOrDefault(live.Run.Turn.Id);
                        savedAims[live.Run.Turn.Id] = new(delivered);
                        try
                        {
                            var thread = project.AgentThread ?? new AgentThread(ThreadIdLocked, ModeLocked, []);
                            var turn = live.Run.Turn;
                            if (thread.Turns.FirstOrDefault(existing => existing.Id == turn.Id) is { } current)
                                turn = turn with { Events = current.Events, Offers = current.Offers };
                            project = RecordRowLocked(turn, project with { AgentThread = thread }, thread.Id);
                            projectRevision++;
                        }
                        catch (AgentTurnException error)
                        {
                            if (before is null) savedAims.Remove(live.Run.Turn.Id);
                            else savedAims[live.Run.Turn.Id] = before;
                            // Only a thread that can't take the row is full (r25 E1, JJ6). A row the editor's project no longer
                            // runs (its write was refused) holds the run as an unwritable project does.
                            if (error.Error == AgentTurnError.ThreadFull) throw new ChatFullAtGateException();
                            live.HeldForWrite = true;
                            live.Stopping = true;
                            throw new OperationCanceledException(ct);
                        }
                        // An explicit aim needs no default clip, so no outside reader runs after the Stop check (r21 BB1).
                        if (delivered is not null) live.CommittedScope = live.Run.Scope;
                    }
                    live.Committed = Bounds.Of(live.Run);
                    live.CommittedScope = live.Run.Scope;
                    // The request goes out: its steers count as sent, and its notices are told now, outside the lock (#114 Y5, I4).
                    if (live.StagedSteering.Count > 0)
                    {
                        live.Run.Steering.AddRange(live.StagedSteering);
                        live.StagedSteering.Clear();
                    }
                    live.Undispatched.Clear();
                    live.UnsentRequest = null;
                    live.UnsentAnswers = null;
                    live.UnsentSteer = null;
                    live.SentSinceAdmission = true;
                    unsentTurnIds.Remove(live.Run.Turn.Id);
                    reachedConnectorTurnIds.Add(live.Run.Turn.Id);
                    if (live.Run.Answers is { } asked) answeredQuestions[TurnKey.Of(live.Run.Turn)] = asked;
                    notices = [.. live.Provisional];
                    live.Provisional.Clear();
                    live.ThoughtAttempt = attempt;
                    sending = connector.SendAsync(request with { OnThought = PublishAsync }, model, ct);
                }
            }
            finally { if (commitLocked) Monitor.Exit(commitGate); }
            foreach (var notice in notices) notice();
            if (committing) Notify(OnChange);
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
        _ => new SessionStatus.Failed(ActionMessage((error as LlmException)?.Error) ?? "The chat step failed. The project and paid output are intact.")
    };

    /// <summary>What chat says about a failure the user can act on: sign in, wait, or pick another model. The words are fixed: a
    /// service's own text can hold a path, a plan or a local server has no key to limit, and a chat request holds more than the
    /// transcript.</summary>
    private string? ActionMessage(LlmError? error)
    {
        if (error is null) return null;
        var service = connector.Id switch
        {
            ConnectorId.ClaudeCode => "Claude Code",
            ConnectorId.Codex => "Codex",
            _ => new LlmCatalog(sharedRoot).Provider(connector.Id)["label"]!.GetValue<string>()
        };
        var wait = error.RetryAfter is { } after
            ? "in " + ((int)Math.Clamp(Math.Ceiling(after.TotalSeconds), 0, 86400)).ToString(System.Globalization.CultureInfo.InvariantCulture) + " s" : "in a minute";
        return error.Kind switch
        {
            LlmErrorKind.PlanLimit => $"{service} reported a usage limit. Check your account's usage and billing, or pick another agent. Your edits are saved.",
            LlmErrorKind.RateLimited => $"{service} is limiting requests. Try again {wait}. Your edits are saved.",
            LlmErrorKind.ContextTooLong => "This request is too large for the model. Pick a model with a larger context. Your edits are saved.",
            LlmErrorKind.CliSignedOut or LlmErrorKind.Overloaded or LlmErrorKind.QuotaExceeded or LlmErrorKind.Unauthorized or LlmErrorKind.CliMissing
                or LlmErrorKind.CliTooOld or LlmErrorKind.CliNetworkUnreachable => LlmErrors.Create(error.Kind, service, detail: error.Reason).Error.UserMessage,
            _ => null
        };
    }

    /// <summary>The thread needs spending approval (#112): nothing new starts until Allow. A Resume stays stopped for Allow
    /// to resume, and a request is requeued at the front and saved as an ordinary queued row (an answer keeps its question),
    /// or refused when the chat can't hold it. Returns what starts instead.</summary>
    private IReadOnlyList<AgentChatScheduler.Entry> HoldForApprovalLocked(string entryId, AgentChatApproval approval)
    {
        AwaitApprovalLocked(approval);
        if (resumingRuns.Remove(entryId, out var resuming))
        {
            // A Resume stays stopped and resumable, as main does, and Allow resumes it.
            scheduler.StopWithoutScheduling(entryId);
            approvalStoppedRuns.Add(resuming);
            RecordResumableLocked(resuming);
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
        return ScheduleReleasedLocked();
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
        var hasUnboundVersions = live.Run.Turn.Changes.Any(change => change.State == AgentChangeState.Applied && change.HasAlternates && change.Patch.Count == 0);
        var state = outcome switch
        {
            SessionStatus.Finished => (currentMode == AgentMode.Claude && !hasUnboundVersions) ||
                (live.Run.Turn.Changes.Count == 0 && live.Run.Turn.Offers.Count == 0) ? AgentTurnState.Kept : AgentTurnState.Pending,
            // A question ends its turn: it is finished, and its rows wait for review as usual (#114 round 8).
            SessionStatus.Waiting => live.Run.Turn.Changes.Count == 0 && live.Run.Turn.Offers.Count == 0 ? AgentTurnState.Kept : AgentTurnState.Pending,
            SessionStatus.Failed or SessionStatus.ModelUnavailable => live.Run.Turn.Changes.Count == 0 ? AgentTurnState.Failed : AgentTurnState.Partial,
            _ => AgentTurnState.Stopped
        };
        live.Run.Turn = live.Run.Turn with { State = state, CompletedAt = outcome is SessionStatus.Finished or SessionStatus.Waiting ? now() : null };
        // The card is recorded before the save, so whoever the save tells sees the open question.
        if (outcome is SessionStatus.Waiting waiting) lock (gate) questions[TurnKey.Of(live.Run.Turn)] = waiting.Question;
        Save(live.Run.Turn);
    }

    public const string ChatFullReason = "This chat is full. Start a new chat or remove queued requests.";
    /// <summary>A request or steer a stop (or its caller's cancellation) caught before it went out comes back with this
    /// (#112).</summary>
    public const string StoppedBeforeSentReason = "Stopped before this went out, so nothing was sent. Send it again.";

    /// <summary>A request whose connector check failed comes back with this in the quote (#112).</summary>
    public const string CheckFailedReason = "The agent couldn't take this, so nothing was sent. Send it again.";

    /// <summary>A steer its turn left when it ended with a question (#114 I6): the question comes first.</summary>
    public const string AskedFirstReason = "The agent asked a question first. Answer it, or send this again.";

    /// <summary>The project moved after the request was built and before the connector got it, to
    /// <paramref name="revision"/>: the request is built again from the edited project, never refused (#112). The hand-off
    /// awaits between the build and the connector, so an update can land there.</summary>
    private sealed class ProjectMovedException(long revision) : Exception("The project changed before the request went out.")
    {
        public long Revision { get; } = revision;
    }
    public const string StaleResumeReason = "This request is no longer in the chat history, so it can't resume. Send it again to start over.";

    /// <summary>A request refused after <see cref="SendAsync"/> returned, as when its preflight can't save it while it
    /// waits. The app quotes it with its reason and its own Edit and Dismiss; it never shares a status with other turns.
    /// No request is both refused here and kept as a saved row.</summary>
    /// <param name="Request">The request as the creator sent it.</param>
    /// <param name="Reason">Why it didn't go out, in the composer's words.</param>
    /// <param name="Key">Names the request for as long as the app shows it (#112).</param>
    /// <param name="Sequence">The order the chat accepted it in (#112).</param>
    /// <param name="SourceTurnId">The saved row it came from, when one was kept, such as the row of a request the full chat
    /// refused at its first gate (r22 DD6); null otherwise.</param>
    public sealed record RefusedRequest(AgentRequest Request, string Reason, string Key, long Sequence, string? SourceTurnId = null);

    private readonly List<RefusedRequest> refusedRequests = [];
    private long acceptanceClock;

    /// <summary>The next number in the order the chat accepts requests in (#112). The app takes one for a request refused
    /// before it was accepted, so everything handed back shares one order.</summary>
    public long NextSequence() => Interlocked.Increment(ref acceptanceClock);

    private AgentRequest AcceptedLocked(AgentRequest request) => request.Acceptance is null ? request with { Acceptance = NextSequence() } : request;

    /// <summary>A refusal returned before the chat accepted the request (#112).</summary>
    public sealed record Refusal(string Reason);

    /// <summary><see cref="SendAsync"/> with the whole refusal (#112). Try Again passes the <see cref="FailedRequest"/> it
    /// sends again as <paramref name="retries"/>.</summary>
    public async Task<Refusal?> SubmitAsync(AgentRequest request, CancellationToken ct = default, bool startsNewTurn = false,
        Action? onAccepted = null, TurnKey? answering = null, AgentRequest? retries = null) =>
        await SendAsync(request, ct, startsNewTurn, onAccepted, answering, retries) is { } reason ? new(reason) : null;

    /// <summary><see cref="SteerAsync"/> with the whole refusal (#112); a steer with no running turn to steer is sent, possibly
    /// as an answer.</summary>
    public async Task<Refusal?> SubmitSteerAsync(AgentRequest request, CancellationToken ct = default, Action? onAccepted = null) =>
        await SteerAsync(request, ct, onAccepted) is { } reason ? new(reason) : null;

    private void RefuseLocked(AgentRequest request, string reason, string? sourceTurnId = null)
    {
        var sequence = request.Acceptance ?? NextSequence();
        refusedRequests.Add(new(request, reason, "request-" + sequence.ToString(System.Globalization.CultureInfo.InvariantCulture), sequence,
            sourceTurnId));
    }

    /// <summary>The aim a steer handed back from <paramref name="live"/> keeps (#112): its own, otherwise the steered turn's,
    /// so Edit sends it to the same clip whatever is open then.</summary>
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
    private bool PersistQueuedLocked(string requestId, DateTimeOffset? createdAt = null,
        IReadOnlyList<AgentEvent>? events = null, IReadOnlyList<AgentOffer>? offers = null)
    {
        if (!pendingRequests.TryGetValue(requestId, out var pending)) return false;
        // A row an Undo or a sync removed while the request was promoted or checking is saved again under its own ID (r17 R3),
        // so a held request never lives only in memory. Only a queued row counts as saved: a running row is saved again.
        if (pending.TurnId is { } saved && project.AgentThread?.Turns.Any(turn => turn.Id == saved && turn.State == AgentTurnState.Queued) == true) return true;
        var turnId = pending.TurnId ?? AllocateTurnIdLocked();
        var queuedTurn = new AgentTurn(turnId, AgentTurnKind.Agent, createdAt ?? now(), pending.Request,
            LlmCatalog.WireId(connector.Id), model, "", [], AgentTurnState.Queued, [], offers ?? [], events ?? []);
        // The file keeps the one waiting order (#112, r20 Z3): the row goes before the saved row of the next waiting request
        // accepted after it, queued, promoted or in its check.
        var mine = pending.Request.Acceptance ?? long.MaxValue;
        var before = scheduler.Running.Concat(scheduler.Queued)
            .Where(entry => entry.Id != requestId)
            .Select(entry => pendingRequests.TryGetValue(entry.Id, out var other) ? other : null)
            .Where(other => other is { TurnId: not null, Request.Acceptance: { } number } && number > mine)
            .OrderBy(other => other!.Request.Acceptance)
            .Select(other => other!.TurnId)
            .FirstOrDefault();
        try { RecordLocked(queuedTurn, before); }
        catch (Exception) { return false; }
        pendingRequests[requestId] = pending with { TurnId = turnId };
        return true;
    }

    /// <summary>
    /// Rows history retention must keep whole: a resume's row from the moment Resume is accepted until its run ends, and
    /// every running turn's row. Every save of this thread passes them, the app's edits included.
    /// </summary>
    public IReadOnlySet<string> PinnedTurnIds { get { lock (gate) return PinnedTurnIdsLocked; } }

    private HashSet<string> PinnedTurnIdsLocked =>
        resumingRuns.Values.Select(live => live.Run.Turn.Id).Concat(activeRuns.Values.Select(live => live.Run.Turn.Id)).ToHashSet(StringComparer.Ordinal);

    private enum ResumeAdmit { Admitted, Full, Held }

    /// <summary>A resume's stamped row, through the same bounded pass as a fresh turn's, with the row pinned while it is
    /// saved (#112). The editor accepts it before the session publishes a running row (ACCEPTANCE2). The caller holds
    /// <c>commitGate</c> and <c>gate</c>; the editor is asked with <c>gate</c> released.</summary>
    private ResumeAdmit AdmitResumeLocked(string requestId, LiveRun resuming, AgentTurn stamped)
    {
        resumingRuns[requestId] = resuming;
        ClipProject candidate;
        try { candidate = AgentTurns.Resume(stamped, project, PinnedTurnIdsLocked); }
        catch (Exception)
        {
            resumingRuns.Remove(requestId);
            return ResumeAdmit.Full;
        }
        if (AcceptResume is not { } accept)
        {
            project = candidate;
            projectRevision++;
            resumingRuns.Remove(requestId);
            return ResumeAdmit.Admitted;
        }
        Monitor.Exit(gate);
        ClipProject? accepted;
        try { accepted = accept(candidate); }
        catch (Exception) { accepted = null; }
        finally { Monitor.Enter(gate); }
        resumingRuns.Remove(requestId);
        var running = accepted?.AgentThread?.Turns.Any(turn => turn.Id == stamped.Id && turn.State == AgentTurnState.Running) == true;
        if (!running || !PassesGateLocked(EpochOfLocked(requestId), resuming))
        {
            resuming.HeldForWrite = true;
            RecordResumableLocked(resuming);
            return ResumeAdmit.Held;
        }
        project = accepted!;
        projectRevision++;
        return ResumeAdmit.Admitted;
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
                // A row that stays keeps its events and the aim the gate committed to it, which has passed the same bounds;
                // nothing changes it after this settle's retention and validation (r19 U3, r20 Z1).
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
        if (settled) Notify(OnChange);
    }

    private void RecordLocked(AgentTurn turn, string? queuedBefore = null)
    {
        var thread = project.AgentThread ?? new AgentThread(ThreadIdLocked, ModeLocked, []);
        project = RecordRowLocked(turn, project with { AgentThread = thread }, thread.Id, queuedBefore);
        projectRevision++;
    }

    /// <summary>The aim a save of <paramref name="turn"/>'s row writes (r19 W1): for a running row, what admission or the
    /// connector gate wrote last; any other row keeps its own.</summary>
    private AgentAim? SavedAimLocked(AgentTurn turn) => savedAims.TryGetValue(turn.Id, out var saved) ? saved.Aim : turn.Request.Aim;

    /// <summary>Every row the session records goes through here, so a step-start, tool-call, question, Stop or error save
    /// writes the saved aim, never the run's working one (r19 W1).</summary>
    private ClipProject RecordRowLocked(AgentTurn turn, ClipProject basis, string threadId, string? queuedBefore = null) =>
        AgentTurns.Record(turn with { Request = turn.Request with { Aim = SavedAimLocked(turn) } }, basis, threadId, PinnedTurnIdsLocked,
            queuedBefore);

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
                checkpoint = RecordRowLocked(turn, basis with { AgentThread = thread }, thread.Id);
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
        Notify(OnChange);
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
            else
                status = lastTerminalStatus;
        }
        Notify(OnChange);
    }

    /// <summary>Promotes the queue after any running scope has been freed or claimed, so a turn waiting to move takes its
    /// clip before a queued request can (#145).</summary>
    private IReadOnlyList<AgentChatScheduler.Entry> ScheduleReleasedLocked()
    {
        lock (gate)
        {
            ClaimScopeWaitersLocked();
            return scheduler.Schedule();
        }
    }

    private IReadOnlyList<AgentChatScheduler.Entry> StopReleasedLocked(string id)
    {
        lock (gate)
        {
            scheduler.StopWithoutScheduling(id);
            return ScheduleReleasedLocked();
        }
    }

    private IReadOnlyList<AgentChatScheduler.Entry> FinishReleasedLocked(string id) => StopReleasedLocked(id);

    /// <summary>Moves every waiter whose target is free. A move frees the place the turn leaves, so the scan starts over after
    /// each one: a turn passed earlier may be waiting for that place.</summary>
    private void ClaimScopeWaitersLocked()
    {
        var index = 0;
        while (index < scopeWaiters.Count)
        {
            var waiter = scopeWaiters[index];
            if (!scheduler.MoveRunning(waiter.Target))
            {
                index++;
                continue;
            }
            if (activeRuns.TryGetValue(waiter.RequestId, out var live)) live.Run.Scope = waiter.Target.Scope;
            scopeWaiters.RemoveAt(index);
            waiter.Done.TrySetResult(true);
            index = 0;
        }
    }

    private void CancelScopeWaitsLocked(string? requestId = null)
    {
        var matching = scopeWaiters.Where(waiter => requestId is null || waiter.RequestId == requestId).ToArray();
        scopeWaiters.RemoveAll(waiter => requestId is null || waiter.RequestId == requestId);
        foreach (var waiter in matching) waiter.Done.TrySetResult(false);
    }

    /// <summary>True when some running entry that blocks <paramref name="target"/> is itself waiting, directly or through
    /// another turn, on a place that overlaps <paramref name="current"/>, where the mover is now.</summary>
    private bool ScopeMoveCyclesLocked(AgentChatScheduler.Entry current, AgentChatScheduler.Entry target)
    {
        var seen = new HashSet<string>(StringComparer.Ordinal) { current.Id };
        var pending = scheduler.Running.Where(entry => entry.Id != current.Id && entry.Overlaps(target)).Select(entry => entry.Id).ToList();
        for (var index = 0; index < pending.Count; index++)
        {
            var id = pending[index];
            if (!seen.Add(id)) continue;
            var waiting = scopeWaiters.FirstOrDefault(waiter => waiter.RequestId == id);
            if (waiting is null) continue;
            if (waiting.Target.Overlaps(current)) return true;
            pending.AddRange(scheduler.Running.Where(entry => entry.Id != id && entry.Overlaps(waiting.Target)).Select(entry => entry.Id));
        }
        return false;
    }

    private enum ScopeClaim { Immediate, Woken, Cancelled }
    private enum SteeredStep { BuildApply, BuildPlain, FinishTurn, Stopped }

    /// <summary>After a step takes its steers: move the running entry onto the new scope, wait when another turn holds it,
    /// or stay put when waiting would deadlock (#145). The run's aim is already the steer's. A steer that stays put is
    /// deferred, and no later one moves the turn past it.</summary>
    private async Task<SteeredStep> AdoptSteeredScopeAsync(LiveRun live, bool continuedForSteering, CancellationToken ct)
    {
        AgentChatScheduler.Entry before;
        lock (gate) before = scheduler.Running.FirstOrDefault(entry => entry.Id == live.Run.RequestId) ?? new(live.Run.RequestId, live.Run.Scope);
        // A steer onto another turn's change moves the turn even on its own clip: it waits for the turn that made the change.
        var target = before with
        {
            Scope = AgentChatScope.Resolve(live.Run.Turn.Request, project, OpenClipIdLocked),
            SourceTurnId = AgentChatScheduler.Entry.SourceOf(live.Run.Turn.Request),
        };
        if (target == before) return SteeredStep.BuildApply;
        bool cycle;
        lock (gate) cycle = live.Deferred.Count > 0 || ScopeMoveCyclesLocked(before, target);
        if (cycle)
        {
            lock (gate)
            {
                live.Committed.Restore(live.Run);
                live.Run.Scope = live.CommittedScope;
                live.Deferred.AddRange(live.Undispatched);
                live.Undispatched.Clear();
            }
            return continuedForSteering ? SteeredStep.FinishTurn : SteeredStep.BuildPlain;
        }
        bool moved;
        lock (gate) moved = scheduler.MoveRunning(target);
        if (moved)
        {
            IReadOnlyList<AgentChatScheduler.Entry> started;
            lock (gate)
            {
                live.Run.Scope = target.Scope;
                started = ScheduleReleasedLocked();
            }
            Launch(started);
            return SteeredStep.BuildApply;
        }
        var claim = await WaitForSteeredScopeAsync(live, target, ct);
        if (claim == ScopeClaim.Cancelled || live.Stopping || ct.IsCancellationRequested)
        {
            lock (gate)
            {
                live.Committed.Restore(live.Run);
                live.Run.Scope = live.CommittedScope;
            }
            return SteeredStep.Stopped;
        }
        if (claim == ScopeClaim.Immediate)
        {
            IReadOnlyList<AgentChatScheduler.Entry> started;
            lock (gate) started = ScheduleReleasedLocked();
            Launch(started);
        }
        return SteeredStep.BuildApply;
    }

    private async Task<ScopeClaim> WaitForSteeredScopeAsync(LiveRun live, AgentChatScheduler.Entry target, CancellationToken ct)
    {
        TaskCompletionSource<bool>? pending = null;
        lock (gate)
        {
            if (live.Stopping || ct.IsCancellationRequested) return ScopeClaim.Cancelled;
            if (scheduler.MoveRunning(target))
            {
                live.Run.Scope = target.Scope;
                return ScopeClaim.Immediate;
            }
            pending = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            scopeWaiters.Add(new(target, pending));
        }
        bool claimed;
        try { claimed = await pending.Task.WaitAsync(ct); }
        catch (OperationCanceledException)
        {
            lock (gate) CancelScopeWaitsLocked(live.Run.RequestId);
            return ScopeClaim.Cancelled;
        }
        return claimed && !live.Stopping && !ct.IsCancellationRequested ? ScopeClaim.Woken : ScopeClaim.Cancelled;
    }

    private void SyncResumeScopeLocked(LiveRun live)
    {
        var scope = AgentChatScope.Resolve(live.Run.Turn.Request, project, OpenClipIdLocked);
        live.Run.Scope = scope;
        live.CommittedScope = scope;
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
        // A look at the finished picture has its own label (scene plan, package 2): "Checking the finished picture".
        var labelKey = kind == HarnessTool.ReadFrames && call.Args["picture"]?.GetValueKind() == System.Text.Json.JsonValueKind.String
            && call.Args["picture"]!.GetValue<string>() == "finished" ? "read_frames.finished" : call.Tool;
        lock (gate) live.ActiveStep = new(live.FinishedSteps.Length + 1, kind, labelKey, target, now());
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

    /// <summary>The gate couldn't commit a changed aim to the row: the chat can't hold it, so the request doesn't go out
    /// (r20 Z1).</summary>
    private sealed class ChatFullAtGateException : Exception;

    /// <summary>What a tool call is checked against: an aim, its range and the aimed change.</summary>
    private sealed record Bounds(AgentAim? Aim, AgentAimBounds.Range? Range, AgentChange? AimedChange)
    {
        internal static Bounds Of(Run run) => new(run.Turn.Request.Aim, run.Range, run.AimedChange);

        internal void Restore(Run run)
        {
            run.Turn = run.Turn with { Request = run.Turn.Request with { Aim = Aim } };
            run.Range = Range;
            run.AimedChange = AimedChange;
        }
    }

    /// <summary>The bounds a step-loop tool call is checked against (#114 I7, V3): the run as the steers accepted while its
    /// reply was on its way would aim it. They bound that one call only and never change the run's request, which moves only
    /// when a steer crosses the gate (r19 W1, r20 Z2). A Claude Code or Codex session gets its steers only at its start, so a
    /// steer pending there never bounds its tools.</summary>
    private Bounds ToolBounds(Run run)
    {
        Steer[] pending;
        lock (gate)
        {
            if (!activeRuns.TryGetValue(run.RequestId, out var live) || live.ActiveHarness is not null) return Bounds.Of(run);
            pending = [.. run.PendingSteering];
        }
        return Retargeted(run, pending) ?? Bounds.Of(run);
    }

    /// <summary>Points the working run at the newest aim among <paramref name="steers"/>, the steers its next request carries
    /// (r19 W1). It never saves: the row gets that aim when the request crosses the connector gate.</summary>
    private void Retarget(Run run, IReadOnlyList<Steer> steers) => Retargeted(run, steers)?.Restore(run);

    /// <summary>The run's bounds once the newest aim among <paramref name="steers"/> took it, or null when none moves it.</summary>
    private Bounds? Retargeted(Run run, IReadOnlyList<Steer> steers)
    {
        AgentAim? aim;
        ClipProject snapshot;
        Steer steered;
        lock (gate)
        {
            if (steers.LastOrDefault(steer => steer.Request.Aim is not null) is not { Request.Aim: { } requested } last) return null;
            steered = last;
            aim = Sendable(requested);
            if (aim == run.Turn.Request.Aim) return null;
            snapshot = project;
        }
        // The row as it was when the steer was accepted: one kept, chosen or undone since makes the revision stale (#114 V3).
        return new(aim, AgentAimBounds.ResolveRange(aim, snapshot), steered.Row);
    }

    /// <summary>A mark goes out at its source frame's place on the clip clock; a mark whose frame was cut goes out as the
    /// clip aim, with no image or coordinates (ADR-R48).</summary>
    private AgentAim Sendable(AgentAim aim) =>
        aim.Kind != AgentAimKind.Mark ? aim : aim.ResolvingMark(Project) ?? AgentAim.Clip(aim.ClipId);

    /// <summary>A queued message or steer re-checks its mark when it goes out, not when it was queued: a mark whose frame was cut
    /// meanwhile goes as the clip aim, with no image or coordinates, returned as <c>Cut</c> so the caller says so.</summary>
    /// Raises nothing, so it can run under the session's lock.
    private (AgentRequest Request, AgentAim? Cut) Outgoing(AgentRequest request)
    {
        if (request.Aim is not { Kind: AgentAimKind.Mark } aim) return (request, null);
        var sendable = Sendable(aim);
        return (request with { Aim = sendable }, sendable.Kind == AgentAimKind.Mark ? null : sendable);
    }

    private JsonNode AimContext(Run run) =>
        run.Range?.Context ?? AgentAimContext.Build(run.Turn.Request.Aim ?? AgentAim.Clip(run.Scope.TargetClipId ?? OpenClipId), Project);

    private static JsonArray SteeringJson(IEnumerable<AgentRequest> steering) =>
        new(steering.Select(addition => JsonSerializer.SerializeToNode(addition, Wire.AgentRequest)).ToArray());

    private static IEnumerable<AgentRequest> OutboundSteering(LiveRun live) => live.Run.Steering.Concat(live.StagedSteering);

    /// <summary>Every request checks the run's marks again as it goes out, retries included: the turn's own, each steer's and
    /// each picture's. A mark whose frame was cut since goes as its clip aim, with no picture or coordinates, and the composer
    /// says so (ADR-R48). True when a picture was dropped because its mark was cut.</summary>
    private bool RecheckMarks(LiveRun live, MarkPictures pictures)
    {
        var run = live.Run;
        AgentAim? cut = null;
        AgentAim? Recheck(AgentAim? aim)
        {
            if (aim is not { Kind: AgentAimKind.Mark } mark) return aim;
            var sendable = Sendable(mark);
            if (sendable.Kind != AgentAimKind.Mark) cut ??= sendable;
            return sendable;
        }
        if (Recheck(run.Turn.Request.Aim) is var own && own != run.Turn.Request.Aim)
            run.Turn = run.Turn with { Request = run.Turn.Request with { Aim = own } };
        if (Recheck(run.OwnAim) is var message && message != run.OwnAim) run.OwnAim = message;
        for (var index = 0; index < run.Steering.Count; index++)
            if (Recheck(run.Steering[index].Aim) is var aim && aim != run.Steering[index].Aim) run.Steering[index] = run.Steering[index] with { Aim = aim };
        for (var index = 0; index < live.StagedSteering.Count; index++)
            if (Recheck(live.StagedSteering[index].Aim) is var aim && aim != live.StagedSteering[index].Aim)
                live.StagedSteering[index] = live.StagedSteering[index] with { Aim = aim };
        var dropped = pictures.Images.Select(picture => Sendable(picture.Aim)).FirstOrDefault(aim => aim.Kind != AgentAimKind.Mark);
        pictures.Images.RemoveAll(picture => Sendable(picture.Aim).Kind != AgentAimKind.Mark);
        // A mark cut at this check is retired for the step: its message now carries only the clip, so restoring the frame
        // doesn't bring its picture back (#114 L3).
        foreach (var aim in pictures.Marks)
            if (Sendable(aim).Kind != AgentAimKind.Mark && !pictures.IsRetired(aim)) pictures.Retired.Add(aim);
        cut ??= dropped;
        if (cut is { } cutAim) lock (gate) live.Provisional.Add(() => Notify(MarkCut, cutAim));
        return dropped is not null;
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
    /// still carries the mark's time and coordinates; marks past the cap go that way and the composer says so. These are the
    /// step's new marks; <see cref="FillPicturesAsync"/> takes their pictures.</summary>
    private MarkPictures NewMarkPictures(Run run)
    {
        var marks = new List<AgentAim>();
        foreach (var aim in run.OutgoingMarks)
            if (!run.SentMarks.Any(aim.IsSameMark) && !marks.Any(aim.IsSameMark)) marks.Add(aim);
        run.OutgoingMarks.Clear();
        return new(marks, connector.SupportsImages && MarkedFrame is not null);
    }

    /// <summary>Takes pictures down the step's marks until <see cref="MaxMarkPictures"/> are held. A picture whose mark was cut
    /// since is dropped first, and a cut mark or a picture that can't be taken leaves its place to the next mark (#114 PW5,
    /// K3).</summary>
    private async Task FillPicturesAsync(MarkPictures pictures, LiveRun live, CancellationToken ct)
    {
        while (true)
        {
            pictures.Images.RemoveAll(picture => Sendable(picture.Aim).Kind != AgentAimKind.Mark);
            if (pictures.Images.Count >= MaxMarkPictures || !pictures.HasMore || live.Stopping || ct.IsCancellationRequested) return;
            var aim = pictures.Marks[pictures.Next++];
            if (Sendable(aim).Kind != AgentAimKind.Mark || pictures.IsRetired(aim)) continue;
            if (await MarkImageAsync(aim, live, ct) is { } image) pictures.Images.Add((aim, image));
            else if (pictures.Capturing && !live.Stopping && !ct.IsCancellationRequested) pictures.Unavailable.Add(aim);
        }
    }

    /// <summary>Only a picture that goes out counts as sent: one past the cap, or one whose mark was cut before the request was
    /// ready, sends its picture when it is steered again (#114 K3).</summary>
    private static void MarkSent(Run run, MarkPictures pictures)
    {
        foreach (var (aim, _) in pictures.Images)
            if (!run.SentMarks.Any(aim.IsSameMark)) run.SentMarks.Add(aim);
    }

    /// <summary>A step's pictures: its new marks in order, whether the connector takes pictures, the pictures held, the marks
    /// whose picture couldn't be taken and how far down the marks the captures have gone. Each run keeps its own (#112), so
    /// one run's cut mark never retires another run's picture.</summary>
    private sealed class MarkPictures(IReadOnlyList<AgentAim> marks, bool capturing)
    {
        public IReadOnlyList<AgentAim> Marks { get; } = marks;
        public bool Capturing { get; } = capturing;
        public List<(AgentAim Aim, LlmImage Image)> Images { get; } = [];
        public List<AgentAim> Unavailable { get; } = [];
        public int Next { get; set; }
        /// <summary>The marks a check found cut: their messages carry only the clip for the rest of the step.</summary>
        public List<AgentAim> Retired { get; } = [];
        public bool HasMore => Next < Marks.Count;
        public bool IsRetired(AgentAim aim) => Retired.Any(aim.IsSameMark);
    }

    /// <summary>What the request's pictures came to after the final check, counted from what it carries: a mark whose
    /// picture couldn't be taken goes as its position, and past the limit the composer says how many pictures went and how
    /// many marks went as positions. Both are told only if the request goes out (#114 I1, I4), and a retry tells each only if
    /// it says something other than what was already <paramref name="told"/> (#114 PM1, PW2).</summary>
    private PictureCounts NotePictures(LiveRun live, MarkPictures pictures, PictureCounts? told)
    {
        var run = live.Run;
        var kept = pictures.Images;
        // Only a mark whose place is in the request counts: whether it still resolves in the project says nothing about
        // what went (#114 J3).
        var carried = new[] { run.Turn.Request.Aim, run.OwnAim }.Concat(OutboundSteering(live).Select(steer => steer.Aim)).OfType<AgentAim>()
            .Where(aim => aim.Kind == AgentAimKind.Mark).ToArray();
        bool Carried(AgentAim aim) => carried.Any(aim.IsSameMark);
        var counts = new PictureCounts(pictures.Unavailable.FirstOrDefault(Carried), kept.Count,
            pictures.Marks.Count(aim => Carried(aim) && !kept.Any(picture => picture.Aim.IsSameMark(aim))));
        lock (gate)
        {
            if (counts.Missing is { } missing && missing != told?.Missing) live.Provisional.Add(() => Notify(PictureUnavailable, missing));
            if (pictures.Capturing && pictures.Marks.Count > MaxMarkPictures && counts.Positions > 0 &&
                (counts.Pictures, counts.Positions) != (told?.Pictures, told?.Positions))
                live.Provisional.Add(() => Notify(PicturesCapped, counts.Pictures, counts.Positions));
        }
        return counts;
    }

    /// <summary>What a request's picture notices said: the first mark without its picture, and how many pictures and
    /// positions went.</summary>
    private sealed record PictureCounts(AgentAim? Missing, int Pictures, int Positions);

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

    /// <summary>The turn as its request carries it: an answer goes with the question it answers, while the transcript keeps
    /// the answer alone (#114 round 8), and a message whose mark is no longer the run's aim carries that mark itself (#114 J3).
    /// </summary>
    private static AgentTurn OutgoingTurn(Run run)
    {
        var request = run.Turn.Request with { Aim = run.OwnAim is { } own && own != run.Turn.Request.Aim ? own : null };
        if (run.Question is { } question) request = request with { Text = AnswerMessage(question, request.Text) };
        return run.Turn with { Request = request };
    }

    /// <summary>The step's request, built from the checked run and its pictures with nothing awaited, so what it carries is
    /// what the check found.</summary>
    private LlmRequest MakeRequest(Run run, JsonObject digest, MarkPictures pictures, IEnumerable<AgentRequest>? steering = null)
    {
        var outgoing = OutgoingTurn(run).Request;
        var message = outgoing with { StyleKit = outgoing.StyleKit ?? Project.StyleKit };
        bool keyApproved;
        lock (gate) keyApproved = KeyApprovedLocked;
        var aim = AimContext(run);
        var instruction = prompt.Instruction(digest, History(run.Turn.Id), message,
            aim, run.Results, SteeringJson(steering ?? run.Steering), run.Feedback, ReviewLevel, Mode == AgentMode.Claude, NotesBlock(run.Turn.Request, aim),
            LearningsBlock(run.Turn));
        return new(LlmFeature.AgentChat, prompt.System, null, instruction, prompt.SchemaName, prompt.Schema, 4096,
            effort, TimeSpan.FromSeconds(120), null, "agent-chat-v3")
        {
            // A marked message's pictures and a look's go together; neither replaces the other.
            Images = [.. pictures.Images.Select(picture => picture.Image), .. run.Images],
            AgentChatKeyApproved = keyApproved,
        };
    }

    /// <summary>Tells one observer. An observer's exception is logged, and asserted in DEBUG builds, and never reaches the
    /// session: it can't fail a connector step, skip a cleanup or change what happens to a batch (#114 I3, I6). Every
    /// notification of the session goes through it (#112).</summary>
    private void Notify(Action? observer)
    {
        if (observer is null) return;
        try { observer(); }
        catch (Exception error) { ReportObserverFailure(error); }
    }

    /// <summary>Off in test hosts, which record a failing observer instead of failing fast on a DEBUG assert (#114 PW4).</summary>
    internal static bool AssertsObserverFailures { get; set; } = true;

    /// <summary>Best effort: a log that fails too is contained, so nothing escapes <see cref="Notify(Action?)"/> (#114 J2).
    /// Only the failure's kind is logged; its message can quote project text, so only the DEBUG assert shows it (#114 PW3).
    /// </summary>
    private void ReportObserverFailure(Exception error)
    {
        try { Log?.Write(LogLevel.Error, "agent-chat", "A chat observer failed: " + Logging.Log.FailureKind(error)); }
        catch (Exception) { }
        if (AssertsObserverFailures) System.Diagnostics.Debug.Fail($"A chat observer failed: {error}");
    }

    private void Notify<T>(Action<T>? observer, T value)
    {
        if (observer is not null) Notify(() => observer(value));
    }

    private void Notify<T1, T2>(Action<T1, T2>? observer, T1 first, T2 second)
    {
        if (observer is not null) Notify(() => observer(first, second));
    }
}
