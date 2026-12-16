using System.Globalization;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

/// <summary>The quiet line under an agent turn: "💡 Learned for music-bed: “…”" with Review and Decline, or "Declined." with Undo.</summary>
internal sealed record LearningRowState(string Id, string Skill, LearningState State, DateTimeOffset CreatedAt, string? Status,
    string? Error, bool Busy, decimal? Price, string? Reason, bool Focused, EvidenceKinds Evidence, bool ProjectOpen, bool Checking,
    string? Allow = null, AgentChatViewModel.PricedOffer? Offer = null, string? AllowReason = null);

/// <summary>
/// The kinds of a learning's evidence records, in order. A row's evidence parts are keyed by each record's index and kind, never by its
/// text, which may span lines.
/// </summary>
internal sealed record EvidenceKinds(IReadOnlyList<LearningEvidenceKind> Kinds)
{
    public bool Equals(EvidenceKinds? other) => other is not null && Kinds.SequenceEqual(other.Kinds);
    public override int GetHashCode() => Kinds.Count;
}

internal sealed record AgentLearningLine(string Id, string Skill, string Rule, LearningState State, bool DeclinedHere, string? Checking = null)
{
    internal string Text => $"💡 {(State == LearningState.Approved ? "Added to" : "Learned for")} {Skill}: “{Rule}”";
    internal string AccessibleName => LearningsSettingsModel.LineLabel(Skill, Rule);
    /// <summary>The whole rule, for the tooltip: at the 420 px chat minimum the visible line wraps and trims.</summary>
    internal string ToolTip => AccessibleName;
    internal bool ShowsDeclined => DeclinedHere && State == LearningState.Declined;
}

/// <summary>What Approve needs from the open project's chat: key approval, the video's cap, and the evidence's change card.</summary>
internal interface ILearningsChat
{
    /// <summary>Whether the thread approved <paramref name="binding"/>, the one a priced learning really sends to (#112).</summary>
    bool KeyApproved(AgentChatBinding? binding);
    /// <summary>The connector a learning on <paramref name="connector"/> sends through, or null for Settings' (#112).</summary>
    ILlmConnector? RequestConnector(string connector) => null;
    /// <summary>The binding a learning on <paramref name="connector"/> and <paramref name="model"/> sends to, or null when it
    /// isn't the chat's agent (#112).</summary>
    AgentChatBinding? RequestBinding(string connector, string model) => null;
    /// <summary>The one priced-binding lookup for a learning on <paramref name="connector"/> and <paramref name="model"/>
    /// (#112): ready, needing this thread's Allow, or unavailable with what to do.</summary>
    PricedBinding Priced(string connector, string model) =>
        RequestBinding(connector, model) is { } binding
            ? KeyApproved(binding) ? new PricedBinding.Ready(binding) : new PricedBinding.NeedsApproval(binding)
            : new PricedBinding.Unavailable($"{connector} · {model} isn’t available now.");
    /// <summary>The name the learning line's Allow uses: the binding's connector and model.</summary>
    string PricedLabel(string connector, string model) => $"{connector} · {model}";
    /// <summary>The Allow a priced learning's line shows now, or null (#112).</summary>
    AgentChatViewModel.PricedOffer? Offer(string connector, string model) => null;
    /// <summary>The learning line's own Allow: this thread allows exactly the binding the line showed (#112). A refusal's
    /// reason is kept for <paramref name="row"/> only.</summary>
    bool AllowPriced(AgentChatViewModel.PricedOffer offer, string row) => false;
    /// <summary>A priced prepare found this binding billed to a key the thread hasn't allowed (#112).</summary>
    void NoteNeedsApproval(AgentChatBinding? binding) { }
    /// <summary>Why <paramref name="row"/>'s Allow ended the banner's hold instead of releasing it, or null (#112).</summary>
    string? AllowRefusalReason(string row, string connector, string model) => null;
    /// <summary>A priced learning's edit: the Core sends it only when this thread approved its own binding (#112).</summary>
    Task<JsonObject> SendEditAsync(AgentSkillDraft.Prepared prepared, AgentSkillDraft.Dispatch dispatch, CancellationToken ct);
    MakeItBudget? Cap { get; }
    bool IsRunning { get; }
    /// <summary>Why a priced action can't run: the chat has nowhere durable for its receipt (#112). Null when it has.</summary>
    string? ReceiptRoomReason => null;
    /// <summary>Why the chat can't write its project now, or null (r25 E1, E2): a priced request's receipt goes into that
    /// project, so nothing is paid while it can't take it, such as while the project closes or switches.</summary>
    string? WriteReason => null;
    bool RevealChange(string turnId, string changeId);
    /// <summary>Records a paid learning request on the project as it is sent, so a reopened editor counts it against the video's cap.</summary>
    void RecordCharge(string projectId, string turnId, string skill, decimal amount);
    /// <summary>Holds a paid request's charge until it settles (r24 D3): if the chat closes first, a request that hasn't
    /// started going out is withdrawn and <paramref name="withdrawn"/> runs, and one already going out is captured then.
    /// Null once the chat closed: nothing may be sent for it.</summary>
    object? HoldCharge(AgentSkillDraft.Dispatch dispatch, Action capture, Action withdrawn) => new object();
    void ReleaseCharge(object held) { }
}

/// <summary>The creator's learnings (#113): the line under an agent turn and Settings → Learnings.</summary>
internal sealed class LearningsSettingsModel(LearningsStore store, string? sharedRoot)
{
    internal const string OpenProjectReason = "Open the project this rule came from to draft this skill.";
    private readonly Dictionary<string, WeakReference<ILearningsChat>> chats = [];
    private readonly Dictionary<string, string> rowErrors = [];
    private readonly HashSet<string> declinedHere = [];

    internal LearningsStore Store => store;
    internal IReadOnlyList<Learning> Learnings { get; private set; } = [];
    internal string? LoadError { get; private set; }
    internal string? Focused { get; private set; }
    internal string? Busy { get; private set; }
    /// <summary>A price is bound to the rule and skill it was quoted for; rewording or retargeting drops it.</summary>
    internal (string Id, string Rule, string Skill, AgentSkillDraft.Prepared Prepared)? Quote { get; private set; }
    private CancellationTokenSource? approval;
    /// <summary>Replies already paid for that learnings.json couldn't take; Approve again saves them without a new request.</summary>
    private readonly Dictionary<string, (string Request, JsonObject Reply)> held = [];
    internal IReadOnlyDictionary<string, string> RowErrors => rowErrors;
    internal IReadOnlySet<string> DeclinedHere => declinedHere;
    internal event Action? Changed;
    internal Func<string, ILlmConnector>? Connector { get; set; }

    internal int OfferedCount => LearningsStore.OfferedCount(Learnings);
    internal string TabTitle => OfferedCount > 0 ? $"Learnings {OfferedCount}" : "Learnings";
    internal string TabName => OfferedCount > 0 ? $"Learnings, {OfferedCount} new" : "Learnings";

    internal static string LineLabel(string skill, string rule) => $"Learned for {skill}: {rule}";
    internal static string LineLabel(Learning learning) => LineLabel(learning.Skill, learning.Rule);

    /// <summary>A chat's sign-in answer changed (#112): every open line looks again at its Allow and Approve.</summary>
    internal void RowsChanged() => Changed?.Invoke();

    /// <summary>Reads the learnings, first finishing any approval cut off after its skill was saved.</summary>
    internal void Reload()
    {
        try
        {
            Learnings = Skills is { } skills && Recovered(skills) is { } recovered ? recovered : store.Load();
            LoadError = null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            Learnings = [];
            LoadError = LearningsStore.ReadFailure;
        }
        Changed?.Invoke();
    }

    private SkillEditorStore? Skills => sharedRoot is null ? null : new SkillEditorStore(sharedRoot, store.Data);

    private IReadOnlyList<Learning>? Recovered(SkillEditorStore skills)
    {
        try { return store.Recover(skills); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return null; }
    }

    internal void Register(string project, ILearningsChat chat) => chats[project] = new(chat);

    internal void Unregister(string project, ILearningsChat chat)
    {
        if (chats.TryGetValue(project, out var current) && (!current.TryGetTarget(out var open) || ReferenceEquals(open, chat))) chats.Remove(project);
    }

    internal ILearningsChat? OpenChat(string project) => chats.TryGetValue(project, out var chat) && chat.TryGetTarget(out var open) ? open : null;

    internal AgentLearningLine? Line(string project, AgentTurn turn)
    {
        if (turn.Kind != AgentTurnKind.Agent || Learnings.LastOrDefault(item => item.ProjectId == project && item.TurnId == turn.Id) is not { } learning ||
            (learning.State == LearningState.Declined && !declinedHere.Contains(learning.Id))) return null;
        return new(learning.Id, learning.Skill, learning.Rule, learning.State, declinedHere.Contains(learning.Id), CheckingReason(learning));
    }

    internal void Focus(string? id)
    {
        Focused = id;
        Changed?.Invoke();
    }

    internal IReadOnlyList<string> SkillNames => sharedRoot is null ? [] :
        [.. new SkillEditorStore(sharedRoot, store.Data).Library().Entries.Where(entry => entry.Reason is null).Select(entry => entry.Name)
            .Order(StringComparer.Ordinal)];

    internal void Decline(string id, bool fromChat = false)
    {
        if (Busy == id) approval?.Cancel();
        Change(id, () => store.Decline(id, Skills), () =>
        {
            held.Remove(id);
            if (fromChat) declinedHere.Add(id);
            if (Quote?.Id == id) Quote = null;
        });
    }

    internal void UndoDecline(string id) => Change(id, () => store.Restore(id, Skills), () => declinedHere.Remove(id));

    /// <summary>
    /// The save queued when the rule box loses focus, which runs after the current input. It carries its pane's lifetime: once the pane
    /// has closed (another Settings tab, or the window closed) or its row is gone, it does nothing, with no write, error or cleared price.
    /// </summary>
    internal bool RewordQueued(string id, string rule, CancellationToken pane) =>
        !pane.IsCancellationRequested && Learnings.Any(item => item.Id == id) && Reword(id, rule);

    /// <summary>Leaving the rule box: saves only when the text changed, and says whether it tried.</summary>
    internal bool Reword(string id, string rule)
    {
        if (Learnings.FirstOrDefault(item => item.Id == id)?.Rule == rule.Trim()) return false;
        SaveDraft(id, rule);
        return true;
    }

    /// <summary>
    /// What a Settings → Learnings row shows besides its rule box and skill picker. The pane rebuilds a row's status, evidence
    /// and actions only when this changes, so typing, focus and the next click target survive a reword or another offer.
    /// </summary>
    internal LearningRowState RowState(Learning learning)
    {
        // The offer is part of the state, so a changed binding rebuilds the line's Allow (#112).
        var needed = NeededApproval(learning);
        var allowReason = needed is null ? null : OpenChat(learning.ProjectId)?.WriteReason;
        return new(learning.Id, learning.Skill, learning.State, learning.CreatedAt,
            Status(learning), rowErrors.GetValueOrDefault(learning.Id), Busy == learning.Id,
            Quote is { } quote && quote.Id == learning.Id ? quote.Prepared.MaximumUsd : null,
            Quote?.Id == learning.Id ? PriceReason(learning) : ApproveReason(learning), Focused == learning.Id,
            new([.. learning.Evidence.Select(evidence => evidence.Kind)]),
            OpenChat(learning.ProjectId) is not null, CheckingReason(learning) is not null, needed?.Label, needed?.Offer, allowReason);
    }

    /// <summary>
    /// The keyed parts under a row's rule box and skill picker, in order: evidence, error, status, then the actions while the rule can
    /// still change. The pane keeps a part whose key stays and updates it in place, so the next click target survives an error or
    /// status change beside it.
    /// </summary>
    internal static IReadOnlyList<string> DetailKeys(LearningRowState state)
    {
        var keys = state.Evidence.Kinds.Select((kind, index) => $"evidence:{index}:{kind}:{state.ProjectOpen}").ToList();
        if (state.Error is not null) keys.Add("error");
        if (state.Status is not null) keys.Add("status");
        if (state.State == LearningState.Approved) return keys;
        if (state.Busy) keys.Add("working");
        if (state.Price is not null) keys.Add("billed");
        keys.Add("buttons");
        if (state.Reason is not null) keys.Add("reason");
        return keys;
    }

    /// <summary>The status line's parts: its text, and Undo after a Decline.</summary>
    internal static IReadOnlyList<string> StatusKeys(LearningRowState state) => state.State == LearningState.Declined ? ["text", "undo"] : ["text"];

    /// <summary>The action buttons: Approve (or Try again) with Decline, or with Not now while a price is shown.</summary>
    internal static IReadOnlyList<string> ButtonKeys(LearningRowState state) =>
        state.Price is not null ? ["approve", "notNow"] : state.Allow is not null ? ["allow", "approve", "decline"]
            : state.State == LearningState.Declined ? ["approve"] : ["approve", "decline"];

    internal void Retarget(string id, string skill)
    {
        if (sharedRoot is null) return;
        Change(id, () => store.Retarget(id, skill, new SkillEditorStore(sharedRoot, store.Data)), () => Superseded(id));
    }

    /// <summary>A new wording or skill needs a new price and a new request: a price or a reply held for the old one goes.</summary>
    private void Superseded(string id)
    {
        if (Quote?.Id == id) Quote = null;
        held.Remove(id);
    }

    /// <summary>Saves one row's change, then runs <paramref name="saved"/>. If the change fails, the row says why and nothing else changes.</summary>
    private bool Change(string id, Func<Learning> apply, Action? saved = null)
    {
        var done = false;
        try
        {
            apply();
            rowErrors.Remove(id);
            saved?.Invoke();
            done = true;
        }
        catch (IOException error) { rowErrors[id] = error.Message; }
        catch (UnauthorizedAccessException) { rowErrors[id] = UnsavedLearnings; }
        Reload();
        return done;
    }

    internal const string UnsavedLearnings = "VoxClip couldn’t save your learnings. Nothing was sent.";

    /// <summary>Binds a new request to the wording about to be sent. Nothing is dispatched when this fails.</summary>
    private string? Begin(string id, string rule, string skill, string recipe, SkillEditorStore skills)
    {
        try
        {
            var request = store.Begin(id, rule, skill, recipe, skills).Request;
            rowErrors.Remove(id);
            return request;
        }
        catch (SkillEditorStore.EditException error) { rowErrors[id] = error.Message; }
        catch (LearningsStore.ReadException error) { rowErrors[id] = error.Message; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { rowErrors[id] = UnsavedLearnings; }
        finally { Reload(); }
        return null;
    }

    /// <summary>Why Approve can't run for this rule, or null. The open project's chat supplies key approval and the cap for paid connectors.</summary>
    internal string? ApproveReason(Learning learning)
    {
        if (learning.State == LearningState.Approved) return $"This rule is already in {learning.Skill}.";
        if (CheckingReason(learning) is { } checking) return checking;
        if (learning.State == LearningState.Declined) return "Undo Decline to approve this rule.";
        if (Busy is not null) return "VoxClip is working a rule into a skill.";
        if (Quote is not null) return "Answer the price first.";
        if (sharedRoot is null || Connector is null) return "The skill library is unavailable.";
        if (!Enum.TryParse<ConnectorId>(learning.Connector.Replace("-", ""), true, out var connector))
            return "The connector that offered this rule is unavailable.";
        if (connector is ConnectorId.Ollama or ConnectorId.LmStudio or ConnectorId.AppleFoundation) return null;
        // A priced rule is drafted only on a binding its own project's chat can name and allow (#112). That chat's one
        // classification of the binding decides here as it does for the line's Allow; a closed project's rule waits for it.
        if (OpenChat(learning.ProjectId) is not { } chat) return OpenProjectReason;
        // The same write reason as the priced confirmation (LL7).
        if (chat.WriteReason is { } unwritable) return unwritable;
        return chat.Priced(learning.Connector, learning.Model) switch
        {
            PricedBinding.NeedsApproval => AgentSkillDraft.KeyApprovalReason,
            PricedBinding.Unavailable unavailable => unavailable.Reason,
            _ => null,
        };
    }

    /// <summary>The binding a priced rule still needs this thread to allow, or null (#112): its line then shows Allow, named,
    /// and the button grants this exact offer. Only where Approve could follow: never on an approved, declined or
    /// still-checking rule.</summary>
    internal (string Label, AgentChatViewModel.PricedOffer Offer)? NeededApproval(Learning learning) =>
        learning.State is LearningState.Approved or LearningState.Declined || CheckingReason(learning) is not null || Quote is not null ||
        Busy is not null || OpenChat(learning.ProjectId) is not { } chat || chat.Offer(learning.Connector, learning.Model) is not { } offer
            ? null : (chat.PricedLabel(learning.Connector, learning.Model), offer);

    /// <summary>The learning line's own Allow (#112): its project's chat allows exactly the offer the line's button rendered;
    /// Approve then prices it. When anything changed since, nothing is granted and the line shows what it needs now.</summary>
    internal Task AllowAsync(string id, AgentChatViewModel.PricedOffer offer, CancellationToken ct = default)
    {
        if (Learnings.FirstOrDefault(item => item.Id == id) is { } learning && OpenChat(learning.ProjectId) is { } chat)
        {
            // The same write reason as the priced confirmation: nothing is granted while the project can't be written (LL7).
            if (chat.WriteReason is null && chat.AllowPriced(offer, id) &&
                chat.AllowRefusalReason(id, learning.Connector, learning.Model) is { } refused)
                rowErrors[id] = refused;
        }
        Changed?.Invoke();
        return Task.CompletedTask;
    }

    /// <summary>
    /// A rule whose approval may already be in its skill is read-only until recovery has checked that skill: reloading does it when
    /// Skills are available and learnings.json can be written.
    /// </summary>
    internal string? CheckingReason(Learning learning) => learning.Pending is null ? null : LearningsStore.Checking;

    internal const string InterruptedText = "Interrupted. The last try may have been charged.";

    /// <summary>Approving with no reply while nothing here waits on it: VoxClip stopped, or the connector failed after sending.</summary>
    internal bool IsInterrupted(Learning learning) =>
        learning.Interrupted && Busy != learning.Id && !(held.TryGetValue(learning.Id, out var kept) && kept.Request == learning.Request);

    /// <summary>"Approve", or "Try again" after an interruption, with the price once it is shown.</summary>
    internal string ApproveTitle(Learning learning)
    {
        var verb = IsInterrupted(learning) ? "Try again" : "Approve";
        return Quote is { } quote && quote.Id == learning.Id && quote.Prepared.MaximumUsd is { } price ? $"{verb} · up to {Price(price)}" : verb;
    }

    /// <summary>The row's status line: Approved, Declined, Not saved with the reason, or Interrupted.</summary>
    internal string? Status(Learning learning) => IsInterrupted(learning) ? InterruptedText : StatusText(learning);

    internal string? PriceReason(Learning learning)
    {
        if (Quote is not { } quote || quote.Id != learning.Id || quote.Prepared.MaximumUsd is not { } amount) return null;
        if (OpenChat(learning.ProjectId) is not { } chat) return OpenProjectReason;
        if (chat.WriteReason is { } unwritable) return unwritable;
        if (!chat.KeyApproved(quote.Prepared.Binding)) return AgentSkillDraft.KeyApprovalReason;
        if (chat.ReceiptRoomReason is { } full) return full;
        if (chat.Cap?.Remaining is not { } left || left < amount) return "This request would exceed the video's cap.";
        return chat.IsRunning ? "Wait until the running turn finishes." : null;
    }

    internal static string Price(decimal amount) => "$" + amount.ToString("0.00", CultureInfo.InvariantCulture);

    internal async Task ApproveAsync(Learning learning, CancellationToken cancellationToken)
    {
        if (ApproveReason(learning) is not null || sharedRoot is null || Connector is not { } connector) return;
        var skills = new SkillEditorStore(sharedRoot, store.Data);
        if (learning.Request is { } answered && learning.Reply is null && held.TryGetValue(learning.Id, out var kept) && kept.Request == answered)
        {
            // Claude answered and learnings.json couldn't take the reply: store it now and save, with no second request.
            Complete(learning.Id, answered, kept.Reply, skills);
            Reload();
            return;
        }
        var recipe = skills.Library().Entries.FirstOrDefault(entry => entry.Name == learning.Skill) is { } entry ? SkillPassages.Hash(entry.Markdown) : null;
        if (learning.Request is { } paid && learning.Reply is not null && recipe is not null && learning.Recipe == recipe)
        {
            // Claude already answered this request for this recipe: finish the save, with no second request.
            if (Begin(learning.Id, learning.Rule, learning.Skill, recipe, skills) == paid)
            {
                Finish(learning.Id, paid, skills);
                Reload();
            }
            Changed?.Invoke();
            return;
        }
        Busy = learning.Id;
        rowErrors.Remove(learning.Id);
        Changed?.Invoke();
        using var cancellation = Track(cancellationToken);
        try
        {
            AgentSkillDraft.Prepared prepared;
            // It sends on the agent its approval is checked for (#112).
            var chat = OpenChat(learning.ProjectId);
            var through = chat?.RequestConnector(learning.Connector) ?? connector(learning.Connector);
            try
            {
                prepared = await AgentSkillDraft.PrepareLearningAsync(learning, skills, sharedRoot, through, cancellation.Token,
                    chat?.Priced(learning.Connector, learning.Model) is PricedBinding.Ready ready ? ready.Binding : null);
            }
            catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { return; }
            catch (Exception error) when (error is not OperationCanceledException)
            {
                rowErrors[learning.Id] = error is SkillEditorStore.EditException edit ? edit.Message : ConnectorFailure;
                return;
            }
            cancellation.Token.ThrowIfCancellationRequested();
            if (prepared.MaximumUsd is not null)
            {
                // A priced quote is kept only for a binding this thread allowed; otherwise the line says what to do.
                if (prepared.Binding is null || chat?.KeyApproved(prepared.Binding) != true)
                {
                    // The real check found a key: the line offers Allow for that binding from now on (#112).
                    chat?.NoteNeedsApproval(prepared.Binding);
                    rowErrors[learning.Id] = chat is null ? OpenProjectReason : AgentSkillDraft.KeyApprovalReason;
                    return;
                }
                Quote = (learning.Id, learning.Rule, learning.Skill, prepared);
                return;
            }
            if (Begin(learning.Id, learning.Rule, learning.Skill, prepared.Recipe ?? "", skills) is not { } request) return;
            var dispatch = new AgentSkillDraft.Dispatch();
            try
            {
                var edit = await prepared.SendEditAsync(false, null, cancellation.Token, dispatch);
                cancellation.Token.ThrowIfCancellationRequested();
                Complete(learning.Id, request, edit, skills);
            }
            catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
            catch (Exception error) { Fail(learning.Id, request, error, dispatch.WasSent); }
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
        finally
        {
            approval = null;
            Busy = null;
            Reload();
        }
    }

    internal const string ConnectorFailure = "VoxClip couldn’t reach the connector. The skill is unchanged.";

    /// <summary>The approval Decline cancels, linked to the caller's lifetime.</summary>
    private CancellationTokenSource Track(CancellationToken cancellationToken)
    {
        var source = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        approval = source;
        return source;
    }

    /// <summary>Approve sends the wording shown: the draft is saved first. If it can't be saved, the row says why and nothing is sent.</summary>
    internal async Task ApproveDraftAsync(string id, string draft, CancellationToken cancellationToken)
    {
        if (SaveDraft(id, draft) && Learnings.FirstOrDefault(item => item.Id == id) is { } current) await ApproveAsync(current, cancellationToken);
    }

    /// <summary>The priced Approve or Try again, after saving the draft shown. A changed rule needs a new price, so nothing is sent then.</summary>
    internal async Task ConfirmDraftAsync(string id, string draft, CancellationToken cancellationToken)
    {
        if (SaveDraft(id, draft)) await ConfirmQuoteAsync(cancellationToken);
    }

    /// <summary>Saves a changed draft. False when it couldn’t be saved: the row then shows why, and a price or a reply already paid for stays.</summary>
    private bool SaveDraft(string id, string draft)
    {
        if (Learnings.FirstOrDefault(item => item.Id == id)?.Rule == draft.Trim()) return true;
        return Change(id, () => store.Reword(id, draft, Skills), () => Superseded(id));
    }

    internal void CancelQuote()
    {
        Quote = null;
        Changed?.Invoke();
    }

    internal async Task ConfirmQuoteAsync(CancellationToken cancellationToken)
    {
        if (Quote is not { } quote || Learnings.FirstOrDefault(item => item.Id == quote.Id) is not { } learning || PriceReason(learning) is not null ||
            quote.Prepared.MaximumUsd is not { } amount || sharedRoot is null || OpenChat(learning.ProjectId) is not { } chat ||
            chat.Cap?.ReservePurchase(amount) is not { } hold) return;
        var skills = new SkillEditorStore(sharedRoot, store.Data);
        Quote = null;
        using (hold)
        {
            if (Begin(learning.Id, quote.Rule, quote.Skill, quote.Prepared.Recipe ?? "", skills) is not { } request)
            {
                Changed?.Invoke();
                return;
            }
            Busy = learning.Id;
            Changed?.Invoke();
            using var cancellation = Track(cancellationToken);
            var ui = SynchronizationContext.Current;
            var captured = 0;
            // Charged once, when the request is sent: held against the cap now, and recorded on the project so a reopened editor
            // still counts it.
            void Capture()
            {
                if (Interlocked.Exchange(ref captured, 1) != 0) return;
                hold.Capture(amount);
                chat.RecordCharge(learning.ProjectId, learning.TurnId, quote.Skill, amount);
            }
            var dispatch = new AgentSkillDraft.Dispatch(() =>
            {
                if (ui is null) Capture();
                else ui.Post(_ => Capture(), null);
            });
            // The chat holds the charge until it settles (r24 D3): if its page closes first, a request that hasn't started going
            // out is withdrawn and never goes out, and one already going out has its receipt recorded then.
            var held = chat.HoldCharge(dispatch, Capture, () => cancellation.Cancel());
            try
            {
                if (held is null)
                {
                    dispatch.Withdraw();
                    throw new OperationCanceledException();
                }
                // The Core sends only when the thread approved this request's own binding (#112).
                var edit = await chat.SendEditAsync(quote.Prepared, dispatch, cancellation.Token);
                cancellation.Token.ThrowIfCancellationRequested();
                Complete(learning.Id, request, edit, skills);
            }
            catch (Exception) when (dispatch.WasWithdrawn) { Withdrawn(learning.Id, request); }
            catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
            catch (Exception error) { Fail(learning.Id, request, error, dispatch.WasSent); }
            finally
            {
                if (held is not null) chat.ReleaseCharge(held);
                if (dispatch.WasSent) Capture();
                approval = null;
                Busy = null;
                Reload();
            }
        }
    }

    internal const string ReplyHeld = "VoxClip couldn’t save your learnings. Approve again to save the rule; it won’t be charged again.";

    /// <summary>Stores Claude's reply on the offer before the skill is saved. If learnings.json can't take it, the reply is held here and the row says so.</summary>
    private void Complete(string id, string request, JsonObject edit, SkillEditorStore skills)
    {
        try
        {
            store.Record(id, request, edit);
            held.Remove(id);
            rowErrors.Remove(id);
        }
        catch (LearningsStore.SupersededException)
        {
            held.Remove(id);
            return;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            held[id] = (request, edit);
            rowErrors[id] = ReplyHeld;
            return;
        }
        Finish(id, request, skills);
    }

    private void Finish(string id, string request, SkillEditorStore skills)
    {
        try { store.Approve(id, request, skills); }
        catch (LearningsStore.SupersededException) { }
        catch (SkillEditorStore.EditException error) { rowErrors[id] = error.Message; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { rowErrors[id] = ReplyHeld; }
    }

    internal const string ClosedBeforeSent = "The project closed before this was sent, so nothing was charged. Approve again to try.";

    /// <summary>The request was withdrawn before it went out because its project closed (r24 D3): nothing was sent or charged.</summary>
    private void Withdrawn(string id, string request)
    {
        try { store.NotSaved(id, request, ClosedBeforeSent); }
        catch (LearningsStore.SupersededException) { }
        catch (Exception failure) when (failure is IOException or UnauthorizedAccessException) { rowErrors[id] = ClosedBeforeSent; }
    }

    /// <summary>
    /// A failed request. Once it went out it may have been charged, so unless Claude's reply itself was unusable, the offer keeps its
    /// request and shows as interrupted; the creator retries it knowingly. Before that, nothing started: Not saved.
    /// </summary>
    private void Fail(string id, string request, Exception error, bool sent)
    {
        if (sent && error is not SkillEditorStore.EditException) return;
        var reason = error is SkillEditorStore.EditException edit ? edit.Message : ConnectorFailure;
        try { store.NotSaved(id, request, reason); }
        catch (LearningsStore.SupersededException) { }
        catch (Exception failure) when (failure is IOException or UnauthorizedAccessException) { rowErrors[id] = reason; }
    }

    /// <summary>The evidence record an evidence part's key names.</summary>
    internal static LearningEvidence EvidenceAt(Learning learning, string key) =>
        learning.Evidence[int.Parse(key.Split(':')[1], CultureInfo.InvariantCulture)];

    /// <summary>An evidence line: its summary, a chat message that may span lines, is shown with line breaks collapsed to spaces.</summary>
    internal static string EvidenceLabel(LearningEvidence evidence) => evidence.Kind switch
    {
        LearningEvidenceKind.Said => $"You said: “{OneLine(evidence.Summary)}”",
        LearningEvidenceKind.Undid => $"You undid: {OneLine(evidence.Summary)}",
        _ => $"You kept: {OneLine(evidence.Summary)}"
    };

    internal static string OneLine(string text) => text.ReplaceLineEndings(" ");

    internal static string? StatusText(Learning learning) => learning.State switch
    {
        LearningState.Approved => $"Approved. It’s in {learning.Skill} as a new version.",
        LearningState.Declined => "Declined.",
        LearningState.NotSaved => $"{SkillPassages.NotSavedPrefix} {learning.Reason}",
        _ => null
    };
}
