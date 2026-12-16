using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

internal sealed record AgentSkillDraftRow(string? Reason, decimal? Price, string? PriceReason, bool Busy, string? Error, string? Allow = null,
    AgentChatViewModel.PricedOffer? Offer = null, string? AllowReason = null);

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

    internal Func<AgentTurn, CancellationToken, Task<AgentSkillDraft.Prepared>>? PrepareSkill { get; set; }
    internal Action<string, bool>? OpenSkill { get; set; }
    internal Task PaidSkillDraft { get; private set; } = Task.CompletedTask;

    // A priced draft writes its receipt into this project (r25 E1).
    private string? SkillReason => WriteReason ?? (PrepareSkill is null || OpenSkill is null ? "The skill library is unavailable." :
        IsRunning ? "Wait until the running turn finishes." : skillDraftBusy ? "VoxClip is drafting a skill." :
        skillDraftQuote is not null ? "Answer the skill price first." : null);

    private string? SkillPriceReason => WriteReason ?? ReceiptRoomReason ?? (IsRunning ? "Wait until the running turn finishes." :
        skillDraftQuote is { } prepared && !KeyApproved(prepared.Binding) ? AgentSkillDraft.KeyApprovalReason :
        skillDraftQuote?.MaximumUsd is { } amount && cap()?.Remaining >= amount ? null : "This request would exceed the video's cap.");

    private AgentSkillDraftRow? SkillDraftRow(AgentTurn turn)
    {
        if (turn.Kind != AgentTurnKind.Agent) return null;
        var reason = SkillReasonFor(turn);
        // The draft's own binding asks first, on its row (#112); Save as skill then shows the price. Allow shows only where
        // the draft could follow: a finished turn on a known connector, with the skill library there.
        var offer = AgentSkillDraft.CanDraft(turn) && Enum.TryParse<ConnectorId>(turn.Connector.Replace("-", ""), true, out _) &&
            PrepareSkill is not null && OpenSkill is not null ? PricedOfferFor(turn.Connector, turn.Model) : null;
        var allow = offer is null ? null : PricedLabel(turn.Connector, turn.Model);
        var refused = AllowRefusalReason(turn.Id, turn.Connector, turn.Model);
        return turn.Id == skillDraftTurn
            ? new(reason, skillDraftQuote?.MaximumUsd, SkillPriceReason, skillDraftBusy, skillDraftError, allow, offer, refused)
            : new(reason, null, null, false, null, allow, offer, refused);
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
        ClearAllowRefusal(turn.Id);
        skillDraftTurn = turn.Id;
        skillDraftError = null;
        await RunSkillDraftAsync(async () =>
        {
            var prepared = await prepare(turn, cancellationToken);
            cancellationToken.ThrowIfCancellationRequested();
            if (prepared.MaximumUsd is not null)
            {
                if (!KeyApproved(prepared.Binding))
                {
                    // The real check found a key: the row offers Allow for that binding from now on (#112).
                    NoteNeedsApproval(prepared.Binding);
                    throw new SkillEditorStore.EditException(AgentSkillDraft.KeyApprovalReason);
                }
                skillDraftQuote = prepared;
            }
            else await OpenDraftAsync(prepared, false, cancellationToken);
        }, cancellationToken);
    }

    internal Task ConfirmSkillAsync(CancellationToken cancellationToken)
    {
        if (sessionClosed || cancellationToken.IsCancellationRequested || skillDraftBusy || SkillPriceReason is not null ||
            skillDraftTurn is not { } turnId || skillDraftQuote is not { MaximumUsd: { } amount } prepared ||
            cap()?.ReservePurchase(amount) is not { } hold) return Task.CompletedTask;
        var projectId = project().Id;
        skillDraftQuote = null;
        return PaidSkillDraft = RunSkillDraftAsync(async () =>
        {
            using (hold)
            using (var cancellation = new CancellationTokenSource())
            {
                var ui = SynchronizationContext.Current;
                var captured = 0;
                void Capture()
                {
                    if (Interlocked.Exchange(ref captured, 1) != 0) return;
                    hold.Capture(amount);
                    RecordCharge(projectId, turnId, "Save as skill", amount);
                }
                var dispatch = new AgentSkillDraft.Dispatch(() =>
                {
                    if (ui is null) Capture();
                    else ui.Post(_ => Capture(), null);
                });
                var held = HoldCharge(dispatch, Capture, cancellation.Cancel, skillDraft: true);
                if (held is null) return;
                try { await OpenDraftAsync(prepared, true, cancellation.Token, dispatch); }
                catch (OperationCanceledException) when (dispatch.WasWithdrawn) { }
                finally
                {
                    ReleaseCharge(held);
                    if (dispatch.WasSent) Capture();
                }
            }
        }, cancellationToken);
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
            if (!sessionClosed && !cancellationToken.IsCancellationRequested) Refresh();
        }
    }

    private async Task OpenDraftAsync(AgentSkillDraft.Prepared prepared, bool approved, CancellationToken cancellationToken,
        AgentSkillDraft.Dispatch? dispatch = null)
    {
        // The Core sends a priced draft only when this thread approved the draft's own binding (#112).
        var markdown = await prepared.SendAsync(approved, session, cancellationToken, dispatch);
        dispatch?.MarkSent();
        cancellationToken.ThrowIfCancellationRequested();
        OpenSkill?.Invoke(markdown, approved);
        skillDraftTurn = null;
    }
}
