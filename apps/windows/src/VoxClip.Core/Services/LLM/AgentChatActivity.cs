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
