using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

internal sealed record AgentSkillDraftRow(string? Reason, decimal? Price, string? PriceReason, bool Busy, string? Error, string? Allow = null);

/// <summary>What a priced action can do with the binding it really sends to (#112): exactly one of these.</summary>
internal abstract record PricedBinding
{
    /// <summary>Free to send, or already allowed in this thread: the price can be shown.</summary>
    internal sealed record Ready(AgentChatBinding Binding) : PricedBinding;
    /// <summary>Key-billed and not yet allowed: the action's own row offers Allow for this exact binding first.</summary>
    internal sealed record NeedsApproval(AgentChatBinding Binding) : PricedBinding;
    /// <summary>The connector or its sign-in can't be used now; the reason names it and what to do.</summary>
    internal sealed record Unavailable(string Reason) : PricedBinding;
}

internal sealed partial class AgentChatViewModel
{
    private string? skillDraftTurn;
    private string? skillDraftError;
    private bool skillDraftBusy;
    private AgentSkillDraft.Prepared? skillDraftQuote;
    private readonly Dictionary<ConnectorId, bool?> cliUsesApiKey = [];

    internal Func<AgentTurn, CancellationToken, Task<AgentSkillDraft.Prepared>>? PrepareSkill { get; set; }
    internal Action<string>? OpenSkill { get; set; }

    private string? SkillReason => PrepareSkill is null || OpenSkill is null ? "The skill library is unavailable." :
        IsRunning ? "Wait until the running turn finishes." : skillDraftBusy ? "VoxClip is drafting a skill." :
        skillDraftQuote is not null ? "Answer the skill price first." : null;

    private string? SkillPriceReason => IsRunning ? "Wait until the running turn finishes." :
        skillDraftQuote is { } prepared && !KeyApproved(prepared.Binding) ? AgentSkillDraft.KeyApprovalReason :
        skillDraftQuote?.MaximumUsd is { } amount && cap()?.Remaining >= amount ? null : "This request would exceed the video's cap.";

    private AgentSkillDraftRow? SkillDraftRow(AgentTurn turn)
    {
        if (turn.Kind != AgentTurnKind.Agent) return null;
        var reason = SkillReasonFor(turn);
        // The draft's own binding asks first, on its row (#112); Save as skill then shows the price.
        var allow = PricedBindingFor(turn.Connector, turn.Model) is PricedBinding.NeedsApproval ? PricedLabel(turn.Connector, turn.Model) : null;
        return turn.Id == skillDraftTurn
            ? new(reason, skillDraftQuote?.MaximumUsd, SkillPriceReason, skillDraftBusy, skillDraftError, allow)
            : new(reason, null, null, false, null, allow);
    }

    private string? SkillReasonFor(AgentTurn turn)
    {
        if (!AgentSkillDraft.CanDraft(turn)) return "Only finished turns can be saved as a skill.";
        if (!Enum.TryParse<ConnectorId>(turn.Connector.Replace("-", ""), true, out var connector))
            return "The connector that ran this turn is unavailable.";
        return PricedBindingFor(turn.Connector, turn.Model) switch
        {
            PricedBinding.NeedsApproval => AgentSkillDraft.KeyApprovalReason,
            PricedBinding.Unavailable unavailable => unavailable.Reason,
            _ => SkillReason,
        };
    }

    internal async Task PrepareSkillAsync(AgentTurn turn, CancellationToken cancellationToken)
    {
        if (SkillReasonFor(turn) is not null || PrepareSkill is not { } prepare) return;
        skillDraftTurn = turn.Id;
        skillDraftError = null;
        await RunSkillDraftAsync(async () =>
        {
            var prepared = await prepare(turn, cancellationToken);
            cancellationToken.ThrowIfCancellationRequested();
            if (prepared.MaximumUsd is not null)
            {
                if (!KeyApproved(prepared.Binding)) throw new SkillEditorStore.EditException(AgentSkillDraft.KeyApprovalReason);
                skillDraftQuote = prepared;
            }
            else await OpenDraftAsync(prepared, false, cancellationToken);
        }, cancellationToken);
    }

    internal async Task ConfirmSkillAsync(CancellationToken cancellationToken)
    {
        if (skillDraftBusy || SkillPriceReason is not null || skillDraftQuote is not { MaximumUsd: { } amount } prepared ||
            cap()?.ReservePurchase(amount) is not { } hold) return;
        using (hold)
        {
            skillDraftQuote = null;
            await RunSkillDraftAsync(async () =>
            {
                cancellationToken.ThrowIfCancellationRequested();
                var ui = SynchronizationContext.Current;
                var captured = 0;
                void Capture()
                {
                    if (Interlocked.Exchange(ref captured, 1) == 0) hold.Capture(amount);
                }
                var dispatch = new AgentSkillDraft.Dispatch(() =>
                {
                    if (ui is null) Capture();
                    else ui.Post(_ => Capture(), null);
                });
                try { await OpenDraftAsync(prepared, true, cancellationToken, dispatch); }
                finally { if (dispatch.WasSent) Capture(); }
            }, cancellationToken);
        }
    }

    internal void CancelSkillQuote()
    {
        skillDraftQuote = null;
        Refresh();
    }

    private async Task RunSkillDraftAsync(Func<Task> work, CancellationToken cancellationToken)
    {
        skillDraftBusy = true;
        Refresh();
        try { await work(); }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested) { }
        catch (SkillEditorStore.EditException error) { skillDraftError = error.Message; }
        catch (Exception) { skillDraftError = "VoxClip couldn't draft the skill. Your turn is unchanged."; }
        finally
        {
            skillDraftBusy = false;
            if (!cancellationToken.IsCancellationRequested) Refresh();
        }
    }

    private async Task OpenDraftAsync(AgentSkillDraft.Prepared prepared, bool approved, CancellationToken cancellationToken,
        AgentSkillDraft.Dispatch? dispatch = null)
    {
        // The Core sends a priced draft only when this thread approved the draft's own binding (#112).
        var markdown = await prepared.SendAsync(approved, session, cancellationToken, dispatch);
        cancellationToken.ThrowIfCancellationRequested();
        OpenSkill?.Invoke(markdown);
        skillDraftTurn = null;
    }
}
