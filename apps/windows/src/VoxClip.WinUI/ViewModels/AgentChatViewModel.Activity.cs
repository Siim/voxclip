using System.Globalization;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.LLM;

namespace VoxClip.App.ViewModels;

internal sealed record AgentWorkingHeader(string? Title, string? SpokenLabel, string? Step, string? Thought, string? AgentCount,
    IReadOnlyList<AgentWorkerRow> Workers, bool Animates);

internal sealed record AgentWorkerRow(string Id, string Label, string State, string Elapsed, string SpokenLabel, string Announcement);

internal sealed record AgentWorkingTurnRow(string Id, string ScopeLabel, string Label, bool Stopping);

internal sealed record AgentQueuedBubble(string Id, string Text, string ScopeLabel, string StatusLabel,
    string WorkingRowLabel, string? SkillName, string? StyleKitName);

internal sealed record AgentQuestionPresentation(string ScopeLabel, string HeaderText, string SpokenHeader,
    IReadOnlyList<(string Label, string SpokenName, string Answer)> Answers);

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

    internal int? ClipNumber(string? clipId)
    {
        if (string.IsNullOrEmpty(clipId)) return null;
        if (WorkspaceEditor is { } editor && editor.Clips.FirstOrDefault(row => row.Id == clipId) is { } tab)
            return tab.Number;
        var current = project();
        var words = ClockForProject().Words;
        var wordIndex = new Dictionary<string, int>(words.Count, StringComparer.Ordinal);
        for (var i = 0; i < words.Count; i++) wordIndex.TryAdd(words[i].Id, i);
        int WordPos(string id) => wordIndex.TryGetValue(id, out var pos) ? pos : -1;
        static bool Suggested(ClipRange clip) => clip.Origin == ClipOrigin.Ai && !clip.Selected;
        var ranges = current.Edits.Clips
            .Select((clip, order) => (Clip: clip, First: WordPos(clip.StartWordId), Last: WordPos(clip.EndWordId), Order: order))
            .Where(range => range.First >= 0 && range.Last >= range.First)
            .ToArray();
        var ordered = ranges.Where(range => !Suggested(range.Clip)).OrderBy(range => range.First).ThenBy(range => range.Order)
            .Concat(ranges.Where(range => Suggested(range.Clip)).OrderBy(range => range.First).ThenBy(range => range.Order));
        var number = 0;
        foreach (var range in ordered)
        {
            number++;
            if (range.Clip.Id == clipId) return number;
        }
        return null;
    }

    internal string ScopeLabel(AgentChatScope scope)
    {
        if (scope is AgentChatScope.Clip clip)
            return ClipNumber(clip.ClipId) is { } number ? $"Clip {number}" : "Clip";
        return "All";
    }

    // Where a scope sits in the clip tabs: whole-project work first, then Clip 1, Clip 2…; a clip without a tab last.
    internal int ClipTabRank(AgentChatScope scope) =>
        scope is AgentChatScope.Clip clip ? ClipNumber(clip.ClipId) ?? int.MaxValue : 0;

    // Rows in clip tab order, keeping their given order (start time or queue order) within a clip: OrderBy is stable.
    // This sorts the presentation only; scheduler admission and queue placement keep their own order.
    internal IEnumerable<T> InClipTabOrder<T>(IEnumerable<T> rows, Func<T, AgentChatScope> scope) =>
        rows.OrderBy(row => ClipTabRank(scope(row)));

    internal IReadOnlyList<AgentWorkingTurnRow> WorkingRows => InClipTabOrder(Activity.RunningTurns.OrderBy(run => run.StartedAt), run => run.Scope).Select(run =>
    {
        var label = run.ActiveStep is { } step ? StepLabelFor(step) :
            !string.IsNullOrWhiteSpace(run.ThoughtSummary) ? run.ThoughtSummary :
            !string.IsNullOrWhiteSpace(run.Progress) ? run.Progress : "Working…";
        return new AgentWorkingTurnRow(run.Id, ScopeLabel(run.Scope), label, run.Stopping);
    }).ToArray();

    internal IReadOnlyList<AgentQueuedBubble> QueuedBubbles => session is null
        ? (project().AgentThread?.Turns ?? [])
            .Where(turn => turn.State == AgentTurnState.Queued)
            .Select(turn => (turn, scope: AgentChatScope.Resolve(turn.Request, project(), project().Edits.ActiveClipId)))
            .OrderBy(item => ClipTabRank(item.scope))
            .Select(item =>
            {
                var (turn, scope) = item;
                var scopeLabel = ScopeLabel(scope);
                return new AgentQueuedBubble(turn.Id, turn.Request.Text, scopeLabel, "Queued",
                    $"Queued · {scopeLabel}", turn.Request.Skill?.Name, turn.Request.StyleKit?.MentionName());
            }).ToArray()
        : InClipTabOrder(Activity.QueuedTurns, item => item.Scope).Select(item =>
        {
            var scopeLabel = ScopeLabel(item.Scope);
            var statusLabel = item.Placement is AgentChatScheduler.QueuePlacement.UpNext ? "Up next" : "Queued";
            return new AgentQueuedBubble(item.Id, item.Request.Text, scopeLabel, statusLabel,
                $"Queued · {scopeLabel}", item.Request.Skill?.Name, item.Request.StyleKit?.MentionName());
        }).ToArray();

    /// <summary>After Not Now the queue still waits for the thread's spending approval: its header reads "Waiting for API
    /// approval" and offers Allow (#112).</summary>
    internal bool QueueWaitsForApproval => Approval is null && NeededApproval is not null && QueuedBubbles.Count > 0;

    /// <summary>After a connector switch, the saved queue's header waits for the creator to run it on the new connector
    /// (#112).</summary>
    internal string? QueueRebindHeader =>
        queueRebindConnector is { } name && NeedsResumeQueued && QueuedBubbles.Count > 0 ? $"Waiting for you to run these on {name}" : null;

    /// <summary>The header's one action, which runs the saved queue on the new connector.</summary>
    internal string? QueueRebindAction => QueueRebindHeader is null ? null : $"Run on {queueRebindConnector}";

    internal IReadOnlyList<AgentChatActivity.PausedQuestion> OpenQuestions => InClipTabOrder(Activity.PausedQuestions, paused => paused.Scope).ToArray();

    internal static AgentQuestionPresentation PresentQuestion(AgentChatSession.Question question, bool inbox, string? scopeLabel)
    {
        var scope = string.IsNullOrWhiteSpace(scopeLabel) ? "All" : scopeLabel;
        var header = inbox ? $"{scope} · {question.Text} · Needs your answer" : $"{scope} · {question.Text}";
        var spokenHeader = inbox ? $"{scope}, {question.Text}, Needs your answer" : $"{scope}, {question.Text}";
        var answers = question.Answers.Select((answer, index) =>
        {
            var letter = (char)('A' + index);
            return ($"{letter} · {answer}", $"{scope}, {letter}, {answer}", answer);
        }).ToArray();
        return new(scope, header, spokenHeader, answers);
    }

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

    private AgentWorkerRow WorkerRow(AgentChatActivity.Worker worker, DateTimeOffset time)
    {
        var elapsed = Seconds((worker.EndedAt ?? time) - worker.StartedAt);
        var label = $"Clip {ClipNumber(worker.Id) ?? worker.ClipNumber}";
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
