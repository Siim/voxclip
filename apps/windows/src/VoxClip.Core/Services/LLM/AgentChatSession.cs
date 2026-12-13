#pragma warning disable CS1591
using System.Collections.Immutable;
using System.Text.Json;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Logging;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using ClipProject = VoxClip.Core.Domain.Shared.Project;
using System.Text.Json.Nodes;

namespace VoxClip.Core.Services.LLM;

/// <summary>Runs agent turns on the owning project's context. It can stage edits and quote offers, but cannot buy them.</summary>
public sealed partial class AgentChatSession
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

    public ClipProject Project { get; private set; }
    public SessionStatus Status { get; private set; } = new SessionStatus.Idle();
    public AgentChatActivity Activity => GetActivity(agentWorkers.Snapshot);
    public AgentChatActivity GetActivity(IReadOnlyList<AgentChatActivity.Worker> workers)
    {
        if (activeHarness is not null && activeStep is { TargetClipId: { } target } step)
        {
            var number = Array.FindIndex(Project.Edits.Clips.ToArray(), clip => clip.Id == target) + 1;
            if (number > 0 && !workers.Any(worker => worker.ClipNumber == number))
                workers = [.. workers, new($"harness-{step.Ordinal}", number,
                    step.Kind == HarnessTool.ProposeTimeline ? AgentChatActivity.WorkerState.Applying : AgentChatActivity.WorkerState.Checking, step.StartedAt)];
        }
        return new(Status, activityTurnId, activityStartedAt, activityEndedAt, activeStep, finishedSteps, workers) { ThoughtSummary = thoughtSummary };
    }
    private readonly AgentChatWorkers agentWorkers;
    private string? activityTurnId;
    private DateTimeOffset? activityStartedAt;
    private DateTimeOffset? activityEndedAt;
    private AgentChatActivity.Step? activeStep;
    private string thoughtSummary = "";
    private object? thoughtAttempt;
    private HarnessHttp? activeHarness;
    private CancellationTokenSource? harnessCancellation;
    internal sealed record RequestMetrics(string Loop, long ElapsedMs, int Replies, long? InputTokens, long? OutputTokens,
        long? CacheReadTokens, long? CacheWriteTokens, bool InputIncludesCache)
    {
        internal long? TotalTokens => InputTokens + OutputTokens + (InputIncludesCache ? 0 : CacheReadTokens + CacheWriteTokens);
    }
    internal RequestMetrics? LastRequestMetrics { get; private set; }
    private ImmutableArray<AgentChatActivity.FinishedStep> finishedSteps = [];
    public IReadOnlyList<string> Next { get; private set; } = [];
    public Context LiveContext { get; set; }
    public Action? OnChange { get; set; }
    public Func<ClipProject, ClipProject?>? SaveProposal { get; set; }
    /// <summary>
    /// The creator's learnings (#113). When set, each request carries the skills and recent decisions, and a valid
    /// <c>learn</c> offer on a finished turn is added here. Null sends neither and drops every offer.
    /// </summary>
    public LearningsStore? Learnings { get; set; }

    private readonly string sharedRoot;
    private readonly ILlmConnector connector;
    private readonly string model;
    private readonly Effort effort;
    private readonly int stepBudget;
    private readonly AgentMode defaultMode;
    private readonly string? projectPath;
    private readonly string? cache;
    private readonly Func<string, IReadOnlyList<double>, CancellationToken, IReadOnlyList<HarnessFrame>>? decodeFrames;
    public Func<AgentAim, CancellationToken, Task<LlmImage?>>? MarkedFrame { get; set; }
    /// <summary>Called when a queued message or steer goes out without its mark because the marked frame was cut meanwhile,
    /// with the aim it went out with instead: the mark's clip, or the full take. It is about that message, never the
    /// composer's aim (#114 H1).</summary>
    public Action<AgentAim>? MarkCut { get; set; }
    /// <summary>Called when a request goes out with more marks than it carries pictures for, with how many pictures went and
    /// how many marks went as their positions only, counted after the final check (#114 H1, I1). Never for a connector that
    /// takes no images.</summary>
    public Action<int, int>? PicturesCapped { get; set; }
    /// <summary>Called when a mark's picture couldn't be taken for a request that goes out, with that mark: Claude gets its
    /// position (#114 I4).</summary>
    public Action<AgentAim>? PictureUnavailable { get; set; }
    /// <summary>Where an observer's exception is logged. An observer never changes what the session does (#114 I3, I6).</summary>
    public ILog? Log { get; set; }
    /// <summary>A request the session accepted and never sent, with the number it was accepted under. The app quotes it
    /// under that number, never by its text, so two requests with the same words are both quoted (#114 C5).</summary>
    public sealed record UnsentRequest(int Order, AgentRequest Request);

    /// <summary>Called with the accepted requests that never went out, in the order they were accepted: steers whose turn's
    /// preflight failed, was stopped or ended with a question, and whatever was still queued when the session settled. They
    /// are dropped, never sent with a later turn (#114 X1, V5, XM2, C1).</summary>
    public Action<IReadOnlyList<UnsentRequest>>? Unsent { get; set; }
    /// <summary>The most marked pictures one request carries (ADR-R48).</summary>
    public const int MaxMarkPictures = 3;
    private readonly HarnessMusicLibrary? music;
    private readonly Func<ClipProject, string, IReadOnlyList<string>, System.Text.Json.JsonElement>? check;
    private readonly Func<DateTimeOffset> now;
    private readonly Func<TimeSpan, CancellationToken, Task> delay;
    private readonly AgentChatPrompt prompt;
    private readonly (decimal Minimum, decimal Maximum)? estimatedUSD;
    private readonly HashSet<string> keyApprovedThreads = [];
    /// <summary>Requests waiting for a turn. A steer that didn't go out before its run ended waits here with the aimed row it
    /// recorded when it was accepted, for the steered revision's stale check. A request accepted while a question was open,
    /// with nothing else running or waiting, answers it (#114 round 9).</summary>
    private Queue<(AgentRequest Request, bool StartsNewTurn, Steer? Steer, AskedQuestion? Answers, int Order)> queue = [];
    private readonly List<Steer> steering = [];
    /// <summary>The steers taken for the request being prepared. They count as sent only when that request goes out
    /// (#114 Y5).</summary>
    private readonly List<Steer> preparing = [];
    /// <summary>The notices about the request being prepared: a cut mark, a picture that couldn't be taken, pictures past the
    /// limit. They are told only when that request goes out, and dropped when it doesn't (#114 I4).</summary>
    private readonly List<Action> provisional = [];
    private bool active;
    private bool stopping;
    /// <summary>The retry snapshot of a turn that ran out of steps, was blocked or failed. A question ends its turn, so
    /// nothing is kept for one (#114 round 8). Each write is numbered, and so is each resume that takes it, so a run
    /// suspended again after a resume, which keeps its run object, or a Continue that was blocked, is a new suspension
    /// (#114 H4, I2).</summary>
    private Run? Suspended
    {
        get => suspendedRun;
        set
        {
            suspendedRun = value;
            suspensions++;
        }
    }
    private Run? suspendedRun;
    private int suspensions;
    /// <summary>A steer that waited in the queue and now opens its own turn. Like any steer, it counts as sent only when that
    /// turn's request goes out (#114 Z7).</summary>
    private Steer? promoted;
    /// <summary>How many requests and steers this session accepted: each takes the next number, so what is quoted back keeps
    /// the order the creator gave it (#114 W2, W3).</summary>
    private int accepted;

    /// <summary>A turn instance: its ID and its creation time in whole milliseconds, rounded as a save writes it. A turn
    /// that reuses an undone turn's ID is another turn (#114 V3).</summary>
    public readonly record struct TurnKey(string Id, long CreatedAtMs)
    {
        public static TurnKey Of(AgentTurn turn) =>
            new(turn.Id, (turn.CreatedAt.UtcTicks + TimeSpan.TicksPerMillisecond / 2) / TimeSpan.TicksPerMillisecond);
    }

    /// <summary>A question a turn ended with. The turn is finished: the answer is the next request, built from the project
    /// as it is then and sent to the connector selected then (#114 round 8).</summary>
    /// <param name="Turn">The turn that asked.</param>
    /// <param name="Question">What it asked.</param>
    public sealed record AskedQuestion(TurnKey Turn, Question Question);

    /// <summary>An accepted steer, its aimed row as it was then and when it was accepted. The steered revision is checked
    /// against the row: a row kept, chosen or undone meanwhile makes the revision stale (#114 V3, W3).</summary>
    private sealed record Steer(AgentRequest Request, AgentChange? Row, int Order);

    internal static AgentChange? AimedChange(AgentAim? aim, ClipProject project) =>
        aim is { Kind: AgentAimKind.Change, TurnId: { } turnId, ChangeId: { } changeId }
            ? project.AgentThread?.Turns.FirstOrDefault(turn => turn.Id == turnId)?.Changes.FirstOrDefault(change => change.Id == changeId)
            : null;

    private sealed class Run(AgentTurn turn, AgentAimBounds.Range? range)
    {
        public AgentAimBounds.Range? Range { get; set; } = range;
        internal AgentTurn Turn = turn;
        internal (ClipProject Project, string ClipId, IReadOnlyList<string> Targets)? Checked;
        internal JsonArray Results { get; } = [];
        internal IReadOnlyList<LlmImage> Images = [];
        /// <summary>The steers that went out in this run, rendered into each request after their marks are checked again.</summary>
        internal List<AgentRequest> Steering { get; } = [];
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
        /// <summary>The message's own aim when it was a mark: the mark, or its clip once its frame is cut. It goes out with the
        /// message whatever aim a steer moves the run to, so "this" still has its place (#114 J3).</summary>
        internal AgentAim? OwnAim;
    }

    public AgentChatSession(ClipProject project, string sharedRoot, ILlmConnector connector, string model, Effort effort = Effort.High,
        int stepBudget = 8, AgentMode defaultMode = AgentMode.Propose, (decimal Minimum, decimal Maximum)? estimatedUSD = null,
        Context? context = null, string? projectPath = null, string? cache = null,
        Func<string, IReadOnlyList<double>, CancellationToken, IReadOnlyList<HarnessFrame>>? decodeFrames = null,
        HarnessMusicLibrary? music = null, Func<ClipProject, string, IReadOnlyList<string>, System.Text.Json.JsonElement>? check = null,
        Func<DateTimeOffset>? now = null, Func<TimeSpan, CancellationToken, Task>? delay = null, AgentChatWorkers? agentWorkers = null)
    {
        Project = project;
        this.agentWorkers = agentWorkers ?? new();
        this.sharedRoot = sharedRoot;
        this.connector = connector;
        this.model = model;
        this.effort = effort;
        this.stepBudget = Math.Max(1, stepBudget);
        this.defaultMode = defaultMode;
        this.estimatedUSD = estimatedUSD;
        LiveContext = context ?? new();
        this.projectPath = projectPath;
        this.cache = cache;
        this.decodeFrames = decodeFrames;
        this.music = music;
        this.check = check;
        this.now = now ?? (() => DateTimeOffset.UtcNow);
        this.delay = delay ?? Task.Delay;
        prompt = new(sharedRoot);
    }

    public void UpdateProject(ClipProject live)
    {
        if (live.Id != Project.Id) return;
        Project = live;
    }

    private readonly Dictionary<TurnKey, Question> questions = [];

    /// <summary>The questions turns in this session ended with, by turn instance. Each keeps its card under its turn; only
    /// the latest turn's can be answered (#114 V6).</summary>
    public IReadOnlyDictionary<TurnKey, Question> Questions => questions;

    /// <summary>The question the thread's latest turn ended with, if any: the next request answers it. Derived from the
    /// project, so Undo, Revert or a reload that removes the turn, or holds a version of it that didn't end with the
    /// question, closes it (#114 V3, W5).</summary>
    public AskedQuestion? OpenQuestion =>
        Project.AgentThread?.Turns.LastOrDefault() is { } last && questions.TryGetValue(TurnKey.Of(last), out var question) && Ended(last, question)
            ? new(TurnKey.Of(last), question) : null;

    /// <summary>Whether the project's copy of a turn is the one that ended with <paramref name="question"/>: finished (it has a
    /// completion time and isn't running), with the question in its saved summary. Any review state counts, so a turn with
    /// one row undone keeps its question. A restored snapshot from before the question, such as a stopped running copy, has
    /// no completion time (#114 W5, A1). The cards only supply the answer options for a turn this confirms.</summary>
    public static bool Ended(AgentTurn turn, Question question) =>
        turn.CompletedAt is not null && turn.State != AgentTurnState.Running
        && turn.Summary.Contains(string.Concat(question.Text.Trim().EnumerateRunes().Take(600)), StringComparison.Ordinal);

    /// <summary>A request waits to go out: a question card can't be answered until it goes out. An idle session holds a
    /// queue only behind a key approval: every drain and resume ends in <see cref="Settle"/> (#114 V7, A3, A6).</summary>
    public bool HasWaitingRequests => queue.Count > 0;

    /// <summary>A session built for another connector or model takes over the cards, keeping its own (#114 round 8, V6).</summary>
    public void Adopt(IReadOnlyDictionary<TurnKey, Question> cards)
    {
        foreach (var (key, question) in cards) questions.TryAdd(key, question);
    }

    /// <summary>The turn this session still runs: a restored snapshot keeps it, and any other running turn is stopped
    /// (#114 round 7).</summary>
    public string? LiveTurnId => active ? activityTurnId : null;

    /// <summary>The aim of the request being checked or worked on: the queued request a preflight checks or the running turn
    /// as its steers retarget it. Null when nothing is in flight (#114 R8).</summary>
    public AgentAim? WorkingAim { get; private set; }

    public async Task SendAsync(AgentRequest request, CancellationToken ct = default, bool startsNewTurn = false, Action? onAccepted = null)
    {
        if (ct.IsCancellationRequested) return;
        // Accepted after the question with nothing else running or waiting, an ordinary request answers it. A skill, a style
        // kit or a new turn starts something else (#114 XM4).
        var answering = !active && queue.Count == 0 && !startsNewTurn && request.Skill is null && request.StyleKit is null;
        queue.Enqueue((request, startsNewTurn, null, answering ? OpenQuestion : null, ++accepted));
        Notify(onAccepted);
        if (!active && Status is not SessionStatus.ApprovalRequired) await DrainAsync(ct);
    }

    /// <summary>The steers waiting in the queue to open their own turns, taken out of it in order; requests the creator
    /// queued stay (#114 Z3, V5).</summary>
    private (int Order, AgentRequest Request)[] TakeWaitingSteers()
    {
        var waiting = queue.Where(item => item.Steer is not null).Select(item => (item.Order, item.Request)).ToArray();
        queue = new(queue.Where(item => item.Steer is null));
        return waiting;
    }

    /// <summary>Everything still queued, steers and the creator's requests, taken out of it (#114 W2).</summary>
    private (int Order, AgentRequest Request)[] TakeQueue()
    {
        var waiting = queue.Select(item => (item.Order, item.Request)).ToArray();
        queue.Clear();
        return waiting;
    }

    /// <summary>The preflight's outcome, where cancellation (Stop, or the caller's token, even when the check then says
    /// ready) is Stopped, so the caller drops what was waiting instead of keeping it for a later send (#114 Y4). An HTTP
    /// connector reports a cancelled check as its own cancellation, which is Stopped too (#114 Z9).</summary>
    private async Task<SessionStatus?> PreflightOrStoppedAsync(CancellationToken ct)
    {
        try
        {
            var blocker = await PreflightAsync(ct);
            return stopping || ct.IsCancellationRequested ? new SessionStatus.Stopped() : blocker;
        }
        catch (OperationCanceledException) { return new SessionStatus.Stopped(); }
        catch (LlmException exception) when (exception.Error.Kind == LlmErrorKind.Cancelled) { return new SessionStatus.Stopped(); }
    }

    public Task SteerAsync(AgentRequest request, CancellationToken ct = default)
    {
        if (!active || stopping) return SendAsync(request, ct);
        Accept(request);
        return Task.CompletedTask;
    }

    /// <summary>Records the steer's aimed row now, while the creator can still act on it, not when the steer goes out
    /// (#114 V3).</summary>
    private void Accept(AgentRequest steer) => steering.Add(new(steer, AimedChange(steer.Aim, Project), ++accepted));

    /// <summary>Drops the accepted steers that never went out, because their turn's preflight failed or the turn was stopped,
    /// with whatever else <paramref name="waiting"/> returns, and quotes them once in the order they were accepted. They
    /// never go out with a later turn (#114 X1, W2, W3).</summary>
    private void DropUnsent(IEnumerable<(int Order, AgentRequest Request)>? waiting = null)
    {
        Quote([.. waiting ?? [], .. TakeSteering()]);
    }

    /// <summary>The steers being prepared or steering, taken out in the order they were accepted.</summary>
    private (int Order, AgentRequest Request)[] TakeSteering()
    {
        (int Order, AgentRequest Request)[] taken = [.. preparing.Concat(steering).Select(steer => (steer.Order, steer.Request))];
        preparing.Clear();
        steering.Clear();
        return taken;
    }

    /// <summary>Hands back one batch of unsent requests, sorted by when they were accepted; nothing when it is empty.</summary>
    private void Quote(IEnumerable<(int Order, AgentRequest Request)> batch)
    {
        var unsent = batch.OrderBy(item => item.Order).Select(item => new UnsentRequest(item.Order, item.Request)).ToArray();
        if (unsent.Length > 0) Notify<IReadOnlyList<UnsentRequest>>(Unsent, unsent);
    }

    /// <summary>The notice for dropped steers: “Not sent: “…””, quoting each in order (#114 X1).</summary>
    public static string NotSentNotice(IEnumerable<string> texts) => "Not sent: " + string.Join(", ", texts.Select(text => $"“{text}”"));

    /// <summary>The answer as it goes out: it carries the question it answers (#114 round 8).</summary>
    internal static string AnswerMessage(string question, string answer) => $"You asked: “{question}” My answer: {answer}";

    public void Stop()
    {
        if (!active) return;
        stopping = true;
        activeHarness?.Dispose();
        harnessCancellation?.Cancel();
    }

    public async Task RespondAsync(AgentChatApproval approval, bool allow, CancellationToken ct = default)
    {
        if (active || Status is not SessionStatus.ApprovalRequired pending || pending.Approval != approval || approval.ThreadId != ThreadId) return;
        if (!allow)
        {
            // The declined batch is taken and everything it held cleared before anything hears of the decline, and only that
            // batch is quoted after, so a notification that starts or steers a new request can't have that work taken by this
            // decline (#114 D2, F2).
            (int Order, AgentRequest Request)[] declined = [.. TakeWaitingSteers(), .. TakeSteering()];
            queue.Clear();
            Suspended = null;
            SetStatus(new SessionStatus.Idle());
            Quote(declined);
            return;
        }
        keyApprovedThreads.Add(approval.ThreadId);
        // Allow goes on only with what it allowed: the queue as it was and the suspension it was asked about. A notification
        // that sends, steers or continues owns them after it, and a newer suspension, or one a resume took, is not this
        // Allow's (#114 D2, F2, H4, I2).
        var owned = (accepted, suspensions);
        SetStatus(new SessionStatus.Idle());
        if (!StillOwns(owned)) return;
        if (Suspended is not null) await ResumeAsync(ct);
        else await DrainAsync(ct);
    }

    /// <summary>Whether nothing has taken over since <paramref name="owned"/> was read: no drain or resume holds the session,
    /// nothing new was accepted and the suspension is the same one (#114 H4).</summary>
    private bool StillOwns((int Accepted, int Suspensions) owned) =>
        !active && accepted == owned.Accepted && suspensions == owned.Suspensions;

    /// <summary>Continues a turn that ran out of steps or was blocked mid-run, found by its ID wherever it is in the thread
    /// (#114 Z13). Unless it goes on into the queue, it ends in <see cref="Settle"/>: nothing is sent, and the steers
    /// accepted meanwhile and everything still queued are quoted back once (#114 X1, Y4, V5, W2, A3).</summary>
    public async Task ResumeAsync(CancellationToken ct = default)
    {
        if (active) return;
        if (Suspended is not { } run || Project.AgentThread?.Turns.Any(turn => turn.Id == run.Turn.Id) != true)
        {
            // The turn is gone, for example after Allow on a turn Undo removed: there is nothing to continue.
            Suspended = null;
            Settle();
            return;
        }
        active = true;
        // Taking the pause counts as a new one, even when the check then blocks and leaves it in place (#114 I2).
        suspensions++;
        stopping = false;
        WorkingAim = run.Turn.Request.Aim;
        var continues = false;
        SessionStatus? outcome = null;
        try
        {
            Notify(OnChange);
            if (await PreflightOrStoppedAsync(ct) is { } blocker)
            {
                if (blocker is SessionStatus.Stopped) Suspended = null;
                outcome = blocker;
                return;
            }
            // The live thread after the preflight: nothing read before it is written back (#114 X2).
            var index = Project.AgentThread?.Turns.ToList().FindIndex(turn => turn.Id == run.Turn.Id) ?? -1;
            if (Project.AgentThread is not { } thread || index < 0)
            {
                Suspended = null;
                outcome = new SessionStatus.Idle();
                return;
            }
            Suspended = null;
            run.Turn = thread.Turns[index] with { State = AgentTurnState.Running };
            Project = Project with { AgentThread = thread with { Turns = [.. thread.Turns.Select((turn, at) => at == index ? run.Turn : turn)] } };
            await ExecuteAsync(run, ct);
            continues = true;
        }
        finally
        {
            if (continues)
            {
                active = false;
                WorkingAim = null;
            }
            else End(outcome);
        }
        await DrainAsync(ct);
    }

    /// <summary>A new turn for a request. A steer that waited keeps the row it took when it was accepted (#114 V3).</summary>
    private Run NewRun(AgentRequest next, Steer? steer)
    {
        var (request, cut) = Outgoing(next);
        if (request.Aim is null) request = request with { Aim = AgentAim.Clip(OpenClipId) };
        var ordinal = (Project.AgentThread?.Turns ?? []).Select(turn => int.TryParse(turn.Id.AsSpan(1), out var number) ? number : 0).DefaultIfEmpty().Max() + 1;
        var turn = new AgentTurn($"t{ordinal}", AgentTurnKind.Agent, now(), request, LlmCatalog.WireId(connector.Id), model, "", [],
            AgentTurnState.Running, [], [], []);
        var run = new Run(turn, AgentAimBounds.ResolveRange(request.Aim, Project))
        {
            AimedChange = steer is { } waiting ? waiting.Row : AimedChange(request.Aim, Project),
            OwnAim = next.Aim?.Kind == AgentAimKind.Mark ? request.Aim : null,
        };
        // Said when the run's first request goes out, and not at all if it never does (#114 H4, I4).
        if (cut is not null) Provisional(() => Notify(MarkCut, cut));
        return run;
    }

    private async Task DrainAsync(CancellationToken ct)
    {
        if (active) return;
        active = true;
        SessionStatus? outcome = null;
        try
        {
            while (queue.Count > 0 && Status is not SessionStatus.ApprovalRequired && !ct.IsCancellationRequested)
            {
                Suspended = null;
                stopping = false;
                WorkingAim = queue.Peek().Request.Aim;
                Notify(OnChange);
                var blocker = await PreflightOrStoppedAsync(ct);
                if (blocker is SessionStatus.Stopped)
                {
                    DropCheckedRequest();
                    outcome = blocker;
                    break;
                }
                if (blocker is not null)
                {
                    // A turn that can't start sends none of the steers accepted for it (#114 X1); an approval keeps the queue.
                    if (blocker is not SessionStatus.ApprovalRequired) DropCheckedRequest();
                    outcome = blocker;
                    break;
                }
                // A queue a reentrant settle emptied during the check has nothing left to send (#114 F2).
                if (queue.Count == 0) break;
                var next = queue.Dequeue();
                // A steer that waited here opens its own turn; it counts as sent only when that turn's request goes out
                // (#114 Z7).
                promoted = next.Steer;
                var run = NewRun(next.Request, next.Steer);
                // An answer carries its question, built from the project as it is now, while the question's turn is still
                // the latest (#114 round 8, XM4).
                if (next.Answers is { } answers && OpenQuestion == answers) run.Question = answers.Question.Text;
                await ExecuteAsync(run, ct);
            }
        }
        finally
        {
            // Every way out, a Stop, a blocker, cancellation (also before the first check), an error or the end of the queue,
            // ends here (#114 A3, A6).
            End(outcome, preflight: true);
        }
    }

    /// <summary>The creator's request whose check was stopped, or failed, isn't sent and leaves the queue unquoted; a steer
    /// stays to be quoted with the rest when the drain settles (#114 Y4, W2).</summary>
    private void DropCheckedRequest()
    {
        if (queue.Count > 0 && queue.Peek().Steer is null) queue.Dequeue();
    }

    /// <summary>The only way out of a drain or a resume, so an idle session never holds a queue. Everything still queued,
    /// steers and the creator's requests, is quoted back once in the order it was accepted, with the steers being prepared
    /// or steering. A key approval keeps its queue for after Allow (#114 X1, W2, A3, A6).</summary>
    private void Settle() => Quote(Settlement(Status is SessionStatus.ApprovalRequired));

    /// <summary>Ends a drain or a resume with <paramref name="outcome"/>, or with the status it has. The session is freed and
    /// everything that won't go out is taken before anything hears of the ending, and only that batch is quoted after: a
    /// notification that sends, steers or continues starts work this ending can't take (#114 H3, H4).</summary>
    private void End(SessionStatus? outcome, bool preflight = false)
    {
        active = false;
        WorkingAim = null;
        provisional.Clear();
        // A promoted steer no run claimed is quoted with the rest, never lost (#114 I3).
        (int Order, AgentRequest Request)[] unclaimed = promoted is { } steer ? [(steer.Order, steer.Request)] : [];
        promoted = null;
        (int Order, AgentRequest Request)[] batch = [.. unclaimed, .. Settlement((outcome ?? Status) is SessionStatus.ApprovalRequired)];
        if (outcome is not null && preflight) SetPreflightStatus(outcome);
        else if (outcome is not null) SetStatus(outcome);
        Quote(batch);
    }

    /// <summary>Holds a notice about the request being prepared until it goes out (#114 I4).</summary>
    private void Provisional(Action notice) => provisional.Add(notice);

    /// <summary>The request is going out: its notices are told now.</summary>
    private void TellProvisional()
    {
        Action[] notices = [.. provisional];
        provisional.Clear();
        foreach (var notice in notices) notice();
    }

    /// <summary>Tells one observer. An observer's exception is logged, and asserted in DEBUG builds, and never reaches the
    /// session: it can't fail a connector step, skip a cleanup or change what happens to a batch (#114 I3, I6).</summary>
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

    /// <summary>What a settling session takes back: the steers, and everything still queued unless a key approval keeps it
    /// for Allow.</summary>
    private (int Order, AgentRequest Request)[] Settlement(bool keepsQueue) =>
        keepsQueue ? TakeSteering() : [.. TakeQueue(), .. TakeSteering()];

    private async Task ExecuteAsync(Run run, CancellationToken ct)
    {
        if (run.SentMarks.Count == 0 && run.OutgoingMarks.Count == 0 && run.Turn.Request.Aim is { Kind: AgentAimKind.Mark } own) run.OutgoingMarks.Add(own);
        var harness = connector.Id is ConnectorId.ClaudeCode or ConnectorId.Codex && connector is LlmConnector;
        var harnessName = connector.Id == ConnectorId.Codex ? "Codex" : "Claude Code";
        var stopwatch = System.Diagnostics.Stopwatch.StartNew();
        var usage = new List<LlmUsage?>();
        var dropsUnsent = false;
        LastRequestMetrics = null;
        Next = [];
        if (activityTurnId != run.Turn.Id)
        {
            activityTurnId = run.Turn.Id;
            activityStartedAt = now();
            activityEndedAt = null;
            finishedSteps = [];
        }
        WorkingAim = run.Turn.Request.Aim;
        try
        {
            // A promoted steer's turn is published only when its request goes out, so no snapshot or save holds an unsent
            // steer (#114 R11).
            if (!harness && promoted is null) Save(run.Turn);
            var index = 0;
            var badReply = false;
            while (index < stepBudget || run.Feedback is not null && run.DidMatchRetry)
            {
                if (stopping || ct.IsCancellationRequested) break;
                var blocker = index > 0 ? await PreflightAsync(ct) : null;
                // Stopped while that check waited: nothing more goes out, even when it said ready or asked for a key, and the
                // stopped turn can't be continued (#114 Y5, I8).
                if (stopping || ct.IsCancellationRequested) break;
                if (blocker is not null)
                {
                    dropsUnsent = true;
                    Finish(run, blocker, resumable: true);
                    return;
                }
                Retarget(run, steering, publish: promoted is null);
                // The steers are taken before any of them is said to have lost its mark, so one accepted meanwhile waits for the
                // next request (#114 H4). One accepted while the retarget was saved is in this batch, so the run takes its aim
                // too, without saving again (#114 I7).
                Steer[] taken = [.. steering];
                steering.Clear();
                preparing.AddRange(taken);
                Retarget(run, taken, publish: false);
                WorkingAim = run.Turn.Request.Aim;
                var steers = taken.Select(steer => Outgoing(steer.Request)).ToArray();
                run.Steering.AddRange(steers.Select(checkedSteer => checkedSteer.Request));
                run.OutgoingMarks.AddRange(steers.Select(checkedSteer => checkedSteer.Request.Aim).OfType<AgentAim>().Where(aim => aim.Kind == AgentAimKind.Mark));
                if (steers.Select(checkedSteer => checkedSteer.Cut).OfType<AgentAim>().FirstOrDefault() is { } steerCut) Provisional(() => Notify(MarkCut, steerCut));
                SetStatus(new SessionStatus.Running(run.Turn.Summary, index + 1));
                var expectedProposalInputs = Project;
                if (stopping || ct.IsCancellationRequested) break;
                AgentChatReply reply;
                try
                {
                    RawCompletion raw;
                    if (harness) raw = await CompleteHarnessAsync(run, ct);
                    else
                    {
                        var pictures = NewMarkPictures(run);
                        // The picture notices are told with the step's first request, and by a retry only when what it carries
                        // changed (#114 PM1, PW2).
                        PictureCounts? told = null;
                        raw = await CompleteAsync(async () =>
                        {
                            // Everything awaited comes first: the project digest, then the pictures. The marks are checked
                            // against the live project after that, and the request is built from that check with nothing
                            // awaited in between; a picture whose mark was cut leaves its slot to the next mark (#114 K2, K3).
                            var digest = await DigestAsync(ct);
                            do await FillPicturesAsync(pictures, ct);
                            while (RecheckMarks(run, pictures) && pictures.HasMore && !stopping && !ct.IsCancellationRequested);
                            var counts = NotePictures(run, pictures, told);
                            var request = MakeRequest(run, digest, pictures);
                            // The request is ready: its steers go out with it now, unless the turn was stopped first (#114 Y5).
                            if (stopping || ct.IsCancellationRequested) throw new OperationCanceledException();
                            // A promoted steer's turn is saved first: until that save passes, the steer, those taken with it
                            // and their notices stay unsent, so a refused save quotes the steer and says nothing went (#114 J1).
                            if (promoted is not null)
                            {
                                // A refused save sends nothing: the steers taken with the promoted steer are quoted with it, once,
                                // and none is queued again (#114 OM2, OW3).
                                try { Save(run.Turn); }
                                catch
                                {
                                    dropsUnsent = true;
                                    throw;
                                }
                                promoted = null;
                            }
                            MarkSent(run, pictures);
                            preparing.Clear();
                            TellProvisional();
                            told = counts;
                            return request;
                        }, ct);
                    }
                    usage.Add(raw.Usage);
                    if (stopping || ct.IsCancellationRequested) break;
                    reply = AgentChatReply.Read(raw, harness);
                    badReply = false;
                }
                catch (LlmException error) when (!harness && error.Error.Kind == LlmErrorKind.InvalidOutput && !badReply)
                {
                    if (stopping || ct.IsCancellationRequested) break;
                    badReply = true;
                    run.Feedback = $"Your reply did not match agent_step: {error.Error.Reason} Reply again using the required schema.";
                    continue;
                }
                index++;
                run.Feedback = null;
                run.Turn = run.Turn with { Summary = reply.Say };
                if (!reply.Done) SetStatus(new SessionStatus.Running(reply.Say, index));
                foreach (var call in reply.Calls)
                {
                    if (stopping || ct.IsCancellationRequested) break;
                    BeginActivityStep(call);
                    try { expectedProposalInputs = await PerformAsync(call, run, expectedProposalInputs, ct) ?? expectedProposalInputs; }
                    finally { FinishActivityStep(); }
                }
                if (stopping || ct.IsCancellationRequested) break;
                Retarget(run);
                // A question ends the turn, finalized as a finished one is: a stale check is run again and a refusal says
                // why. The summary keeps the question, so a reloaded transcript and the next request show it (#114 V1, V10).
                if (reply.Question is { } question && Mode != AgentMode.Claude)
                {
                    FinalizeChecks(run, ct, refreshOnly: true);
                    run.Turn = run.Turn with { Summary = AgentChatPrompt.QuestionSummary(reply.Say, question.Text) };
                    // The steers it leaves are dropped, decided before anything hears of the question (#114 I6).
                    dropsUnsent = true;
                    Finish(run, new SessionStatus.Waiting(question));
                    return;
                }
                if (!reply.Done)
                {
                    if (harness) throw AgentChatPrompt.Invalid($"The {harnessName} session did not finish its turn.");
                    continue;
                }
                if (!harness && steering.Count > 0 && index < stepBudget) continue;
                var mismatch = AgentChatMatch.Missing(reply.Say, run.Turn.Changes, run.Claims);
                if (mismatch is not null && !harness && !run.DidMatchRetry)
                {
                    run.DidMatchRetry = true;
                    run.Feedback = $"Your summary mentions {mismatch}, but no {mismatch} change was made. Fix it or correct the summary.";
                    continue;
                }
                Next = reply.Next;
                FinalizeChecks(run, ct, mismatch);
                if (reply.Learn is not null) RecordLearning(reply.Learn, run.Turn);
                Finish(run, new SessionStatus.Finished());
                return;
            }
            if (stopping || ct.IsCancellationRequested) Finish(run, new SessionStatus.Stopped());
            else Finish(run, new SessionStatus.Budget(stepBudget), resumable: true);
        }
        catch (HarnessToolDiscoveryException) when (!stopping && !ct.IsCancellationRequested)
        {
            SetStatus(new SessionStatus.Failed($"{harnessName} couldn't connect to VoxClip's tools. Try again."));
        }
        catch (Exception error)
        {
            var outcome = stopping || ct.IsCancellationRequested ? new SessionStatus.Stopped() : Failure(error, run.Turn);
            try { Finish(run, outcome, resumable: outcome is not SessionStatus.Stopped); }
            catch (Exception) { SetStatus(new SessionStatus.Failed("Couldn't save the chat turn. The project and paid output are intact.")); }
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
            // A stopped turn, one whose check between steps failed, or one that ends with a question sends none of its steers
            // on: the promoted steer that never went out, the steers accepted while it ran and those still waiting in the
            // queue are quoted once, in the order they were accepted (#114 X1, Z3, Z7, V5, V9). Stopped is read from the
            // outcome too: a connector can report its own cancellation without Stop or a cancelled token (#114 Y4). Requests
            // the creator queued stay and go out in order; one queued before a question doesn't answer it (#114 XM2).
            var stopped = stopping || ct.IsCancellationRequested || Status is SessionStatus.Stopped;
            // Notices about a request that never went out are dropped with it (#114 I4).
            provisional.Clear();
            var unsentPromoted = promoted;
            promoted = null;
            (int Order, AgentRequest Request)[] promotedUnsent = unsentPromoted is null ? [] : [(unsentPromoted.Order, unsentPromoted.Request)];
            // The caller's cancellation ends the drain too: nothing queued goes out, so the steers and the creator's queued
            // requests are quoted together, in the order they were accepted (#114 C1).
            if (ct.IsCancellationRequested) DropUnsent([.. promotedUnsent, .. TakeQueue()]);
            else if (dropsUnsent || stopped) DropUnsent([.. promotedUnsent, .. TakeWaitingSteers()]);
            else
            {
                // Steers left over wait behind the steers already waiting, which were accepted before them, and ahead of the
                // creator's queued requests (#114 Z7, W3). The queue is set before the promoted steer is quoted (#114 H4).
                if (preparing.Count + steering.Count > 0)
                {
                    var front = queue.TakeWhile(item => item.Steer is not null).ToArray();
                    var leftover = preparing.Concat(steering).Select(steer => (steer.Request, false, (Steer?)steer, (AskedQuestion?)null, steer.Order));
                    queue = new(front.Concat(leftover).Concat(queue.Skip(front.Length)));
                }
                preparing.Clear();
                steering.Clear();
                Quote(promotedUnsent);
            }
        }
    }

    /// <summary>The check a turn ends with. A finished turn checks the final clip unless its own check still matches; a turn
    /// that ends with a question runs a stale check again and keeps none it didn't make. Both say why a change was refused
    /// or claimed without being made (#114 V10).</summary>
    private void FinalizeChecks(Run run, CancellationToken ct, string? mismatch = null, bool refreshOnly = false)
    {
        var prior = run.Checked;
        var clip = prior?.ClipId ?? OpenClipId ?? Project.Edits.ActiveClipId ?? Project.Edits.Clips.FirstOrDefault()?.Id;
        var explicitTargets = prior?.Targets ?? [];
        var names = explicitTargets.Concat(TimelineCheck.NamedPlatforms(run.Turn.Request.Text)
            .Except(explicitTargets, StringComparer.OrdinalIgnoreCase)).ToArray();
        var stale = prior is null || prior.Value.Project != (Project with { AgentThread = null }) || explicitTargets.Count != names.Length;
        if (refreshOnly ? run.Turn.Check is not null && stale : stale || run.Turn.Check is null)
        {
            run.Turn = run.Turn with { Check = null };
            if (clip is not null)
            {
                try
                {
                    var result = check is null ? HarnessTools.CheckTimeline(Project, clip, names, sharedRoot, projectPath)
                        : JsonNode.Parse(check(Project, clip, names).GetRawText());
                    run.Turn = run.Turn with { Check = ReadCheck(result) };
                }
                catch (Exception) when (!ct.IsCancellationRequested) { }
            }
        }
        if (mismatch is not null) AppendCheck(run, $"Claude said it added {mismatch}, but nothing changed there.");
        if (run.Refusal is not null) AppendCheck(run, $"Couldn't make this change: {run.Refusal}");
    }

    private sealed class HarnessToolDiscoveryException : Exception { }

    private async Task<RawCompletion> CompleteHarnessAsync(Run run, CancellationToken ct)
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
        activeHarness = host;
        harnessCancellation = cancellation;
        try
        {
            // The pictures are taken first; the marks are then checked against the live project and the request is built from
            // that check with nothing awaited in between (#114 K2, K3).
            var pictures = NewMarkPictures(run);
            do await FillPicturesAsync(pictures, turnToken);
            while (RecheckMarks(run, pictures) && pictures.HasMore && !stopping && !turnToken.IsCancellationRequested);
            _ = NotePictures(run, pictures, told: null);
            var aim = AimContext(run);
            var instruction = prompt.HarnessInstruction(OutgoingTurn(run), History(run.Turn.Id), aim, SteeringJson(run),
                ReviewLevel, Mode == AgentMode.Claude, NotesBlock(run.Turn.Request, aim), Project.StyleKit, LearningsBlock(run.Turn));
            var request = new LlmRequest(LlmFeature.AgentChat, prompt.HarnessSystem, null, instruction, "agent_turn",
                prompt.HarnessSchema, 4096, effort, TimeSpan.FromSeconds(120), null, "agent-chat-session-v1")
                { AgentChatKeyApproved = keyApprovedThreads.Contains(ThreadId), HarnessConnection = host.Connection };
            if (pictures.Images.Count > 0) request = request with { Images = pictures.Images.Select(picture => picture.Image).ToArray() };
            // The request is ready: its steers go out with it now, unless the turn was stopped first (#114 Y5).
            if (stopping || turnToken.IsCancellationRequested) throw new OperationCanceledException();
            MarkSent(run, pictures);
            preparing.Clear();
            promoted = null;
            TellProvisional();
            var answer = await SendWithThoughtsAsync(request, turnToken);
            if (!rpc.HasListedTools) throw new HarnessToolDiscoveryException();
            return answer;
        }
        finally
        {
            host.Dispose();
            cancellation.Cancel();
            activeHarness = null;
            harnessCancellation = null;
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
            if (stopping || linked.IsCancellationRequested || Project.Id != projectId)
                throw new HarnessException("This chat request is no longer open.");
            var args = arguments.ValueKind switch
            {
                JsonValueKind.Undefined => new JsonObject(),
                JsonValueKind.Object => JsonNode.Parse(arguments.GetRawText())!.AsObject(),
                _ => throw new HarnessException("The tool expects object arguments.")
            };
            var call = new AgentChatReply.Call(names[tool], args);
            BeginActivityStep(call);
            SetStatus(new SessionStatus.Running(run.Turn.Summary, finishedSteps.Length + 1));
            try
            {
                var count = run.Results.Count;
                snapshot = await PerformAsync(call, run, snapshot, linked.Token, advanceOnRead: true) ?? snapshot;
                linked.Token.ThrowIfCancellationRequested();
                if (run.Results.Count == count) throw new HarnessException("This chat request is no longer open.");
                var result = run.Results[^1]!;
                var output = result["result"]!.AsObject();
                if (result["ok"]?.GetValue<bool>() != true)
                    throw new HarnessException(AgentChatPrompt.String(output["refusal"]) ?? AgentChatPrompt.Text(output));
                var frames = tool == HarnessTool.ReadFrames ? run.Images.Select(image => new HarnessFrame(0, 0, Convert.ToBase64String(image.Data))).ToArray() : null;
                return new HarnessResult(output.DeepClone().AsObject(), frames);
            }
            finally { FinishActivityStep(); }
        }
    }

    /// <summary>Sends the step's request, trying again after a network error or timeout. Each attempt builds the request again,
    /// so a mark whose frame was cut during the wait goes without it.</summary>
    private async Task<RawCompletion> CompleteAsync(Func<Task<LlmRequest>> build, CancellationToken ct)
    {
        activeStep = new(0, null, "connector", null, now());
        Notify(OnChange);
        try { return await CompleteWithRetriesAsync(build, ct); }
        finally { activeStep = null; Notify(OnChange); }
    }

    private async Task<RawCompletion> CompleteWithRetriesAsync(Func<Task<LlmRequest>> build, CancellationToken ct)
    {
        foreach (var seconds in new[] { 2, 8, 30 })
        {
            try { return await SendWithThoughtsAsync(await build(), ct); }
            catch (LlmException error) when (error.Error.Kind is LlmErrorKind.Network or LlmErrorKind.Timeout)
            {
                if (stopping) throw new OperationCanceledException();
                await delay(TimeSpan.FromSeconds(seconds), ct);
                if (stopping) throw new OperationCanceledException();
            }
        }
        return await SendWithThoughtsAsync(await build(), ct);
    }

    private async Task<RawCompletion> SendWithThoughtsAsync(LlmRequest request, CancellationToken ct)
    {
        var attempt = new object();
        thoughtAttempt = attempt;
        var context = SynchronizationContext.Current;
        try { return await connector.SendAsync(request with { OnThought = PublishAsync }, model, ct); }
        finally
        {
            thoughtAttempt = null;
            if (thoughtSummary.Length > 0) { thoughtSummary = ""; Notify(OnChange); }
        }

        void Publish(string text)
        {
            if (thoughtAttempt != attempt || stopping || ct.IsCancellationRequested) return;
            var summary = text.Trim();
            if (summary.Length > 600) summary = summary[..600];
            if (summary.Length == 0 || summary == thoughtSummary) return;
            thoughtSummary = summary;
            Notify(OnChange);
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
        if (usesKey is null) return new SessionStatus.Unavailable(new ConnectorStatus.Unavailable("VoxClip couldn't tell how this connector is signed in."));
        return usesKey == true && !keyApprovedThreads.Contains(ThreadId) ? new SessionStatus.ApprovalRequired(new(connector.Id, model, estimatedUSD, ThreadId)) : null;
    }

    private void Finish(Run run, SessionStatus outcome, bool resumable = false)
    {
        // A promoted steer whose request never went out leaves no turn behind: it is quoted instead, and no later
        // request carries it as the creator's message (#114 Z7).
        if (promoted is not null && run.Turn.Changes.Count == 0 && Project.AgentThread is { } thread)
        {
            Project = Project with { AgentThread = thread with { Turns = [.. thread.Turns.Where(turn => turn.Id != run.Turn.Id)] } };
            SetStatus(outcome);
            return;
        }
        var state = outcome switch
        {
            SessionStatus.Finished => Mode == AgentMode.Claude || (run.Turn.Changes.Count == 0 && run.Turn.Offers.Count == 0) ? AgentTurnState.Kept : AgentTurnState.Pending,
            // A question ends its turn: it is finished, and its rows wait for review as usual (#114 round 8).
            SessionStatus.Waiting => run.Turn.Changes.Count == 0 && run.Turn.Offers.Count == 0 ? AgentTurnState.Kept : AgentTurnState.Pending,
            SessionStatus.Failed or SessionStatus.ModelUnavailable => run.Turn.Changes.Count == 0 ? AgentTurnState.Failed : AgentTurnState.Partial,
            _ => AgentTurnState.Stopped
        };
        run.Turn = run.Turn with { State = state, CompletedAt = outcome is SessionStatus.Finished or SessionStatus.Waiting ? now() : null };
        Save(run.Turn);
        if (resumable) Suspended = run;
        // Recorded with the status, so whoever it tells sees the card (#114 round 8, V6).
        if (outcome is SessionStatus.Waiting question) questions[TurnKey.Of(run.Turn)] = question.Question;
        SetStatus(outcome);
    }

    private ClipProject? Save(AgentTurn turn, ClipProject? candidate = null, bool appliedProposal = false)
    {
        var basis = candidate ?? Project;
        var thread = basis.AgentThread ?? new AgentThread(ThreadId, Mode, []);
        if (thread.Turns.LastOrDefault() is { } current && current.Id == turn.Id)
        {
            var offers = current.Offers.ToDictionary(offer => offer.Id);
            turn = turn with { Events = current.Events, Offers = turn.Offers.Select(offer => offers.GetValueOrDefault(offer.Id) ?? offer).ToArray() };
        }
        var previous = Project;
        var checkpoint = AgentTurns.Record(turn, basis with { AgentThread = thread }, thread.Id);
        Project = checkpoint;
        var saved = appliedProposal && SaveProposal is { } saveProposal ? saveProposal(checkpoint) : checkpoint;
        if (ReferenceEquals(Project, checkpoint)) Project = saved ?? previous;
        Notify(OnChange);
        return saved;
    }

    private AgentMode Mode => Project.AgentThread?.Mode ?? defaultMode;
    private string ThreadId => Project.AgentThread?.Id ?? $"agent-{Project.Id}";

    public bool HasKeyApproval(ConnectorId id) => connector.Id == id && keyApprovedThreads.Contains(ThreadId);
    private string? OpenClipId => LiveContext.ClipId ?? Project.Edits.Clips.FirstOrDefault(clip => clip.Selected)?.Id;
    private void SetPreflightStatus(SessionStatus value)
    {
        activityTurnId = null;
        activityStartedAt = null;
        activityEndedAt = null;
        activeStep = null;
        finishedSteps = [];
        SetStatus(value);
    }

    private void SetStatus(SessionStatus value)
    {
        if (value is SessionStatus.Running) activityEndedAt = null;
        else if (activityStartedAt is not null && activityEndedAt is null) activityEndedAt = now();
        Status = value;
        Notify(OnChange);
    }

    private void BeginActivityStep(AgentChatReply.Call call)
    {
        HarnessTool? kind = HarnessToolDefinition.AgentTools.TryGetValue(call.Tool, out var tool) ? tool : null;
        var target = ClipTarget(call.Args);
        if (kind == HarnessTool.ProposeTimeline && call.Args["timelines"] is JsonArray timelines)
        {
            var targets = timelines.OfType<JsonObject>().Select(ClipTarget).OfType<string>().Distinct(StringComparer.Ordinal).Take(2).ToArray();
            target = targets.Length == 1 ? targets[0] : null;
        }
        activeStep = new(finishedSteps.Length + 1, kind, call.Tool, target, now());
        Notify(OnChange);
    }

    private static string? ClipTarget(JsonObject arguments) =>
        arguments["clipId"] is JsonValue clip && clip.TryGetValue<string>(out var id) ? id : null;

    private void FinishActivityStep()
    {
        if (activeStep is not { } step) return;
        finishedSteps = finishedSteps.Add(new(step, now()));
        activeStep = null;
        Notify(OnChange);
    }

    private static void AppendCheck(Run run, string line) => run.Turn = run.Turn with { Check = new(false, [.. run.Turn.Check?.Lines ?? [], line]) };

    private void Retarget(Run run, bool publish = true) => Retarget(run, steering, publish);

    /// <summary>Points the run at the newest aim among <paramref name="steers"/>, and saves it when <paramref name="publish"/>
    /// is set.</summary>
    private void Retarget(Run run, IReadOnlyList<Steer> steers, bool publish)
    {
        if (steers.LastOrDefault(steer => steer.Request.Aim is not null) is not { Request.Aim: { } requested } steered) return;
        var aim = Sendable(requested);
        if (aim == run.Turn.Request.Aim) return;
        run.Turn = run.Turn with { Request = run.Turn.Request with { Aim = aim } };
        run.Range = AgentAimBounds.ResolveRange(aim, Project);
        // The row as it was when the steer was accepted: one kept, chosen or undone since makes the revision stale (#114 V3).
        run.AimedChange = steered.Row;
        if (publish) Save(run.Turn);
    }

    /// <summary>A mark goes out at its source frame's place on the clip clock; a mark whose frame was cut goes out as the
    /// clip aim, with no image or coordinates (ADR-R48).</summary>
    private AgentAim Sendable(AgentAim aim) =>
        aim.Kind != AgentAimKind.Mark ? aim : aim.ResolvingMark(Project) ?? AgentAim.Clip(aim.ClipId);

    /// <summary>A queued message or steer re-checks its mark when it goes out, not when it was queued: a mark whose frame was cut
    /// meanwhile goes as the clip aim, with no image or coordinates, returned as <c>Cut</c> so the caller says so.</summary>
    private (AgentRequest Request, AgentAim? Cut) Outgoing(AgentRequest request)
    {
        if (request.Aim is not { Kind: AgentAimKind.Mark } aim) return (request, null);
        var sendable = Sendable(aim);
        return (request with { Aim = sendable }, sendable.Kind == AgentAimKind.Mark ? null : sendable);
    }

    private JsonNode AimContext(Run run) =>
        run.Range?.Context ?? AgentAimContext.Build(run.Turn.Request.Aim ?? AgentAim.Clip(OpenClipId), Project);

    private static JsonArray SteeringJson(Run run) =>
        new(run.Steering.Select(addition => JsonSerializer.SerializeToNode(addition, Wire.AgentRequest)).ToArray());

    /// <summary>Every request checks the run's marks again as it goes out, retries included: the turn's own, each steer's and
    /// each picture's. A mark whose frame was cut since goes as its clip aim, with no picture or coordinates, and the composer
    /// says so (ADR-R48).</summary>
    /// <returns>True when a picture was dropped because its mark was cut.</returns>
    private bool RecheckMarks(Run run, MarkPictures pictures)
    {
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
        var dropped = pictures.Images.Select(picture => Sendable(picture.Aim)).FirstOrDefault(aim => aim.Kind != AgentAimKind.Mark);
        pictures.Images.RemoveAll(picture => Sendable(picture.Aim).Kind != AgentAimKind.Mark);
        // A mark cut at this check is retired for the step: its message now carries only the clip, so restoring the frame
        // doesn't bring its picture back (#114 L3).
        foreach (var aim in pictures.Marks)
            if (Sendable(aim).Kind != AgentAimKind.Mark && !pictures.IsRetired(aim)) pictures.Retired.Add(aim);
        cut ??= dropped;
        if (cut is not null) Provisional(() => Notify(MarkCut, cut));
        return dropped is not null;
    }

    public AgentReviewLevel ReviewLevel { get; set; } = AgentReviewLevel.Balanced;

    /// <summary>Each marked picture travels with the message that carried the mark: the first message or a steer, at any step,
    /// in order, at most <see cref="MaxMarkPictures"/> per request. Each picture goes once per run. Without an image, the step's
    /// prompt still carries the mark's time and coordinates; marks past the cap go that way and the composer says so. These
    /// are the step's new marks; <see cref="FillPicturesAsync"/> takes their pictures.</summary>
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
    private async Task FillPicturesAsync(MarkPictures pictures, CancellationToken ct)
    {
        while (true)
        {
            pictures.Images.RemoveAll(picture => Sendable(picture.Aim).Kind != AgentAimKind.Mark);
            if (pictures.Images.Count >= MaxMarkPictures || !pictures.HasMore || stopping || ct.IsCancellationRequested) return;
            var aim = pictures.Marks[pictures.Next++];
            if (Sendable(aim).Kind != AgentAimKind.Mark || pictures.IsRetired(aim)) continue;
            if (await MarkImageAsync(aim, ct) is { } image) pictures.Images.Add((aim, image));
            else if (pictures.Capturing && !stopping && !ct.IsCancellationRequested) pictures.Unavailable.Add(aim);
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
    /// whose picture couldn't be taken and how far down the marks the captures have gone.</summary>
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
    private PictureCounts NotePictures(Run run, MarkPictures pictures, PictureCounts? told)
    {
        var kept = pictures.Images;
        // Only a mark whose place is in the request counts: whether it still resolves in the project says nothing about
        // what went (#114 J3).
        var carried = new[] { run.Turn.Request.Aim, run.OwnAim }.Concat(run.Steering.Select(steer => steer.Aim)).OfType<AgentAim>()
            .Where(aim => aim.Kind == AgentAimKind.Mark).ToArray();
        bool Carried(AgentAim aim) => carried.Any(aim.IsSameMark);
        var counts = new PictureCounts(pictures.Unavailable.FirstOrDefault(Carried), kept.Count,
            pictures.Marks.Count(aim => Carried(aim) && !kept.Any(picture => picture.Aim.IsSameMark(aim))));
        if (counts.Missing is { } missing && missing != told?.Missing) Provisional(() => Notify(PictureUnavailable, missing));
        if (pictures.Capturing && pictures.Marks.Count > MaxMarkPictures && counts.Positions > 0 &&
            (counts.Pictures, counts.Positions) != (told?.Pictures, told?.Positions))
            Provisional(() => Notify(PicturesCapped, counts.Pictures, counts.Positions));
        return counts;
    }

    /// <summary>What a request's picture notices said: the first mark without its picture, and how many pictures and
    /// positions went.</summary>
    private sealed record PictureCounts(AgentAim? Missing, int Pictures, int Positions);

    private async Task<LlmImage?> MarkImageAsync(AgentAim? aim, CancellationToken ct)
    {
        if (aim is not { Kind: AgentAimKind.Mark, Shape: { } shape } || shape.Region() is null ||
            !connector.SupportsImages || MarkedFrame is not { } capture || stopping || ct.IsCancellationRequested) return null;
        var image = await capture(aim, ct);
        return !stopping && !ct.IsCancellationRequested && image is { MediaType: "image/jpeg", Width: > 0 and <= 320, Height: > 0 and <= 320 } ? image : null;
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
    private LlmRequest MakeRequest(Run run, JsonObject digest, MarkPictures pictures)
    {
        var outgoing = OutgoingTurn(run).Request;
        var message = outgoing with { StyleKit = outgoing.StyleKit ?? Project.StyleKit };
        var aim = AimContext(run);
        var instruction = prompt.Instruction(digest, History(run.Turn.Id), message,
            aim, run.Results, SteeringJson(run), run.Feedback, ReviewLevel, Mode == AgentMode.Claude, NotesBlock(run.Turn.Request, aim),
            LearningsBlock(run.Turn));
        return new(LlmFeature.AgentChat, prompt.System, null, instruction, prompt.SchemaName, prompt.Schema, 4096,
            effort, TimeSpan.FromSeconds(120), null, "agent-chat-v3")
        {
            Images = pictures.Images.Count > 0 ? pictures.Images.Select(picture => picture.Image).ToArray() : run.Images,
            AgentChatKeyApproved = keyApprovedThreads.Contains(ThreadId),
        };
    }
}
