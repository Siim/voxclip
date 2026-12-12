#pragma warning disable CS1591
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.Project;

namespace VoxClip.Core.Services.LLM;

public sealed record AgentChatActivity(
    AgentChatSession.SessionStatus State, string? TurnId, DateTimeOffset? StartedAt, DateTimeOffset? EndedAt,
    AgentChatActivity.Step? ActiveStep, IReadOnlyList<AgentChatActivity.FinishedStep> FinishedSteps,
    IReadOnlyList<AgentChatActivity.Worker> Workers)
{
    public string ThoughtSummary { get; init; } = string.Empty;
    public IReadOnlyList<RunningTurn> RunningTurns { get; init; } = [];
    public IReadOnlyList<QueuedTurn> QueuedTurns { get; init; } = [];
    public IReadOnlyList<PausedQuestion> PausedQuestions { get; init; } = [];
    // Requests Stop all cancels: the running turns and those still checking their connector (spec/agent-chat-activity.md).
    public int StoppableRequestCount { get; init; }
    /// <summary>The inline spending-approval banner (#112): the thread is unapproved, a check found metered billing, at least
    /// one request waits for approval, and the creator hasn't chosen Not Now.</summary>
    public AgentChatApproval? ApprovalBanner { get; init; }
    /// <summary>The approval the thread needs while requests wait for it, banner shown or not; each waiting row's Allow
    /// answers it.</summary>
    public AgentChatApproval? NeededApproval { get; init; }

    public sealed record Step(int Ordinal, HarnessTool? Kind, string LabelKey, string? TargetClipId, DateTimeOffset StartedAt);
    public sealed record FinishedStep(Step Step, DateTimeOffset EndedAt);

    public enum WorkerState { Planning, WaitingForRateLimit, Checking, Applying, Done, Failed }
    public sealed record Worker(string Id, int ClipNumber, WorkerState State, DateTimeOffset StartedAt,
        DateTimeOffset? EndedAt = null, DateTimeOffset? RetryAt = null);

    public sealed record RunningTurn(
        string Id, string RequestId, AgentChatScope Scope, string RequestText, string Progress, int Step,
        DateTimeOffset StartedAt, Step? ActiveStep, IReadOnlyList<FinishedStep> FinishedSteps,
        string ThoughtSummary, bool Stopping);

    /// <summary>Why a waiting request can't start while the thread needs spending approval (#112): the banner is open, or
    /// the creator chose Not Now and the row offers its own Allow.</summary>
    public enum ApprovalWait { Waiting, NotNow }

    public sealed record QueuedTurn(
        string Id, AgentRequest Request, AgentChatScope Scope, AgentChatScheduler.QueuePlacement Placement,
        ApprovalWait? Approval = null);

    /// <summary><paramref name="DraftAnswer"/> is the answer the creator gave, back in the question after its check failed or
    /// was cancelled.</summary>
    public sealed record PausedQuestion(
        string TurnId, string RequestId, AgentChatScope Scope, AgentChatSession.Question Question, AgentRequest? DraftAnswer = null);
}

public sealed class AgentChatWorkers
{
    private readonly object gate = new();
    private Guid? seriesId;
    private string[] clipIds = [];
    private readonly SortedDictionary<int, AgentChatActivity.Worker> workers = [];
    private Action<IReadOnlyList<AgentChatActivity.Worker>>? enqueueSnapshot;

    public IReadOnlyList<AgentChatActivity.Worker> Snapshot
    {
        get { lock (gate) return Capture(); }
    }

    private IReadOnlyList<AgentChatActivity.Worker> Capture() => Array.AsReadOnly(workers.Values.ToArray());

    public Guid Begin(IEnumerable<string> clips, Action<IReadOnlyList<AgentChatActivity.Worker>>? enqueueSnapshot = null)
    {
        lock (gate)
        {
            clipIds = clips.ToArray();
            workers.Clear();
            var id = Guid.NewGuid();
            seriesId = id;
            this.enqueueSnapshot = enqueueSnapshot;
            this.enqueueSnapshot?.Invoke([]);
            return id;
        }
    }

    public void Report(ClipAutopilotProgress progress, Guid id, DateTimeOffset? at = null)
    {
        var time = at ?? DateTimeOffset.UtcNow;
        (int Clip, AgentChatActivity.WorkerState State, DateTimeOffset? RetryAt) update = progress switch
        {
            ClipAutopilotProgress.Planning item => (item.Clip, AgentChatActivity.WorkerState.Planning, null),
            ClipAutopilotProgress.WaitingForRateLimit item => (item.Clip, AgentChatActivity.WorkerState.WaitingForRateLimit, time.AddSeconds(item.RetryInSeconds)),
            ClipAutopilotProgress.Checking item => (item.Clip, AgentChatActivity.WorkerState.Checking, null),
            ClipAutopilotProgress.Ready item => (item.Clip, AgentChatActivity.WorkerState.Applying, null),
            ClipAutopilotProgress.Planned item => (item.Clip, AgentChatActivity.WorkerState.Applying, null),
            ClipAutopilotProgress.Failed item => (item.Clip, AgentChatActivity.WorkerState.Failed, null),
            _ => (-1, AgentChatActivity.WorkerState.Planning, null),
        };
        var (clip, state, retryAt) = update;
        UpdateWorker(clip, state, retryAt, id, time);
    }

    public void FinishApplying(int clip, bool succeeded, Guid id, DateTimeOffset? at = null) =>
        UpdateWorker(clip, succeeded ? AgentChatActivity.WorkerState.Done : AgentChatActivity.WorkerState.Failed, null, id, at ?? DateTimeOffset.UtcNow);

    private void UpdateWorker(int clip, AgentChatActivity.WorkerState state, DateTimeOffset? retryAt, Guid id, DateTimeOffset time)
    {
        lock (gate)
        {
            if (seriesId != id || clip < 0 || clip >= clipIds.Length) return;
            var previous = workers.GetValueOrDefault(clip);
            if (previous?.EndedAt is not null) return;
            var ended = state is AgentChatActivity.WorkerState.Done or AgentChatActivity.WorkerState.Failed;
            var next = new AgentChatActivity.Worker(clipIds[clip], clip + 1, state, previous?.StartedAt ?? time, ended ? time : null, retryAt);
            if (next == previous) return;
            workers[clip] = next;
            enqueueSnapshot?.Invoke(Capture());
        }
    }

    public void Finish(Guid id, DateTimeOffset? at = null)
    {
        lock (gate)
        {
            if (seriesId != id) return;
            seriesId = null;
            var time = at ?? DateTimeOffset.UtcNow;
            var unfinished = workers.Where(entry => entry.Value.EndedAt is null).Select(entry => entry.Key).ToArray();
            foreach (var clip in unfinished)
            {
                var worker = workers[clip];
                workers[clip] = worker with { State = AgentChatActivity.WorkerState.Failed, EndedAt = time, RetryAt = null };
            }
            if (unfinished.Length > 0) enqueueSnapshot?.Invoke(Capture());
            enqueueSnapshot = null;
        }
    }
}
