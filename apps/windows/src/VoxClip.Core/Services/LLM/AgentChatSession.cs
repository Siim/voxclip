#pragma warning disable CS1591
using System.Collections.Immutable;
using System.Text.Json;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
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
    /// <summary>Called when a queued message or steer goes out without its mark because the marked frame was cut meanwhile; the
    /// composer then asks the creator to mark it again.</summary>
    public Action? MarkCut { get; set; }
    /// <summary>Called when more marked messages go out in one request than it can carry pictures for; the rest go as their
    /// positions, and the composer says so.</summary>
    public Action? PicturesCapped { get; set; }
    /// <summary>Called with a notice for the composer: one quoting accepted steers that never went out because their turn's
    /// preflight failed or the turn was stopped (they are dropped, never sent with a later turn, #114 X1), or one saying an
    /// answer started again because the project changed while the turn waited (#114 round 6).</summary>
    public Action<string>? Notice { get; set; }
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
    /// recorded when it was accepted, for the steered revision's stale check.</summary>
    private Queue<(AgentRequest Request, bool StartsNewTurn, Steer? Steer)> queue = [];
    private readonly List<Steer> steering = [];
    /// <summary>The steers taken for the request being prepared. They count as sent only when that request goes out
    /// (#114 Y5).</summary>
    private readonly List<Steer> preparing = [];
    private bool active;
    private bool stopping;
    /// <summary>The retry snapshot of a turn that parked on a question, ran out of steps, was blocked or failed.</summary>
    private Run? suspended;
    /// <summary>The turn parked on a question that an answer resumes. Stop ends it (#114 V1). It blocks nothing while it
    /// waits, so the answer checks once that the project still matches what the turn parked over (#114 round 6).</summary>
    private Parked? parked;
    /// <summary>A steer that waited in the queue and now opens its own turn. Like any steer, it counts as sent only when that
    /// turn's request goes out (#114 Z7).</summary>
    private AgentRequest? promoted;

    /// <summary>The turn parked on a question, with the whole project as it parked, hashed without the turn's own row
    /// (#114 round 7).</summary>
    private sealed record Parked(string TurnId, Question Question, string? Digest);

    /// <summary>An answer that resumes its paused turn. At the first handoff to the provider, in the same step, it checks
    /// that the project still hashes as it did when the turn parked; if not, the answer starts again as its own turn
    /// (#114 round 7). <paramref name="State"/> is the paused turn's state before the answer resumed it: a turn with rows
    /// stays reviewable if it starts again.</summary>
    private sealed record Gate(string? Digest, Question Question, AgentRequest Answer, AgentTurnState State);

    private sealed class RestartException(Gate gate) : Exception
    {
        public Gate Gate { get; } = gate;
    }

    /// <summary>Set when an answer's freshness check failed at its handoff, for the answer to start again (#114 round 7).</summary>
    private Gate? restarting;

    /// <summary>An accepted steer and its aimed row as it was then. The steered revision is checked against it: a row kept,
    /// chosen or undone meanwhile makes the revision stale (#114 V3).</summary>
    private sealed record Steer(AgentRequest Request, AgentChange? Row);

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
        internal bool Asked;
        /// <summary>The marks whose pictures already went out in this run; a steer with a new mark sends its own (ADR-R48).</summary>
        internal List<AgentAim> SentMarks { get; } = [];
        /// <summary>The marks on the messages going out with the next request, in order: the turn's own, then each steer's.</summary>
        internal List<AgentAim> OutgoingMarks { get; } = [];
        /// <summary>The aimed change as it was when the turn (or its latest steer) took aim. A revision of a row kept, chosen
        /// or undone since then is stale (#114 T4).</summary>
        internal AgentChange? AimedChange;
        /// <summary>The question this turn's request answers, when the answer started again after the project changed
        /// (#114 round 6).</summary>
        internal string? Question;
        /// <summary>An answer's freshness check, made once at the first handoff (#114 round 7).</summary>
        internal Gate? Gate;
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
        // A paused turn whose row is gone, such as after an earlier snapshot came back, can't be answered: it ends here and
        // the steers that waited for it are quoted (#114 R1).
        if (!active && parked is { } waiting && live.AgentThread?.Turns.Any(turn => turn.Id == waiting.TurnId) != true)
            AbandonParkedTurn(new SessionStatus.Stopped());
    }

    /// <summary>The turn paused on a question, if any. The question card answers it by this ID (#114 R2).</summary>
    public string? PausedTurnId => parked?.TurnId;

    /// <summary>The turn this session still runs or waits on: a restored snapshot keeps it, and any other running turn is
    /// stopped (#114 round 7).</summary>
    public string? LiveTurnId => active ? activityTurnId : parked?.TurnId;

    /// <summary>The aim of the request being checked or worked on: the queued request a preflight checks, the turn an answer
    /// resumes, or the running turn as its steers retarget it. Null when nothing is in flight (#114 R8).</summary>
    public AgentAim? WorkingAim { get; private set; }

    /// <summary>An answer from the question card. It goes only to the question it was given for, and only once: a second
    /// click, or a card left over from a replaced session, does nothing (#114 R2).</summary>
    public Task AnswerAsync(AgentRequest request, string turnId, CancellationToken ct = default) =>
        !active && parked is { } waiting && waiting.TurnId == turnId && suspended is not null && Status is SessionStatus.Waiting
            ? ResumeAsync(request, ct) : Task.CompletedTask;

    public async Task SendAsync(AgentRequest request, CancellationToken ct = default, bool startsNewTurn = false, Action? onAccepted = null)
    {
        if (ct.IsCancellationRequested) return;
        // Behind an approval the question waits, so a composer message queues instead of answering it (#114 R6).
        if (!active && parked is not null && Status is SessionStatus.Waiting)
        {
            if (startsNewTurn || request.Skill is not null || request.StyleKit is not null) AbandonParkedTurn();
            else if (suspended is not null)
            {
                await ResumeAsync(request, ct);
                return;
            }
        }
        queue.Enqueue((request, startsNewTurn, null));
        onAccepted?.Invoke();
        if (!active && Status is not SessionStatus.ApprovalRequired) await DrainAsync(ct);
    }

    /// <summary>Ends the suspended turn where it is in the thread, found by its ID: a Find Clips or Make It Postable run may
    /// have appended a turn after it (#114 Z13). A turn still running is marked stopped; one with rows stays reviewable.</summary>
    private void StopWaitingTurn(SessionStatus? status = null)
    {
        if (Project.AgentThread is { } thread && suspended?.Turn.Id is { } id &&
            thread.Turns.FirstOrDefault(turn => turn.Id == id) is { State: AgentTurnState.Running } waiting)
            Project = Project with { AgentThread = thread with { Turns = [.. thread.Turns.Select(turn => turn.Id == id ? waiting with { State = AgentTurnState.Stopped } : turn)] } };
        suspended = null;
        parked = null;
        SetStatus(status ?? new SessionStatus.Idle());
    }

    /// <summary>Ends the turn parked on a question, keeping its transcript. The steers that waited behind its question belong
    /// to it, so they are dropped and quoted; requests the creator queued themselves stay (#114 V1, X1, Y11).</summary>
    private void AbandonParkedTurn(SessionStatus? status = null)
    {
        DropUnsent(TakeWaitingSteers());
        StopWaitingTurn(status);
    }

    /// <summary>The steers waiting in the queue behind a parked question, taken out of it in order (#114 Y11).</summary>
    private AgentRequest[] TakeWaitingSteers()
    {
        var waiting = queue.Where(item => item.Steer is not null).Select(item => item.Request).ToArray();
        queue = new(queue.Where(item => item.Steer is null));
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
    private void Accept(AgentRequest steer) => steering.Add(new(steer, AimedChange(steer.Aim, Project)));

    /// <summary>Drops the accepted steers that never went out, because their turn's preflight failed or the turn was stopped,
    /// and quotes them once. They never go out with a later turn (#114 X1).</summary>
    private void DropUnsent(IEnumerable<AgentRequest>? waiting = null)
    {
        var texts = (waiting ?? []).Concat(preparing.Concat(steering).Select(steer => steer.Request)).Select(request => request.Text).ToArray();
        preparing.Clear();
        steering.Clear();
        if (texts.Length > 0) Notice?.Invoke(NotSentNotice(texts));
    }

    /// <summary>The notice for dropped steers: “Not sent: “…””, quoting each in order (#114 X1).</summary>
    public static string NotSentNotice(IEnumerable<string> texts) => "Not sent: " + string.Join(", ", texts.Select(text => $"“{text}”"));

    /// <summary>The notice for an answer that started again because the project changed while the turn waited (#114 round 6).</summary>
    public static string RestartNotice(string agent) => $"You changed the project while {agent} was waiting, so it started again from your answer.";

    /// <summary>The answer as it goes out after starting again: it carries the question it answers (#114 round 6).</summary>
    internal static string RestartMessage(string question, string answer) => $"You asked: “{question}” My answer: {answer}";

    public void Stop()
    {
        if (!active)
        {
            // Stop on a parked question ends the turn, keeping its transcript (#114 V1).
            if (parked is null) return;
            AbandonParkedTurn(new SessionStatus.Stopped());
            return;
        }
        stopping = true;
        activeHarness?.Dispose();
        harnessCancellation?.Cancel();
    }

    public async Task RespondAsync(AgentChatApproval approval, bool allow, CancellationToken ct = default)
    {
        if (active || Status is not SessionStatus.ApprovalRequired pending || pending.Approval != approval || approval.ThreadId != ThreadId) return;
        var question = parked?.Question;
        if (!allow)
        {
            // Declined: a turn paused on a question ends, keeping its transcript, and nothing waiting goes out (#114 R6).
            if (question is not null) AbandonParkedTurn(new SessionStatus.Idle());
            else SetStatus(new SessionStatus.Idle());
            var waiting = queue.Where(item => item.Steer is not null).Select(item => item.Request).ToArray();
            queue.Clear();
            DropUnsent(waiting);
            suspended = null;
            return;
        }
        keyApprovedThreads.Add(approval.ThreadId);
        // An answer never resumes without its text: the question opens again with the answer still in its field, and
        // answering again checks the project as usual (#114 R6).
        if (question is not null)
        {
            SetStatus(new SessionStatus.Waiting(question));
            return;
        }
        SetStatus(new SessionStatus.Idle());
        if (suspended is not null) await ResumeAsync(ct: ct);
        else await DrainAsync(ct);
    }

    public async Task ResumeAsync(AgentRequest? answer = null, CancellationToken ct = default)
    {
        // The suspended turn is found by its ID wherever it is in the thread (#114 Z13).
        var waiting = parked;
        if (active || suspended is not { } run || Project.AgentThread?.Turns.Any(turn => turn.Id == run.Turn.Id) != true ||
            (waiting is not null && answer is null)) return;
        AgentRequest[] Unsent() => [.. TakeWaitingSteers(), .. answer is null ? Array.Empty<AgentRequest>() : [answer]];
        active = true;
        stopping = false;
        WorkingAim = answer?.Aim ?? run.Turn.Request.Aim;
        OnChange?.Invoke();
        try
        {
            // Nothing is sent: the steers that waited behind the question and the answer are dropped and quoted once, in
            // order. Cancelled, it ends the parked turn (#114 X1, Y4, Y11).
            if (await PreflightOrStoppedAsync(ct) is { } blocker)
            {
                // The billing changed while the question waited: the question stays open behind the approval, with the
                // answer and the steers that waited for it kept, so after Allow answering again checks the project (#114 R6).
                if (blocker is SessionStatus.ApprovalRequired && waiting is not null)
                {
                    SetStatus(blocker);
                    return;
                }
                DropUnsent(Unsent());
                if (blocker is SessionStatus.Stopped) StopWaitingTurn(blocker);
                // The question reopens on the same turn, so answering again resumes it and nothing is left running (#114 Z8).
                else SetStatus(waiting is not null && blocker is not SessionStatus.ApprovalRequired ? new SessionStatus.Waiting(waiting.Question) : blocker);
                return;
            }
            // The live thread after the preflight: nothing read before it is written back (#114 X2).
            var index = Project.AgentThread?.Turns.ToList().FindIndex(turn => turn.Id == run.Turn.Id) ?? -1;
            if (Project.AgentThread is not { } thread || index < 0)
            {
                DropUnsent(Unsent());
                suspended = null;
                SetStatus(new SessionStatus.Idle());
                return;
            }
            suspended = null;
            parked = null;
            // The one freshness check runs at the first handoff, in the same step as the send (#114 round 7). A turn added
            // after the paused one, such as a Find Clips run, changed the project, and the paused turn can't take steps out
            // of place: then the answer starts again now (#114 Z13).
            Gate? early = null;
            if (waiting is not null && answer is not null)
            {
                var gate = new Gate(waiting.Digest, waiting.Question, answer, thread.Turns[index].State);
                if (index != thread.Turns.Count - 1) early = gate;
                else run.Gate = gate;
            }
            if (early is not null)
            {
                SettleRestarted(early, run.Turn.Id);
                await StartAgainAsync(early, ct);
            }
            else
            {
                if (answer is not null) Accept(answer);
                run.Turn = thread.Turns[index] with { State = AgentTurnState.Running };
                Project = Project with { AgentThread = thread with { Turns = [.. thread.Turns.Select((turn, at) => at == index ? run.Turn : turn)] } };
                await ExecuteAsync(run, ct);
                if (restarting is { } restart)
                {
                    restarting = null;
                    await StartAgainAsync(restart, ct);
                }
            }
        }
        finally
        {
            active = false;
            WorkingAim = null;
        }
        await DrainAsync(ct);
    }

    /// <summary>The project changed while the turn waited: the answer starts again from it as its own turn, carrying its
    /// question, and the steers that waited behind the question are quoted, not sent (#114 round 6).</summary>
    private async Task StartAgainAsync(Gate gate, CancellationToken ct)
    {
        var dropped = TakeWaitingSteers();
        var notice = RestartNotice(AgentName);
        Notice?.Invoke(dropped.Length == 0 ? notice : $"{notice} {NotSentNotice(dropped.Select(request => request.Text))}");
        var restart = NewRun(gate.Answer, null);
        restart.Question = gate.Question.Text;
        await ExecuteAsync(restart, ct);
    }

    /// <summary>Whether the project still hashes as it did when the answered turn parked. Called in the same step as the
    /// handoff, so no edit lands between the check and the send (#114 R10).</summary>
    private bool IsFresh(Gate gate, string turnId) =>
        gate.Digest is { } digest && Project.AgentThread?.Turns.Any(turn => turn.Id == turnId) == true &&
        ProjectFreshness.Digest(Project, turnId) == digest;

    /// <summary>Puts the answered turn back as it parked before its answer starts again: a turn with rows stays reviewable
    /// and one without is stopped (#114 round 7).</summary>
    private void SettleRestarted(Gate gate, string turnId)
    {
        if (Project.AgentThread is not { } thread || thread.Turns.FirstOrDefault(turn => turn.Id == turnId) is not { } paused) return;
        var state = gate.State == AgentTurnState.Running ? AgentTurnState.Stopped : gate.State;
        Project = Project with { AgentThread = thread with { Turns = [.. thread.Turns.Select(turn => turn.Id == turnId ? paused with { State = state } : turn)] } };
        OnChange?.Invoke();
    }

    /// <summary>Readies an answer to start again: its turn goes back as it parked, and the steers accepted while it was
    /// checked go with the new turn instead of the answer (#114 round 7).</summary>
    private void RestartAnswer(Gate gate, string turnId)
    {
        SettleRestarted(gate, turnId);
        var carried = preparing.Concat(steering).ToList();
        var at = carried.FindIndex(steer => ReferenceEquals(steer.Request, gate.Answer));
        if (at >= 0) carried.RemoveAt(at);
        preparing.Clear();
        preparing.AddRange(carried);
        steering.Clear();
        restarting = gate;
    }

    private string AgentName => connector.Id is ConnectorId.Codex or ConnectorId.OpenAI ? "Codex" : "Claude";

    /// <summary>A new turn for a request. A steer that waited keeps the row it took when it was accepted (#114 V3).</summary>
    private Run NewRun(AgentRequest next, Steer? steer)
    {
        var request = Outgoing(next);
        if (request.Aim is null) request = request with { Aim = AgentAim.Clip(OpenClipId) };
        var ordinal = (Project.AgentThread?.Turns ?? []).Select(turn => int.TryParse(turn.Id.AsSpan(1), out var number) ? number : 0).DefaultIfEmpty().Max() + 1;
        var turn = new AgentTurn($"t{ordinal}", AgentTurnKind.Agent, now(), request, LlmCatalog.WireId(connector.Id), model, "", [],
            AgentTurnState.Running, [], [], []);
        return new(turn, AgentAimBounds.ResolveRange(request.Aim, Project)) { AimedChange = steer is { } waiting ? waiting.Row : AimedChange(request.Aim, Project) };
    }

    private async Task DrainAsync(CancellationToken ct)
    {
        if (active) return;
        active = true;
        try
        {
            while (queue.Count > 0 && Status is not SessionStatus.ApprovalRequired && !ct.IsCancellationRequested)
            {
                if (parked is not null)
                {
                    if (!queue.Any(item => item.StartsNewTurn)) break;
                    AbandonParkedTurn();
                }
                suspended = null;
                stopping = false;
                WorkingAim = queue.Peek().Request.Aim;
                OnChange?.Invoke();
                var blocker = await PreflightOrStoppedAsync(ct);
                if (blocker is SessionStatus.Stopped)
                {
                    var head = queue.Dequeue();
                    DropUnsent(head.Steer is null ? null : [head.Request]);
                    SetPreflightStatus(new SessionStatus.Stopped());
                    break;
                }
                if (blocker is not null)
                {
                    // A turn that can't start sends none of the steers accepted for it (#114 X1).
                    if (blocker is SessionStatus.ApprovalRequired) DropUnsent();
                    else
                    {
                        var head = queue.Dequeue();
                        DropUnsent(head.Steer is null ? null : [head.Request]);
                    }
                    SetPreflightStatus(blocker);
                    break;
                }
                var next = queue.Dequeue();
                // A steer that waited here opens its own turn; it counts as sent only when that turn's request goes out
                // (#114 Z7).
                promoted = next.Steer is null ? null : next.Request;
                await ExecuteAsync(NewRun(next.Request, next.Steer), ct);
            }
        }
        finally
        {
            active = false;
            WorkingAim = null;
        }
    }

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
                if (index > 0 && await PreflightAsync(ct) is { } blocker)
                {
                    dropsUnsent = true;
                    Finish(run, blocker, resumable: true);
                    return;
                }
                // Stopped while that check waited: nothing more goes out, even when it said ready (#114 Y5).
                if (stopping || ct.IsCancellationRequested) break;
                Retarget(run, publish: promoted is null);
                WorkingAim = run.Turn.Request.Aim;
                preparing.AddRange(steering);
                var steers = steering.Select(steer => Outgoing(steer.Request)).ToArray();
                steering.Clear();
                run.Steering.AddRange(steers);
                run.OutgoingMarks.AddRange(steers.Select(addition => addition.Aim).OfType<AgentAim>().Where(aim => aim.Kind == AgentAimKind.Mark));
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
                        var marked = await NewMarkImagesAsync(run, ct);
                        if (stopping || ct.IsCancellationRequested) break;
                        raw = await CompleteAsync(async () =>
                        {
                            marked = RecheckMarks(run, marked);
                            var request = await MakeRequestAsync(run, ct);
                            // The request is ready: its steers go out with it now, unless the turn was stopped first (#114 Y5).
                            if (stopping || ct.IsCancellationRequested) throw new OperationCanceledException();
                            // An answer checks the project here, in the same step as the send (#114 R10).
                            if (run.Gate is { } gate)
                            {
                                if (!IsFresh(gate, run.Turn.Id)) throw new RestartException(gate);
                                run.Gate = null;
                            }
                            preparing.Clear();
                            if (promoted is not null)
                            {
                                promoted = null;
                                Save(run.Turn);
                            }
                            return marked.Count > 0 ? request with { Images = marked.Select(picture => picture.Image).ToArray() } : request;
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
                if (reply.Question is { } question && !run.Asked && Mode != AgentMode.Claude)
                {
                    run.Asked = true;
                    Finish(run, new SessionStatus.Waiting(question), resumable: true);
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
                var prior = run.Checked;
                var clip = prior?.ClipId ?? OpenClipId ?? Project.Edits.ActiveClipId ?? Project.Edits.Clips.FirstOrDefault()?.Id;
                var explicitTargets = prior?.Targets ?? [];
                var names = explicitTargets.Concat(TimelineCheck.NamedPlatforms(run.Turn.Request.Text)
                    .Except(explicitTargets, StringComparer.OrdinalIgnoreCase)).ToArray();
                if (prior is null || prior.Value.Project != (Project with { AgentThread = null }) || explicitTargets.Count != names.Length)
                    run.Turn = run.Turn with { Check = null };
                if (run.Turn.Check is null && clip is not null)
                {
                    try
                    {
                        var result = check is null ? HarnessTools.CheckTimeline(Project, clip, names, sharedRoot, projectPath)
                            : JsonNode.Parse(check(Project, clip, names).GetRawText());
                        run.Turn = run.Turn with { Check = ReadCheck(result) };
                    }
                    catch (Exception) when (!ct.IsCancellationRequested) { }
                }
                if (mismatch is not null) AppendCheck(run, $"Claude said it added {mismatch}, but nothing changed there.");
                if (run.Refusal is not null) AppendCheck(run, $"Couldn't make this change: {run.Refusal}");
                if (reply.Learn is not null) RecordLearning(reply.Learn, run.Turn);
                Finish(run, new SessionStatus.Finished());
                return;
            }
            if (stopping || ct.IsCancellationRequested) Finish(run, new SessionStatus.Stopped());
            else Finish(run, new SessionStatus.Budget(stepBudget), resumable: true);
        }
        catch (RestartException restart)
        {
            RestartAnswer(restart.Gate, run.Turn.Id);
        }
        catch (HarnessToolDiscoveryException) when (!stopping && !ct.IsCancellationRequested)
        {
            SetStatus(new SessionStatus.Failed($"{harnessName} couldn't connect to VoxClip's tools. Try again."));
        }
        // An answer that failed before it went out, such as when a run was added after its turn, starts again too: it never
        // waits in the queue as a steer (#114 round 7).
        catch (Exception) when (run.Gate is { } gate && !stopping && !ct.IsCancellationRequested)
        {
            RestartAnswer(gate, run.Turn.Id);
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
            // A stopped turn, or one whose preflight failed, sends none of its waiting steers on (#114 X1).
            // Stopped is read from the outcome too: a connector can report its own cancellation without Stop or a cancelled
            // token (#114 Y4). Stopped, it also drops a promoted steer that never went out and the steers still waiting in the
            // queue, such as one that waited behind an answered question; requests the creator queued stay (#114 Z3, Z7).
            // A failed check between steps drops them too, not only Stop (#114 R12). An answer that starts again goes out as
            // its own turn, with the steers accepted while it was checked (#114 round 7).
            var stopped = stopping || ct.IsCancellationRequested || Status is SessionStatus.Stopped;
            var unsentPromoted = promoted;
            promoted = null;
            if (restarting is not null)
            {
                steering.InsertRange(0, preparing);
                preparing.Clear();
            }
            else if (dropsUnsent || stopped) DropUnsent([.. unsentPromoted is null ? Array.Empty<AgentRequest>() : [unsentPromoted], .. TakeWaitingSteers()]);
            else
            {
                if (unsentPromoted is not null) Notice?.Invoke(NotSentNotice([unsentPromoted.Text]));
                if (preparing.Count + steering.Count > 0)
                    queue = new(preparing.Concat(steering).Select(steer => (steer.Request, false, (Steer?)steer)).Concat(queue));
                preparing.Clear();
                steering.Clear();
            }
        }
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
            var marked = RecheckMarks(run, await NewMarkImagesAsync(run, turnToken));
            var aim = AimContext(run);
            var instruction = prompt.HarnessInstruction(OutgoingTurn(run), History(run.Turn.Id), aim, SteeringJson(run),
                ReviewLevel, Mode == AgentMode.Claude, NotesBlock(run.Turn.Request, aim), Project.StyleKit, LearningsBlock(run.Turn));
            var request = new LlmRequest(LlmFeature.AgentChat, prompt.HarnessSystem, null, instruction, "agent_turn",
                prompt.HarnessSchema, 4096, effort, TimeSpan.FromSeconds(120), null, "agent-chat-session-v1")
                { AgentChatKeyApproved = keyApprovedThreads.Contains(ThreadId), HarnessConnection = host.Connection };
            if (marked.Count > 0) request = request with { Images = marked.Select(picture => picture.Image).ToArray() };
            // The request is ready: its steers go out with it now, unless the turn was stopped first (#114 Y5).
            if (stopping || turnToken.IsCancellationRequested) throw new OperationCanceledException();
            // An answer checks the project here, in the same step as the send (#114 R10).
            if (run.Gate is { } gate)
            {
                if (!IsFresh(gate, run.Turn.Id)) throw new RestartException(gate);
                run.Gate = null;
            }
            preparing.Clear();
            promoted = null;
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
        OnChange?.Invoke();
        try { return await CompleteWithRetriesAsync(build, ct); }
        finally { activeStep = null; OnChange?.Invoke(); }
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
            if (thoughtSummary.Length > 0) { thoughtSummary = ""; OnChange?.Invoke(); }
        }

        void Publish(string text)
        {
            if (thoughtAttempt != attempt || stopping || ct.IsCancellationRequested) return;
            var summary = text.Trim();
            if (summary.Length > 600) summary = summary[..600];
            if (summary.Length == 0 || summary == thoughtSummary) return;
            thoughtSummary = summary;
            OnChange?.Invoke();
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
        if (connector.Id is not (ConnectorId.ClaudeCode or ConnectorId.Codex or ConnectorId.Anthropic or ConnectorId.OpenAI or ConnectorId.Ollama or ConnectorId.LmStudio))
            return new SessionStatus.Unavailable(new ConnectorStatus.Unavailable("This connector isn't available for agent chat."));
        var availability = await connector.GetStatusAsync(ct);
        if (availability is not ConnectorStatus.Ready) return new SessionStatus.Unavailable(availability);
        if (connector.Id is ConnectorId.Ollama or ConnectorId.LmStudio) return null;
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
            SessionStatus.Waiting => run.Turn.Changes.Count == 0 ? AgentTurnState.Running : AgentTurnState.Pending,
            SessionStatus.Failed or SessionStatus.ModelUnavailable => run.Turn.Changes.Count == 0 ? AgentTurnState.Failed : AgentTurnState.Partial,
            _ => AgentTurnState.Stopped
        };
        run.Turn = run.Turn with { State = state, CompletedAt = outcome is SessionStatus.Finished ? now() : null };
        Save(run.Turn);
        if (resumable) suspended = run;
        // Recorded with the status, so whoever it tells sees the paused turn: what the turn parked over (#114 round 7).
        if (outcome is SessionStatus.Waiting question) parked = new(run.Turn.Id, question.Question, ProjectFreshness.Digest(Project, run.Turn.Id));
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
        OnChange?.Invoke();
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
        // A question waiting behind an approval stays parked: after Allow it opens again (#114 R6).
        if (value is not (SessionStatus.Waiting or SessionStatus.ApprovalRequired)) parked = null;
        if (value is SessionStatus.Running) activityEndedAt = null;
        else if (activityStartedAt is not null && activityEndedAt is null) activityEndedAt = now();
        Status = value;
        OnChange?.Invoke();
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
        OnChange?.Invoke();
    }

    private static string? ClipTarget(JsonObject arguments) =>
        arguments["clipId"] is JsonValue clip && clip.TryGetValue<string>(out var id) ? id : null;

    private void FinishActivityStep()
    {
        if (activeStep is not { } step) return;
        finishedSteps = finishedSteps.Add(new(step, now()));
        activeStep = null;
        OnChange?.Invoke();
    }

    private static void AppendCheck(Run run, string line) => run.Turn = run.Turn with { Check = new(false, [.. run.Turn.Check?.Lines ?? [], line]) };

    private void Retarget(Run run, bool publish = true)
    {
        if (steering.LastOrDefault(steer => steer.Request.Aim is not null) is not { Request.Aim: { } requested } steered) return;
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
    /// meanwhile goes as the clip aim, with no image or coordinates, and the composer says so.</summary>
    private AgentRequest Outgoing(AgentRequest request)
    {
        if (request.Aim is not { Kind: AgentAimKind.Mark } aim) return request;
        var sendable = Sendable(aim);
        if (sendable.Kind != AgentAimKind.Mark) MarkCut?.Invoke();
        return request with { Aim = sendable };
    }

    private JsonNode AimContext(Run run) =>
        run.Range?.Context ?? AgentAimContext.Build(run.Turn.Request.Aim ?? AgentAim.Clip(OpenClipId), Project);

    private static JsonArray SteeringJson(Run run) =>
        new(run.Steering.Select(addition => JsonSerializer.SerializeToNode(addition, Wire.AgentRequest)).ToArray());

    /// <summary>Every request checks the run's marks again as it goes out, retries included: the turn's own, each steer's and
    /// each picture's. A mark whose frame was cut since goes as its clip aim, with no picture or coordinates, and the composer
    /// says so (ADR-R48).</summary>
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

    public AgentReviewLevel ReviewLevel { get; set; } = AgentReviewLevel.Balanced;

    /// <summary>Each marked picture travels with the message that carried the mark: the first message or a steer, at any step,
    /// in order, at most <see cref="MaxMarkPictures"/> per request. Each picture goes once per run. Without an image, the step's prompt
    /// still carries the mark's time and coordinates; marks past the cap go that way and the composer says so.</summary>
    private async Task<IReadOnlyList<(AgentAim Aim, LlmImage Image)>> NewMarkImagesAsync(Run run, CancellationToken ct)
    {
        var marks = new List<AgentAim>();
        foreach (var aim in run.OutgoingMarks)
            if (!run.SentMarks.Any(aim.IsSameMark) && !marks.Any(aim.IsSameMark)) marks.Add(aim);
        run.OutgoingMarks.Clear();
        if (marks.Count == 0) return [];
        var images = new List<(AgentAim Aim, LlmImage Image)>();
        foreach (var aim in marks.Take(MaxMarkPictures))
            if (Sendable(aim).Kind == AgentAimKind.Mark && await MarkImageAsync(aim, ct) is { } image) images.Add((aim, image));
        // Only a mark whose picture goes out counts as sent: one past the cap sends its picture when it is steered again.
        run.SentMarks.AddRange(images.Select(picture => picture.Aim));
        if (marks.Count > MaxMarkPictures) PicturesCapped?.Invoke();
        return images;
    }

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

    /// <summary>The turn as its request goes out. An answer that started again after the project changed carries the question
    /// it answers; the transcript keeps the answer alone (#114 round 6).</summary>
    private static AgentTurn OutgoingTurn(Run run) => run.Question is { } question
        ? run.Turn with { Request = run.Turn.Request with { Text = RestartMessage(question, run.Turn.Request.Text) } }
        : run.Turn;

    private async Task<LlmRequest> MakeRequestAsync(Run run, CancellationToken ct)
    {
        var outgoing = OutgoingTurn(run).Request;
        var message = outgoing with { StyleKit = outgoing.StyleKit ?? Project.StyleKit };
        var digest = await DigestAsync(ct);
        var aim = AimContext(run);
        var instruction = prompt.Instruction(digest, History(run.Turn.Id), message,
            aim, run.Results, SteeringJson(run), run.Feedback, ReviewLevel, Mode == AgentMode.Claude, NotesBlock(run.Turn.Request, aim),
            LearningsBlock(run.Turn));
        return new(LlmFeature.AgentChat, prompt.System, null, instruction, prompt.SchemaName, prompt.Schema, 4096,
            effort, TimeSpan.FromSeconds(120), null, "agent-chat-v3") { Images = run.Images, AgentChatKeyApproved = keyApprovedThreads.Contains(ThreadId) };
    }
}
