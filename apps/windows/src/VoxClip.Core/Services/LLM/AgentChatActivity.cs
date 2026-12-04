#pragma warning disable CS1591
using VoxClip.Core.Services.Project;

namespace VoxClip.Core.Services.LLM;

public sealed record AgentChatActivity(
    AgentChatSession.SessionStatus State, string? TurnId, DateTimeOffset? StartedAt, DateTimeOffset? EndedAt,
    AgentChatActivity.Step? ActiveStep, IReadOnlyList<AgentChatActivity.FinishedStep> FinishedSteps,
    IReadOnlyList<AgentChatActivity.Worker> Workers)
{
    public string ThoughtSummary => string.Empty;

    public sealed record Step(int Ordinal, HarnessTool? Kind, string LabelKey, string? TargetClipId, DateTimeOffset StartedAt);
    public sealed record FinishedStep(Step Step, DateTimeOffset EndedAt);

    public enum WorkerState { Planning, WaitingForRateLimit, Checking, Done, Failed }
    public sealed record Worker(string Id, int ClipNumber, WorkerState State, DateTimeOffset StartedAt,
        DateTimeOffset? EndedAt = null, DateTimeOffset? RetryAt = null);
}

public sealed class AgentChatWorkers
{
    private readonly object gate = new();
    private Guid? seriesId;
    private string[] clipIds = [];
    private readonly SortedDictionary<int, AgentChatActivity.Worker> workers = [];

    public IReadOnlyList<AgentChatActivity.Worker> Snapshot
    {
        get { lock (gate) return Array.AsReadOnly(workers.Values.ToArray()); }
    }

    public Guid Begin(IEnumerable<string> clips)
    {
        lock (gate)
        {
            clipIds = clips.ToArray();
            workers.Clear();
            var id = Guid.NewGuid();
            seriesId = id;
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
            ClipAutopilotProgress.Ready item => (item.Clip, AgentChatActivity.WorkerState.Done, null),
            ClipAutopilotProgress.Planned item => (item.Clip, AgentChatActivity.WorkerState.Done, null),
            ClipAutopilotProgress.Failed item => (item.Clip, AgentChatActivity.WorkerState.Failed, null),
            _ => (-1, AgentChatActivity.WorkerState.Planning, null),
        };
        lock (gate)
        {
            var (clip, state, retryAt) = update;
            if (seriesId != id || clip < 0 || clip >= clipIds.Length) return;
            var previous = workers.GetValueOrDefault(clip);
            if (previous?.EndedAt is not null) return;
            var ended = state is AgentChatActivity.WorkerState.Done or AgentChatActivity.WorkerState.Failed;
            workers[clip] = new(clipIds[clip], clip + 1, state, previous?.StartedAt ?? time, ended ? time : null, retryAt);
        }
    }

    public void Finish(Guid id, DateTimeOffset? at = null)
    {
        lock (gate)
        {
            if (seriesId != id) return;
            seriesId = null;
            var time = at ?? DateTimeOffset.UtcNow;
            foreach (var clip in workers.Keys.ToArray())
            {
                var worker = workers[clip];
                if (worker.EndedAt is null)
                    workers[clip] = worker with { State = AgentChatActivity.WorkerState.Failed, EndedAt = time, RetryAt = null };
            }
        }
    }
}
