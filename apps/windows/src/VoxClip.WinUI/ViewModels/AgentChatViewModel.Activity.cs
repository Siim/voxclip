using System.Globalization;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.LLM;

namespace VoxClip.App.ViewModels;

internal sealed record AgentWorkingHeader(string? Title, string? SpokenLabel, string? Step, string? Thought, string? AgentCount,
    IReadOnlyList<AgentWorkerRow> Workers, bool Animates);

internal sealed record AgentWorkerRow(string Id, string Label, string State, string Elapsed, string SpokenLabel, string Announcement);

internal sealed record AgentWorkingTurnRow(string Id, string ScopeLabel, string Label, bool Stopping);

internal sealed record AgentQueuedBubble(string Id, string Text, string ScopeLabel, string StatusLabel, string? StatusDetail,
    string WorkingRowLabel, string? SkillName, string? StyleKitName);

internal sealed partial class AgentChatViewModel
{
    internal IReadOnlySet<string> ActiveWorkerClipIds
    {
        get
        {
            var snapshot = Activity;
            var ids = snapshot.Workers.Where(worker => worker.EndedAt is null).Select(worker => worker.Id).ToHashSet(StringComparer.Ordinal);
            foreach (var run in snapshot.RunningTurns)
                if (run.Scope.TargetClipId is { } clipId) ids.Add(clipId);
            return ids;
        }
    }

    internal string ScopeLabel(AgentChatScope scope)
    {
        if (scope is AgentChatScope.Clip clip)
        {
            var clips = project().Edits.Clips;
            for (var index = 0; index < clips.Count; index++)
                if (clips[index].Id == clip.ClipId) return $"Clip {index + 1}";
            return "Clip";
        }
        return "All";
    }

    internal IReadOnlyList<AgentWorkingTurnRow> WorkingRows => Activity.RunningTurns.Select(run =>
    {
        var label = run.ActiveStep is { } step ? StepLabelFor(step) :
            !string.IsNullOrWhiteSpace(run.ThoughtSummary) ? run.ThoughtSummary :
            !string.IsNullOrWhiteSpace(run.Progress) ? run.Progress : "Working…";
        return new AgentWorkingTurnRow(run.Id, ScopeLabel(run.Scope), label, run.Stopping);
    }).ToArray();

    internal IReadOnlyList<AgentQueuedBubble> QueuedBubbles => session is null
        ? (project().AgentThread?.Turns ?? [])
            .Where(turn => turn.State == AgentTurnState.Queued)
            .Select(turn =>
            {
                var scope = AgentChatScope.Resolve(turn.Request, project(), project().Edits.ActiveClipId);
                var scopeLabel = ScopeLabel(scope);
                return new AgentQueuedBubble(turn.Id, turn.Request.Text, scopeLabel, "Queued", null,
                    $"Queued · {scopeLabel}", turn.Request.Skill?.Name, turn.Request.StyleKit?.MentionName());
            }).ToArray()
        : Activity.QueuedTurns.Select(item =>
        {
            var scopeLabel = ScopeLabel(item.Scope);
            var (statusLabel, detail, workingPrefix) = item.Placement switch
            {
                AgentChatScheduler.QueuePlacement.UpNext => ("Up next", (string?)null, "Queued"),
                AgentChatScheduler.QueuePlacement.Queued => ("Queued", (string?)null, "Queued"),
                AgentChatScheduler.QueuePlacement.WaitingForCap wait => (
                    "Waiting for cap",
                    $"Needs {Dollars(item.SpendQuoteUsd)} · {Dollars(wait.RemainingUsd)} left of {Dollars(wait.CapUsd)} cap",
                    "Waiting for cap"),
                _ => ("Queued", (string?)null, "Queued"),
            };
            return new AgentQueuedBubble(item.Id, item.Request.Text, scopeLabel, statusLabel, detail,
                $"{workingPrefix} · {scopeLabel}", item.Request.Skill?.Name, item.Request.StyleKit?.MentionName());
        }).ToArray();

    internal IReadOnlyList<AgentChatActivity.PausedQuestion> OpenQuestions => Activity.PausedQuestions;

    internal AgentWorkingHeader? WorkingHeader(DateTimeOffset time, bool reduceMotion)
    {
        if (!chatVisible) return null;
        var snapshot = Activity;
        var parallel = snapshot.Workers.Any(worker => worker.EndedAt is null);
        var running = parallel || IsRunning || snapshot.RunningTurns.Count > 0;
        var workers = snapshot.Workers.Where(worker => worker.EndedAt is null || workerActivityTurnId == snapshot.TurnId)
            .Select(worker => WorkerRow(worker, time)).ToArray();
        if (!running && workers.Length == 0 && QueuedBubbles.Count == 0) return null;
        var elapsed = Seconds(IsRunning && snapshot.StartedAt is not null ? ElapsedTime(time) :
            time - (parallel ? snapshot.Workers.Min(worker => worker.StartedAt) : time));
        var thought = snapshot.ThoughtSummary.Trim();
        return new(running ? $"Working · {TimerLabel(elapsed)}" : null, running ? $"Working, {SpokenTime(elapsed)}" : null, CurrentStepLabel,
            thought.Length == 0 ? null : thought, workers.Length == 0 ? null : $"{workers.Length} {(workers.Length == 1 ? "agent" : "agents")} in this turn",
            workers, running && !reduceMotion);
    }

    private static AgentWorkerRow WorkerRow(AgentChatActivity.Worker worker, DateTimeOffset time)
    {
        var elapsed = Seconds((worker.EndedAt ?? time) - worker.StartedAt);
        var label = WorkerLabel(worker);
        var status = worker.State switch
        {
            AgentChatActivity.WorkerState.Planning => "Planning",
            AgentChatActivity.WorkerState.Checking => "Checking",
            AgentChatActivity.WorkerState.Applying => "Applying",
            AgentChatActivity.WorkerState.Done => "Done",
            AgentChatActivity.WorkerState.Failed => "Failed",
            _ => "Waiting for Claude (rate limited)",
        };
        var announcement = $"{label}, {status}";
        if (worker.State == AgentChatActivity.WorkerState.WaitingForRateLimit && worker.RetryAt is { } retryAt)
        {
            var retry = (long)Math.Max(0, Math.Ceiling((retryAt - time).TotalSeconds));
            return new(worker.Id, label, $"{status} · retry in {TimerLabel(retry)}", TimerLabel(elapsed),
                $"{announcement}, retry in {SpokenTime(retry)}, {SpokenTime(elapsed)}", announcement);
        }
        return new(worker.Id, label, status, TimerLabel(elapsed), $"{announcement}, {SpokenTime(elapsed)}", announcement);
    }

    private static string StepCount(int count) => $"{count} {(count == 1 ? "step" : "steps")}";
    private static string StepSummary(int count, long seconds) => $"{StepCount(count)} · {TimerLabel(seconds)}";
    private static long Seconds(TimeSpan elapsed) => (long)Math.Max(0, elapsed.TotalSeconds);
    private static string TimerLabel(long seconds) => string.Create(CultureInfo.InvariantCulture, $"{seconds / 60}:{seconds % 60:00}");
    private static string SpokenTime(long seconds)
    {
        var minutes = seconds / 60;
        var remainder = seconds % 60;
        var secondsLabel = $"{remainder} {(remainder == 1 ? "second" : "seconds")}";
        if (minutes == 0) return secondsLabel;
        var minutesLabel = $"{minutes} {(minutes == 1 ? "minute" : "minutes")}";
        return remainder == 0 ? minutesLabel : $"{minutesLabel}, {secondsLabel}";
    }
}
