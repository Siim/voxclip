using VoxClip.Core.Domain.Editing;

namespace VoxClip.App.ViewModels;

/// <summary>The page's chat steps (#112): a send, Run on, Continue, Try Again or a card answer. One step at a time holds the
/// chat's lease; a send or Run on while one runs joins it, as the chat's own dispatch does, so neither is dropped.</summary>
internal sealed partial class AgentChatViewModel
{
    /// <summary>Whether a chat step holds the lease now. The page's answer path sets it while its answer holds the lease.</summary>
    internal bool StepRunning { get; set; }

    /// <summary>The composer's send: it joins a running step, otherwise it runs as a step that takes the lease through the chat
    /// (#112).</summary>
    internal Task SendStepAsync(AgentRequest request, bool steer, CancellationToken ct, bool startsNewTurn = false,
        Action? onAccepted = null, Action? settled = null) =>
        StepRunning ? SendAsync(request, steer, ct, startsNewTurn, onAccepted)
            : RunStepAsync((chat, token) => chat.SendAsync(request, steer, token, startsNewTurn, onAccepted), ct, settled,
                chat => chat.TryBeginSend(request));

    /// <summary>Run on, the queue header's button (#112). While stopped work still unwinds in the step that holds the lease, the
    /// release reaches the session there, so neither that step nor the chat's dispatch swallows it.</summary>
    internal Task RunQueueStepAsync(string? binding, CancellationToken ct, Action? settled = null) =>
        StepRunning ? ResumeQueuedAsync(binding, ct) : RunStepAsync((chat, token) => chat.ResumeQueuedAsync(binding, token), ct, settled);

    /// <summary>One chat step under the chat's lease (#112). <paramref name="begin"/> takes the lease for a send, which hands the
    /// request back when another AI job holds it; otherwise the step takes it here or says why it can't. Nothing starts while
    /// another step runs. A failure reaches the caller after the lease is given back and <paramref name="settled"/> ran.</summary>
    internal async Task RunStepAsync(Func<AgentChatViewModel, CancellationToken, Task> action, CancellationToken ct,
        Action? settled = null, Func<AgentChatViewModel, bool>? begin = null)
    {
        if (StepRunning) return;
        if (begin is not null ? !begin(this) : !BeginChatLeaseUse())
        {
            if (begin is null) SetNotice(LeaseBusyReason);
            return;
        }
        StepRunning = true;
        try
        {
            await action(this, ct);
        }
        finally
        {
            StepRunning = false;
            EndChatLeaseUse();
            settled?.Invoke();
        }
    }
}
