using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.LLM;
using System.Text.Json.Nodes;

namespace VoxClip.App.ViewModels;

/// <summary>Learnings (#113) in the chat: the line under a turn, and what Settings → Learnings needs from this project.</summary>
internal sealed partial class AgentChatViewModel : ILearningsChat
{
    private string? learningsProject;

    internal LearningsSettingsModel? Learnings { get; private set; }

    /// <summary>Why a priced action can't run: the chat has nowhere durable for its receipt (#112). Null when it has.</summary>
    internal string? ReceiptRoomReason => AgentTurns.HasReceiptRoom(project()) ? null : AgentChatSession.ChatFullReason;

    string? ILearningsChat.ReceiptRoomReason => ReceiptRoomReason;
    string? ILearningsChat.WriteReason => WriteReason;
    /// <summary>Opens Settings → Learnings at a rule.</summary>
    internal Action<string>? ReviewLearning { get; set; }

    internal void AttachLearnings(LearningsSettingsModel learnings)
    {
        DetachLearnings();
        Learnings = learnings;
        learningsProject = project().Id;
        learnings.Register(learningsProject, this);
        learnings.Changed += Refresh;
        if (session is not null) session.Learnings = learnings.Store;
        // Reopening a project shows its offers at once: the line under the turn and the Learnings badge.
        learnings.Reload();
    }

    internal void DetachLearnings()
    {
        if (Learnings is { } learnings)
        {
            learnings.Changed -= Refresh;
            if (learningsProject is { } id) learnings.Unregister(id, this);
        }
        if (session is not null) session.Learnings = null;
        Learnings = null;
        learningsProject = null;
    }

    internal void OpenLearning(string id)
    {
        Learnings?.Focus(id);
        ReviewLearning?.Invoke(id);
    }

    internal void DeclineLearning(string id) => Learnings?.Decline(id, fromChat: true);

    internal void UndoDeclineLearning(string id) => Learnings?.UndoDecline(id);

    /// <summary>Reloads learnings after a turn ends and announces a new offer: "Learned for &lt;skill&gt;: &lt;rule&gt;".</summary>
    private void RefreshLearnings()
    {
        if (Learnings is not { } learnings) return;
        var known = learnings.Learnings.Select(item => item.Id).ToHashSet();
        learnings.Reload();
        foreach (var learning in learnings.Learnings.Where(item => !known.Contains(item.Id) && item.ProjectId == project().Id))
            Announced?.Invoke(this, new(LearningsSettingsModel.LineLabel(learning), "chat.learning"));
    }

    bool ILearningsChat.KeyApproved(AgentChatBinding? binding) => KeyApproved(binding);
    ILlmConnector? ILearningsChat.RequestConnector(string connector) => RequestConnector(connector);
    AgentChatBinding? ILearningsChat.RequestBinding(string connector, string model) => RequestBinding(connector, model);
    PricedBinding ILearningsChat.Priced(string connector, string model) => PricedBindingFor(connector, model);
    string ILearningsChat.PricedLabel(string connector, string model) => PricedLabel(connector, model);
    AgentChatViewModel.PricedOffer? ILearningsChat.Offer(string connector, string model) => PricedOfferFor(connector, model);
    bool ILearningsChat.AllowPriced(AgentChatViewModel.PricedOffer offer, string row) => AllowPriced(offer, row);
    void ILearningsChat.NoteNeedsApproval(AgentChatBinding? binding) => NoteNeedsApproval(binding);
    string? ILearningsChat.AllowRefusalReason(string row, string connector, string model) => AllowRefusalReason(row, connector, model);
    Task<JsonObject> ILearningsChat.SendEditAsync(AgentSkillDraft.Prepared prepared, AgentSkillDraft.Dispatch dispatch, CancellationToken ct) =>
        prepared.SendEditAsync(true, session, ct, dispatch);
    MakeItBudget? ILearningsChat.Cap => cap();
    bool ILearningsChat.IsRunning => IsRunning;

    /// <summary>The record agent purchases use: a reopened editor rebuilds the video's spend from it.</summary>
    void ILearningsChat.RecordCharge(string projectId, string turnId, string skill, decimal amount) =>
        RecordCharge(projectId, turnId, $"Learning for {skill}", amount);

    private void RecordCharge(string projectId, string turnId, string label, decimal amount)
    {
        // A closed chat's page may be gone; its charges were settled when it closed (r24 D3). A leaving project settled its
        // charges at the leave boundary, and a receipt only ever goes to the project it names (r25 E2).
        if (sessionClosed || WorkspaceEditor?.IsLeaving == true) return;
        var live = project();
        if (live.Id != projectId) return;
        var next = AgentOffers.RecordCharge(live, turnId, label, amount, DateTimeOffset.UtcNow, Mode);
        if (!ReferenceEquals(live, next)) replaceProject(next, "Chat purchase");
    }

    /// <summary>Paid requests sent for this chat from outside it, until each is captured or ends (r24 D3).</summary>
    private readonly Dictionary<object, (AgentSkillDraft.Dispatch Dispatch, Action Capture, Action Withdrawn, bool SkillDraft)> pendingCharges = [];
    private bool settlingCharges;

    public object? HoldCharge(AgentSkillDraft.Dispatch dispatch, Action capture, Action withdrawn) =>
        HoldCharge(dispatch, capture, withdrawn, skillDraft: false);

    private object? HoldCharge(AgentSkillDraft.Dispatch dispatch, Action capture, Action withdrawn, bool skillDraft)
    {
        if (settlingCharges || sessionClosed || WorkspaceEditor?.IsLeaving == true) return null;
        var held = new object();
        pendingCharges[held] = (dispatch, capture, withdrawn, skillDraft);
        return held;
    }

    public void ReleaseCharge(object held) => pendingCharges.Remove(held);

    internal async Task SettleChargesAsync()
    {
        settlingCharges = true;
        try
        {
            var charges = pendingCharges.Values.ToArray();
            pendingCharges.Clear();
            var settlements = charges.Select(charge => charge.Dispatch.SettleForLeaveAsync()).ToArray();
            for (var index = 0; index < charges.Length; index++)
            {
                if (await settlements[index]) charges[index].Withdrawn();
                else charges[index].Capture();
            }
        }
        finally { settlingCharges = false; }
    }

    internal void SettleCharges()
    {
        var charges = pendingCharges.Values.ToArray();
        pendingCharges.Clear();
        foreach (var charge in charges)
        {
            if (charge.SkillDraft && !charge.Dispatch.Withdraw() && !charge.Dispatch.WasWithdrawn)
            {
                charge.Capture();
                continue;
            }
            var ui = SynchronizationContext.Current;
            charge.Dispatch.RequestWithdraw(withdrawn =>
            {
                var settle = withdrawn ? charge.Withdrawn : charge.Capture;
                if (ui == null || ui == SynchronizationContext.Current) settle();
                else ui.Post(_ => settle(), null);
            });
        }
    }

    bool ILearningsChat.RevealChange(string turnId, string changeId)
    {
        if (ReviewRows.FirstOrDefault(row => row.Entry.Turn.Id == turnId && row.Change.Id == changeId) is not { } row) return false;
        OpenReviewRow(row);
        return true;
    }
}
