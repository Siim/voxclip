namespace VoxClip.App.ViewModels;

/// <summary>A leave refused before it starts so project work can finish or Rewrite can keep its paid takes.</summary>
internal sealed class ProjectLeaveHeldException(string reason) : InvalidOperationException(reason)
{
    internal const string Copy = "Rewrite has paid takes you haven't used. Use or discard them in Rewrite, then leave this project. They are kept.";
    internal const string InFlightCopy = "Finish the current Rewrite before leaving this project. Your edits are still here.";
    internal const string BusyCopy = "Finish or cancel the current task before leaving this project. Your edits are still here.";
}

/// <summary>Holds the UI-thread project value still while a saved editor is being replaced.</summary>
internal sealed class ProjectLeaveBoundary(EditorViewModel model)
{
    public bool IsLeaving { get; private set; }

    /// <summary>Whether the open Rewrite holds paid takes not used or discarded yet. Leaving disposes that Rewrite and retires its
    /// paid windows (<c>RewriteSession.EditorPropertyChanged</c>), even when the save then fails, so a leave never starts over them:
    /// <see cref="BeginAsync"/> throws <see cref="ProjectLeaveHeldException"/> first.</summary>
    internal Func<bool>? HoldsPaidWork { get; set; }
    internal bool IsHeldByPaidTakes => model.HasPaidRewriteTakes || HoldsPaidWork?.Invoke() == true;
    internal bool HasBusyWork => model.Busy || model.LlmRuns.IsBusy || model.HasRewriteWorkInFlight ||
        model.HasProjectWorkInFlight || model.ClaudeExporting;

    /// <summary>Leaves once nothing holds the project. <paramref name="finish"/> runs after those checks and before edits
    /// lock, for work the save must hold, such as stopping a turn paused on a question (#114 R5).</summary>
    public async Task BeginAsync(Func<Task> save, Action? finish = null)
    {
        if (IsLeaving) throw new InvalidOperationException("Project transition is already active.");
        if (model.HasRewriteWorkInFlight) throw new ProjectLeaveHeldException(ProjectLeaveHeldException.InFlightCopy);
        if (IsHeldByPaidTakes) throw new ProjectLeaveHeldException(ProjectLeaveHeldException.Copy);
        if (HasBusyWork) throw new ProjectLeaveHeldException(ProjectLeaveHeldException.BusyCopy);
        finish?.Invoke();
        IsLeaving = true;
        model.BeginLeaving();
        try { await save(); }
        catch
        {
            Resume();
            throw;
        }
    }

    public void Resume()
    {
        if (!IsLeaving) return;
        IsLeaving = false;
        model.ResumeEditing();
    }
}
