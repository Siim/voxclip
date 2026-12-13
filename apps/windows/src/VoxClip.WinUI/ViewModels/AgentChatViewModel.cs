using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using CommunityToolkit.Mvvm.ComponentModel;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using Status = VoxClip.Core.Services.LLM.AgentChatSession.SessionStatus;

namespace VoxClip.App.ViewModels;

internal enum AgentChatSteps { Show, HideSuccessful, Hide }

internal sealed record AgentChatNotice(string Text, string? Action = null);
internal sealed record AgentChatOfferRow(AgentOffer Offer, string Label, string? Reason, decimal? TopUpUSD = null)
{
    internal string? TopUpLabel => TopUpUSD is { } amount ? $"Continue · ${amount.ToString("0.00", CultureInfo.InvariantCulture)}" : null;
}
internal sealed record AgentChatTurnRow(AgentTurn Turn, int Number, bool Collapsed, IReadOnlyList<AgentStep> VisibleSteps,
    IReadOnlyList<AgentStep> FoldedSteps, string? FoldedStepsLabel, string? FoldedStepsSpokenLabel, IReadOnlyList<AgentChatOfferRow> Offers,
    string? EditReason, string? PlaybackReason, bool ShowBulkActions, IReadOnlyList<AgentChatViewModel.ReviewUndo> UndoActions,
    IReadOnlyList<string?> HandUndoReasons, IReadOnlyList<AgentChatClipCard> ClipCards, IReadOnlyList<AgentEffectCard> EffectCards,
    IReadOnlyList<string?> EffectUndoReasons, string? UndoAllEffectsReason, bool CanRedoEffectUndo,
    IReadOnlyList<string> RetargetedEffectPaths, string? AdjustingEffectPath, IReadOnlyList<AskClaudeDetection> AdjustingEffectFaces,
    string? EffectTrackingProgress)
{
    internal AgentSkillDraftRow? SkillDraft { get; init; }
    internal AgentLearningLine? Learning { get; init; }
    private static bool SameEffect(ClipEffect? a, ClipEffect? b)
    {
        if (ReferenceEquals(a, b)) return true;
        if (a is null || b is null) return false;
        return (a with { WordIds = [], Track = [], GainPoints = null }) == (b with { WordIds = [], Track = [], GainPoints = null }) &&
            a.WordIds.SequenceEqual(b.WordIds) && a.Track.SequenceEqual(b.Track) &&
            (a.GainPoints is null ? b.GainPoints is null : b.GainPoints is not null && a.GainPoints.SequenceEqual(b.GainPoints));
    }

    private static bool SameMotion(MotionCue? a, MotionCue? b)
    {
        if (ReferenceEquals(a, b)) return true;
        if (a is null || b is null) return false;
        return (a with { Keyframes = [] }) == (b with { Keyframes = [] }) && a.Keyframes.SequenceEqual(b.Keyframes);
    }

    private static bool SameEffectCard(AgentEffectCard a, AgentEffectCard b) =>
        a.TurnId == b.TurnId && a.ChangeId == b.ChangeId && a.Path == b.Path && a.State == b.State &&
        SameEffect(a.Effect, b.Effect) && SameMotion(a.Motion, b.Motion);

    internal bool SameCard(AgentChatTurnRow other) => Turn == other.Turn && Number == other.Number && Collapsed == other.Collapsed &&
        FoldedStepsLabel == other.FoldedStepsLabel && FoldedStepsSpokenLabel == other.FoldedStepsSpokenLabel &&
        VisibleSteps.SequenceEqual(other.VisibleSteps) && FoldedSteps.SequenceEqual(other.FoldedSteps) &&
        Offers.SequenceEqual(other.Offers) && EditReason == other.EditReason && PlaybackReason == other.PlaybackReason &&
        ShowBulkActions == other.ShowBulkActions && HandUndoReasons.SequenceEqual(other.HandUndoReasons) && UndoActions.Count == other.UndoActions.Count &&
        UndoActions.Zip(other.UndoActions).All(pair => pair.First.Matches(pair.Second)) &&
        ClipCards.Count == other.ClipCards.Count && ClipCards.Zip(other.ClipCards).All(pair => pair.First.Matches(pair.Second)) &&
        EffectCards.Count == other.EffectCards.Count && EffectCards.Zip(other.EffectCards).All(pair => SameEffectCard(pair.First, pair.Second)) &&
        EffectUndoReasons.SequenceEqual(other.EffectUndoReasons) && UndoAllEffectsReason == other.UndoAllEffectsReason &&
        CanRedoEffectUndo == other.CanRedoEffectUndo && RetargetedEffectPaths.SequenceEqual(other.RetargetedEffectPaths) &&
        AdjustingEffectPath == other.AdjustingEffectPath && AdjustingEffectFaces.SequenceEqual(other.AdjustingEffectFaces) &&
        EffectTrackingProgress == other.EffectTrackingProgress && SkillDraft == other.SkillDraft && Learning == other.Learning;

    internal string Title => $"Turn {Number} · {(Turn.Summary.Length == 0 ? "Working…" : Turn.Summary)}";
    internal string? TurnPlaybackReason => AgentChatViewModel.FirstAppliedChange(Turn) is null ? "No applied changes remain." : PlaybackReason;
    internal string State => Turn.State switch
    {
        AgentTurnState.Partial => "partly undone",
        AgentTurnState.Stopped when Turn.IsPending => "pending",
        _ => Turn.State.ToString().ToLowerInvariant(),
    };

    internal string Agent => Turn.Connector is "codex" or "openai" ? "Codex" : "Claude";
}

internal sealed partial class AgentChatViewModel : ObservableObject
{
    private readonly Func<Project> project;
    private readonly Func<Project, string, bool> replaceProject;
    private readonly Func<Project, Project?> saveProposal;
    private readonly Func<string?> editReason;
    private readonly Func<string?> sendReason;
    private readonly Func<AgentOffer, string?> offerReason;
    private readonly Func<AgentOffer, CancellationToken, Task>? openOffer;
    private readonly Func<AgentSuggestions.Transcription?> transcribing;
    private readonly Func<int> duration;
    private readonly Func<MakeItBudget?> cap;
    private readonly Func<decimal, bool>? approveTopUp;
    private AgentChatSession? session;
    private long syncedSessionProjectRevision;
    private Project? presentedProject;
    private AgentChatNotice? localNotice;
    private string? aimResetNotice;
    private AgentChatSteps steps = AgentChatSteps.HideSuccessful;
    private bool buying;
    private bool purchasing;

    private readonly DataLocations? data;

    internal AgentChatViewModel(Func<Project> project, Func<Project, string, bool> replaceProject,
        Func<string?>? editReason = null, Func<AgentOffer, string?>? offerReason = null,
        Func<AgentOffer, CancellationToken, Task>? openOffer = null, Func<int>? duration = null,
        Func<AgentSuggestions.Transcription?>? transcribing = null, Func<MakeItBudget?>? cap = null,
        Func<string?>? sendReason = null, Func<decimal, bool>? approveTopUp = null,
        Func<Project, Project?>? saveProposal = null, DataLocations? data = null)
    {
        this.project = project;
        this.replaceProject = replaceProject;
        this.saveProposal = saveProposal ?? (next => replaceProject(next, "Chat proposal") ? project() : null);
        this.editReason = editReason ?? (() => null);
        this.sendReason = sendReason ?? this.editReason;
        this.offerReason = offerReason ?? (_ => null);
        this.openOffer = openOffer;
        this.duration = duration ?? (() => 0);
        this.transcribing = transcribing ?? (() => null);
        this.cap = cap ?? (() => null);
        this.approveTopUp = approveTopUp;
        this.data = data;
        Refresh();
    }

    internal AgentChatSteps Steps
    {
        get => steps;
        set { if (SetProperty(ref steps, value)) Refresh(); }
    }

    internal AgentChatSession? Session => session;
    internal IReadOnlyList<AgentChatTurnRow> Turns { get; private set; } = [];
    internal IReadOnlyList<AgentSuggestions.Chip> Chips { get; private set; } = [];
    private string? lastTrackingProgress;
    internal EditorViewModel? WorkspaceEditor
    {
        get => field;
        init
        {
            if (field is not null) field.AskClaudeChanged -= WorkspaceAskClaudeChanged;
            field = value;
            if (field is not null)
            {
                field.AskClaudeChanged += WorkspaceAskClaudeChanged;
                field.AgentChatPinnedTurnIds = () => PinnedTurnIds;
            }
            lastTrackingProgress = field?.EffectTrackingProgress;
            Refresh();
        }
    }

    private void WorkspaceAskClaudeChanged(object? sender, EventArgs args)
    {
        var next = WorkspaceEditor?.EffectTrackingProgress;
        if (next == lastTrackingProgress) return;
        lastTrackingProgress = next;
        Refresh();
    }
    internal Func<AgentSuggestions.WorkspaceAction, string?>? WorkspaceJobReason { get; init; }
    internal Func<AgentSuggestions.WorkspaceAction, Task>? RunWorkspaceJob { get; init; }

    private string? WorkspaceActionReason(AgentSuggestions.WorkspaceAction action)
    {
        if (WorkspaceEditor is not { } editor) return "Open an editable transcript first.";
        if (action.IsLocalEdit) return editor.WorkspaceEditReason(action);
        return WorkspaceJobReason is { } reason ? reason(action) : "This action isn't available here.";
    }

    private sealed record ShapeIdea(string Id, string Label, string? Prompt, string? Runs);
    private sealed record ShapeIdeas(string NoWordsReason, IReadOnlyList<ShapeIdea> Ideas);
    private static readonly Lazy<ShapeIdeas?> ShapeCatalog = new(LoadShapeIdeas);
    private static readonly Lazy<IReadOnlyDictionary<string, string>> SkillBindings = new(() =>
    {
        try { return SkillLibrary.SuggestionBindings(SharedResources.ResolveRoot()); }
        catch (VoxClipException) { return new Dictionary<string, string>(); }
    });

    private static ShapeIdeas? LoadShapeIdeas()
    {
        try
        {
            var path = Path.Combine(SharedResources.ResolveRoot(), "data", "agent-shape-chips.json");
            if (JsonNode.Parse(File.ReadAllText(path)) is not JsonObject catalog ||
                catalog["noWordsReason"] is not JsonValue reason || catalog["ideas"] is not JsonArray ideas) return null;
            return new(reason.GetValue<string>(), ideas.OfType<JsonObject>().Select(idea =>
                new ShapeIdea(idea["id"]!.GetValue<string>(), idea["label"]!.GetValue<string>(),
                    (string?)idea["prompt"], (string?)idea["runs"])).ToArray());
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or JsonException or InvalidOperationException or VoxClipException) { return null; }
    }

    private string? ShapeReason(ShapeIdeas catalog, Project current) => (WorkspaceEditor?.RecordingClock ?? ProjectClock.Build(current)).Words.Any(word => word.Kind == WordKind.Word)
        ? SendReason : catalog.NoWordsReason;

    internal string? ChipReason(AgentSuggestions.Chip chip)
    {
        if (AgentSuggestions.WorkspaceActions.FirstOrDefault(action => action.Id == chip.Id) is { } workspace)
            return WorkspaceActionReason(workspace);
        if (ShapeCatalog.Value is { } catalog && catalog.Ideas.Any(idea => idea.Id == chip.Id))
            return ShapeReason(catalog, project());
        return chip.Reason ?? SendReason;
    }

    internal string ChipTitle(AgentSuggestions.Chip chip) => chip.Id == AgentSuggestions.MakeItPostable.Id &&
        WorkspaceEditor is { } editor && editor.State?.ActiveClipId is { } clip && ChipReason(chip) is null
            ? editor.MakeItTitle(clip) : chip.Label;

    internal async Task UseChipAsync(AgentSuggestions.Chip chip, Func<AgentRequest, bool, Task> send)
    {
        if (ChipReason(chip) is not null) return;
        if (ShapeCatalog.Value?.Ideas.FirstOrDefault(idea => idea.Id == chip.Id)?.Runs is { } runName)
        {
            var binding = LoadSkills().Bind(runName);
            await send(new(chip.Prompt, [], Aim: CurrentAim, Skill: binding?.Skill), false);
            if (binding?.Notice is { } fallback) { localNotice = new(fallback); Refresh(); }
        }
        else if (AgentSuggestions.WorkspaceActions.FirstOrDefault(action => action.Id == chip.Id) is not { } workspace)
            await send(chip.Request(LoadSkills()) with { Aim = CurrentAim }, false);
        else if (workspace.IsLocalEdit)
        {
            WorkspaceEditor?.RunWorkspaceEdit(workspace);
            Refresh();
        }
        else if (RunWorkspaceJob is { } run) await run(workspace);
    }
    internal AgentChatNotice? Notice { get; private set; }
    internal AgentChatSession.Question? Question => OpenQuestions.FirstOrDefault()?.Question ?? (session?.Status as Status.Waiting)?.Question;
    /// <summary>The one inline spending-approval banner, derived from the session's state (#112).</summary>
    internal AgentChatApproval? Approval => session is null ? null : Activity.ApprovalBanner;
    /// <summary>The approval waiting work needs (#112).</summary>
    internal AgentChatApproval? NeededApproval => session is null ? null : Activity.NeededApproval;
    internal int PendingCount => Turns.Count(row => row.Turn.IsPending);
    internal bool IsRunning => session?.IsRunning == true || (dispatching && Approval is null && OpenQuestions.Count == 0 && Question is null);
    internal const string RunningEditReason = "Stop the running turn to change this proposal.";
    internal string? EditReason => editReason() ?? (IsRunning ? RunningEditReason : null);

    /// <summary>A card action on one change waits only for a request that could still publish over that change's clips; another
    /// clip's running turn doesn't block it (#110 under #112). Anything else waits for every running turn.</summary>
    internal string? CardEditReason(string turnId, string changeId) =>
        editReason() ?? (IsRunning && (session is not { } current || current.MayPublishOver(turnId, changeId)) ? RunningEditReason : null);
    internal string? SendReason => sendReason() ?? (session?.Status switch
    {
        Status.ApprovalRequired => "Approve this key for the thread to send.",
        // A check's Unavailable status counts only for the agent it checked, until a newer probe finds it ready (#112).
        Status.Unavailable unavailable when UnavailableIsCurrent && !ReferenceEquals(unavailable, supersededUnavailable) =>
            ConnectorReason(unavailable.Availability, ShownAgent),
        _ => null,
    });
    internal event EventHandler? Changed;

    // A newer successful probe of the agent supersedes the session's last Unavailable check (#112), so the composer lets the
    // next send through; its admission clears the status in the session.
    private Status? supersededUnavailable;

    internal void ConnectorReady()
    {
        if (session?.Status is not Status.Unavailable stale || ReferenceEquals(stale, supersededUnavailable)) return;
        supersededUnavailable = stale;
        Refresh();
    }

    internal void AttachSession(AgentChatSession next, string? activitySharedRoot = null)
    {
        if (session is not null)
        {
            session.OnChange = null;
            session.SaveProposal = null;
            session.BeforeStartAsync = null;
            if (!ReferenceEquals(session, next)) session.Close();
            session.MarkCut = null;
            session.PicturesCapped = null;
        }
        session = next;
        // The session reads these at each admission and step, never what the last send set (#112).
        session.ReadReviewLevel = () => ReadReviewLevel();
        session.ReadLiveContext = () => ReadLiveContext();
        session.UpdateProject(project());
        syncedSessionProjectRevision = session.ProjectRevision;
        session.SaveProposal = saveProposal;
        session.Learnings = Learnings?.Store;
        session.OnChange = SessionChanged;
        session.BeforeStartAsync = WaitToStartAsync;
        session.MarkCut = QueuedMarkCut;
        session.PicturesCapped = PicturesCapped;
        stepLabels = LoadStepLabels(activitySharedRoot);
        announcedActivityStep = null;
        announcedStatus = null;
        lastObservedTurn = next.Project.AgentThread?.Turns.LastOrDefault()?.Id;
        foreach (var turn in project().AgentThread?.Turns ?? [])
            foreach (var offer in turn.Offers) announcedOffers.Add((turn.Id, offer.Id));
        Refresh();
    }

    internal void UpdateProject()
    {
        var current = project();
        if (ReferenceEquals(current, presentedProject)) return;
        ValidateAim();
        if (effectRedo is { } redo && !SameProjectIgnoringScope(current, redo.From)) effectRedo = null;
        if (session is { } active)
        {
            active.UpdateProject(current);
            syncedSessionProjectRevision = active.ProjectRevision;
        }
        Refresh();
    }

    /// <summary>A queued message or steer went out without its mark because the marked frame was cut meanwhile (ADR-R48).</summary>
    private void QueuedMarkCut()
    {
        aimResetNotice = MarkCutNotice;
        Refresh();
    }

    /// <summary>More marked messages went out in one request than it carries pictures for (ADR-R48).</summary>
    private void PicturesCapped()
    {
        localNotice = new(PicturesCappedNotice);
        Refresh();
    }

    // The newest check this chat has looked at (#112).
    private long seenCheckSequence;

    private void SessionChanged()
    {
        if (session is not { } current) return;
        var next = current.Project;
        if (next.AgentThread?.Turns.LastOrDefault() is { State: AgentTurnState.Running } turn && turn.Id != lastObservedTurn)
        {
            lastObservedTurn = turn.Id;
            stopRequested = false;
        }
        if (current.Status is Status.Stopped) stopRequested = false;
        var projectChanged = current.ProjectRevision != syncedSessionProjectRevision;
        if (projectChanged)
        {
            syncedSessionProjectRevision = current.ProjectRevision;
            if (!ReferenceEquals(next, project()))
            {
                replaceProject(next, "Chat update");
                current.UpdateProject(project());
                syncedSessionProjectRevision = current.ProjectRevision;
            }
        }
        foreach (var paused in current.OpenQuestions) askedQuestions[paused.TurnId] = paused;
        var handedBack = current.TakeRefusedRequests();
        var refusalNotice = handedBack.Count > 0
            ? AddToQuote(handedBack.Select(item => new QuoteEntry(item.Key, item.Request, item.Reason, item.Sequence, item.QuestionTurnId, item.Question)))
            : null;
        // A turn that finishes while another clip's turn still runs saves the project: its learning shows then. A new check
        // may have changed what a learning's Allow and Approve read (#112).
        var checkedSince = current.LatestCheckSequence != seenCheckSequence;
        seenCheckSequence = current.LatestCheckSequence;
        if (current.Status is not Status.Running || projectChanged || checkedSince) RefreshLearnings();
        Refresh();
        ReleaseChatLeaseIfIdle();
        AnnounceActivityStep();
        AnnounceSessionChange(current);
        if (refusalNotice is not null) Announced?.Invoke(this, new(refusalNotice, "chat.message"));
    }

    internal const string LeaseBusyReason = "Another AI request on this project is still running. Try again when it finishes.";

    /// <summary>Takes the chat's lease for a page send, or refuses the request with the reason when another AI job holds it
    /// (#112), so a lease refusal never consumes the draft.</summary>
    internal bool TryBeginSend(AgentRequest request)
    {
        if (BeginChatLeaseUse()) return true;
        ShowRefusal(request, LeaseBusyReason);
        return false;
    }

    // The quote (#112, #114's Unsent with the whole request, its reason, and its own Edit and Dismiss). Invariant: every
    // request the chat didn't send and the composer didn't take back has exactly one entry, in the order the chat accepted
    // it. An entry leaves only through its own Edit, which moves the request whole into the composer, or its own Dismiss.
    // Memory only: nothing here is saved, and it takes none of the thread's capacity.
    //
    // An answer's entry is keyed by its question: a newer refused answer to the same question replaces it and is announced
    // each time. Any other entry is keyed by its acceptance and announced once.
    internal sealed record QuoteEntry(string Key, AgentRequest Request, string Reason, long Sequence, string? QuestionTurnId = null,
        string? Question = null);

    /// <summary>One quote row as shown: the entry and why its Edit is unavailable now, or null.</summary>
    internal sealed record AgentQuoteRow(QuoteEntry Entry, string? EditReason);

    internal const string EditBlockedReason = "Send or clear the composer first.";
    private int refusalsRestored;
    private readonly List<QuoteEntry> quote = [];
    private readonly HashSet<string> announcedQuote = new(StringComparer.Ordinal);
    // The questions this chat showed, by turn, so an answer refused after its question closed still carries it.
    private readonly Dictionary<string, AgentChatActivity.PausedQuestion> askedQuestions = new(StringComparer.Ordinal);
    private string? shownEditReason;

    /// <summary>What wasn't sent, one row per request, apart from the transient notice: Keep, Discard, edit results and
    /// errors never hide or clear it (#112).</summary>
    internal IReadOnlyList<AgentQuoteRow> QuoteRows { get; private set; } = [];

    // True when the composer holds nothing: no text, attachments, aim chip, skill or style kit.
    internal bool ComposerIsEmpty => string.IsNullOrWhiteSpace(Draft) && attachments.Count == 0 && Aim is null &&
        ChosenSkill is null && ChosenStyleKit is null;

    // The composer can take this request back: it holds nothing but, at most, the aim the request itself kept (#112).
    private bool ComposerTakes(AgentRequest request) => string.IsNullOrWhiteSpace(Draft) && attachments.Count == 0 &&
        (Aim is null || Aim == request.Aim) && ChosenSkill is null && ChosenStyleKit is null;

    /// <summary>Why a quote entry's Edit can't run now, or null (#112): the composer must hold no text, attachments, skill or
    /// kit. An aim chip alone doesn't block it; Edit replaces it with the entry's aim.</summary>
    internal string? QuoteEditReason => string.IsNullOrWhiteSpace(Draft) && attachments.Count == 0 && ChosenSkill is null &&
        ChosenStyleKit is null ? null : EditBlockedReason;

    // A composer change that enables or disables Edit refreshes the quote rows.
    private void RefreshEditIfChanged()
    {
        if (quote.Count > 0 && QuoteEditReason != shownEditReason) Refresh();
    }

    // A send, Run on or answer clears the line's transient notices; the quote has its own rows and stays (#112).
    private void ClearLocalNotice()
    {
        localNotice = null;
        aimResetNotice = null;
    }

    internal static string QuoteAnnouncement(QuoteEntry entry) => $"Not sent: “{entry.Request.Text}”. {entry.Reason}";

    /// <summary>#114's message for an answer whose question has ended, sent as a request of its own.</summary>
    internal static string AnswerMessage(string question, string answer) => $"You asked: “{question}” My answer: {answer}";

    // Adds entries to the quote in acceptance order and returns what to announce, or null when nothing new arrived.
    private string? AddToQuote(IEnumerable<QuoteEntry> entries)
    {
        List<string> said = [];
        foreach (var entry in entries)
        {
            refusalsRestored++;
            var index = quote.FindIndex(existing => existing.Key == entry.Key);
            if (index >= 0) quote[index] = entry;
            else quote.Add(entry);
            if (announcedQuote.Add(entry.Key) || entry.QuestionTurnId is not null) said.Add(QuoteAnnouncement(entry));
        }
        quote.Sort((left, right) => left.Sequence != right.Sequence ? left.Sequence.CompareTo(right.Sequence) : string.CompareOrdinal(left.Key, right.Key));
        return said.Count == 0 ? null : string.Join(" ", said);
    }

    // An answer whose question has ended comes back as a request that carries the question, as #114 sends it; an answer to a
    // question still open, and anything else, comes back as it was.
    private AgentRequest EditedRequest(QuoteEntry entry) =>
        entry is { QuestionTurnId: not null, Question: { } question } && session?.OpenQuestions.Any(paused => paused.AnswerKey == entry.Key) != true
            ? entry.Request with { Text = AnswerMessage(question, entry.Request.Text) }
            : entry.Request;

    // Puts a request back into the composer whole: text, attachments, aim, skill or kit.
    private void PutInComposer(AgentRequest request)
    {
        var generated = request.Skill is { } skill ? $"/{skill.Name}"
            : request.StyleKit is { } kit ? $"Apply @{kit.MentionName()}." : null;
        Draft = request.Text == generated ? "" : request.Text;
        attachments.Clear();
        attachments.AddRange(request.Context);
        Aim = request.Aim;
        ChosenSkill = request.Skill;
        ChosenStyleKit = request.StyleKit;
    }

    /// <summary>Moves an entry's request whole into the composer and removes the entry (#112). It does nothing while
    /// <see cref="QuoteEditReason"/> is set.</summary>
    internal bool EditQuoted(string key)
    {
        if (QuoteEditReason is not null || quote.FindIndex(item => item.Key == key) is var index && index < 0) return false;
        var entry = quote[index];
        quote.RemoveAt(index);
        announcedQuote.Remove(entry.Key);
        var moved = EditedRequest(entry);
        PutInComposer(moved);
        Refresh();
        // Focus goes to the composer with it, and the move is said (#112).
        Announced?.Invoke(this, new(EditedAnnouncement(moved.Text), "chat.message"));
        return true;
    }

    /// <summary>Removes one entry from the quote; the others and the composer stay as they are (#112). Focus goes to the next
    /// entry's Edit (<see cref="QuoteFocusKey"/>), or to the composer after the last one, and the dismissal is said.</summary>
    internal bool DismissQuoted(string key)
    {
        if (quote.FindIndex(item => item.Key == key) is var index && index < 0) return false;
        var entry = quote[index];
        quote.RemoveAt(index);
        announcedQuote.Remove(key);
        QuoteFocusKey = index < quote.Count ? quote[index].Key : null;
        Refresh();
        Announced?.Invoke(this, new(DismissedAnnouncement(entry.Request.Text), "chat.message"));
        return true;
    }

    /// <summary>The quote entry whose Edit takes focus after the last Dismiss, or null for the composer (#112).</summary>
    internal string? QuoteFocusKey { get; private set; }

    internal static string EditedAnnouncement(string text) => $"Moved to the composer: “{text}”.";
    internal static string DismissedAnnouncement(string text) => $"Dismissed: “{text}”.";

    internal void Refresh()
    {
        if (WorkspaceEditor is { } editor) editor.AgentChatRunning = IsRunning;
        if (effectAdjustment is not null && AdjustingEffectCard is null) ClearEffectAdjustmentState();
        var current = project();
        var sameProject = ReferenceEquals(presentedProject, current);
        RefreshReview(current);
        presentedProject = current;
        var turns = (current.AgentThread?.Turns ?? []).Where(turn => turn.State != AgentTurnState.Queued).ToArray();
        var previousRows = Turns.ToDictionary(row => row.Turn.Id);
        var bulkTurnId = turns.Count(turn => turn.IsPending) > 1 ? turns.Last(turn => turn.IsPending).Id : null;
        Turns = turns.Select((turn, index) =>
        {
            var previous = previousRows.GetValueOrDefault(turn.Id);
            var next = Present(turn, index, turns.Length, turn.Id == bulkTurnId, sameProject ? previous : null);
            return previous is not null && next.SameCard(previous) ? previous : next;
        }).ToArray();
        var chips = AgentSuggestions.Chips(new(current, duration(), Transcribing: transcribing(), Next: session?.Next), SkillBindings.Value).ToList();
        if (ShapeCatalog.Value is { } catalog)
        {
            var reason = ShapeReason(catalog, current);
            var library = LoadSkills();
            chips.AddRange(catalog.Ideas.Select(idea =>
            {
                var skill = idea.Runs is { } run ? library.Bind(run)?.Skill : null;
                return new AgentSuggestions.Chip(idea.Id, skill is null ? idea.Label : $"{idea.Label} · {skill.Name}",
                    idea.Prompt ?? idea.Label, reason is null, reason, skill?.Name);
            }));
        }
        foreach (var action in AgentSuggestions.WorkspaceActions)
        {
            var chip = action.Chip(WorkspaceActionReason(action));
            var index = chips.FindIndex(existing => existing.Id == chip.Id);
            if (index >= 0) chips[index] = chip;
            else chips.Add(chip);
        }
        Chips = chips;
        AgentChatNotice? sessionNotice = session?.Status switch
        {
            Status.Budget limit => new($"Stopped after {limit.Steps} steps. What's done is pending.", "Continue"),
            Status.Stopped => new("Stopped. What Claude proposed is pending."),
            Status.Failed failure => new(failure.Message.Replace("claude-code", "Claude Code", StringComparison.Ordinal)
                .Replace("codex", "Codex", StringComparison.Ordinal), "Try Again"),
            Status.ModelUnavailable failure => new($"{failure.Model} isn't available. Pick another in the agent menu. Your project and paid output are intact.", "AI Settings…"),
            null when turns.LastOrDefault()?.State == AgentTurnState.Stopped => new("Stopped when VoxClip quit. What it proposed is still pending."),
            _ => null,
        };
        Notice = localNotice ?? sessionNotice ?? (aimResetNotice is { } reset ? new(reset) : null);
        shownEditReason = QuoteEditReason;
        QuoteRows = quote.Select(entry => new AgentQuoteRow(entry, shownEditReason)).ToArray();
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private AgentChatTurnRow Present(AgentTurn turn, int index, int count, bool showBulkActions, AgentChatTurnRow? sameProjectRow)
    {
        var displaySteps = Compact && steps == AgentChatSteps.Show ? AgentChatSteps.HideSuccessful : steps;
        var finished = turn.CompletedAt is not null;
        var visible = displaySteps == AgentChatSteps.Show ? turn.Steps : turn.Steps.Where(step => !step.Ok && (displaySteps == AgentChatSteps.Hide || !finished)).ToArray();
        var folded = displaySteps == AgentChatSteps.HideSuccessful ? turn.Steps.Where(step => finished || step.Ok).ToArray() : [];
        var elapsed = turn.CompletedAt is { } completedAt ? Seconds(completedAt - turn.CreatedAt) : folded.Sum(step => (long)step.Ms) / 1000;
        var label = folded.Length == 0 ? null : StepSummary(folded.Length, elapsed);
        var spoken = folded.Length == 0 ? null : $"{StepCount(folded.Length)}, {SpokenTime(elapsed)}";
        var clipCards = ClipCardsFor(turn);
        var effectCards = AgentEffectCard.ForTurn(turn, project());
        var collapsed = index < count - 1 && !turn.IsPending && clipCards.Length == 0 && effectCards.Length == 0 && turn.Steps.All(step => step.Ok) && turn.Offers.All(offer => offer.State != AgentOfferState.Offered);
        var edit = EditReason;
        var undo = sameProjectRow is not null && sameProjectRow.EditReason == edit ? sameProjectRow.UndoActions :
            [UndoAction(turn.Id), .. turn.Changes.Select(change => change.State == AgentChangeState.Undone ? new ReviewUndo("Redo", edit) : UndoAction(turn.Id, change.Id))];
        var handUndo = sameProjectRow is not null && sameProjectRow.EditReason == edit ? sameProjectRow.HandUndoReasons :
            turn.Events.Select((item, eventIndex) => item.Kind == AgentEventKind.Hand ? HandUndoReason(turn.Id, eventIndex, item) : null).ToArray();
        var adjusting = AdjustingEffectCard;
        var adjustingPath = adjusting?.TurnId == turn.Id ? adjusting.Path : null;
        IReadOnlyList<AskClaudeDetection> adjustingFaces = adjustingPath is not null ? EffectFaces : [];
        var effectUndoReasons = sameProjectRow is not null && sameProjectRow.EditReason == edit
            ? sameProjectRow.EffectUndoReasons
            : effectCards.Select(card => EffectUndoReason([card])).ToArray();
        var activeEffects = effectCards.Where(card => card.ActionReason is null).ToArray();
        var undoAllEffectsReason = sameProjectRow is not null && sameProjectRow.EditReason == edit
            ? sameProjectRow.UndoAllEffectsReason
            : effectCards.Length > 1 ? EffectUndoReason(activeEffects) : null;
        var retargetedEffects = effectCards.Where(HasRetargetedEffect).Select(card => card.Path).ToArray();
        var trackingProgress = adjustingPath is not null ? WorkspaceEditor?.EffectTrackingProgress : null;
        return new(turn, index + 1, collapsed, visible, folded, label, spoken, turn.Offers.Select(PresentOffer).ToArray(), edit, PlaybackReason(), showBulkActions, undo, handUndo, clipCards, effectCards, effectUndoReasons, undoAllEffectsReason, CanRedoEffectUndoFor(turn.Id), retargetedEffects, adjustingPath, adjustingFaces, trackingProgress)
        { SkillDraft = SkillDraftRow(turn), Learning = Learnings?.Line(project().Id, turn) };
    }

    private AgentChatOfferRow PresentOffer(AgentOffer offer)
    {
        if (!decimal.TryParse(offer.QuoteUSD, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var quote))
            return new(offer, offer.Label, "The price couldn't be read. Ask Chat for a new offer.");
        var budget = cap();
        var label = $"{offer.Label} · {Dollars(quote)}" + (budget is { } funds ? $" · {Dollars(funds.Remaining)} left" : "");
        var reason = offer.State != AgentOfferState.Offered ? offer.State.ToString() :
            EditReason ?? (buying || purchasing ? "Finish the current offer first." : null) ??
            (offer.Target is not { } target || !project().Edits.Clips.Any(clip => clip.Id == target) ? "The clip for this offer isn't here anymore." : null) ??
            (openOffer is null ? "This purchase isn't available here." : offerReason(offer));
        if (reason is null && budget is { } available && quote > available.Remaining)
            return new(offer, label, $"{Dollars(available.Remaining)} is left of this video's {Dollars(available.Cap)} cap. The free track stays.",
                approveTopUp is not null && available.Cap > 0 && CanTopUp() ? Math.Ceiling((quote - available.Remaining) * 100) / 100 : null);
        return new(offer, label, reason);
    }

    internal async Task ContinueOfferAsync(AgentOffer offer, decimal amount, CancellationToken ct)
    {
        var current = FindOffer(offer.Id);
        if (current != offer || PresentOffer(offer).TopUpUSD != amount) return;
        if (approveTopUp?.Invoke(amount) == true) await BuyAsync(offer, ct);
        else SetNotice("Finish the current paid step before approving more.");
    }

    private AgentOffer? FindOffer(string id) => project().AgentThread?.Turns.SelectMany(turn => turn.Offers)
        .FirstOrDefault(candidate => candidate.Id == id);

    internal static (int First, int Last, string Text)? VoiceOfferSelection(Project project, AgentOffer offer)
    {
        if (offer.Kind is not (AgentOfferKind.Revoice or AgentOfferKind.LipSync) || offer.Words is not { Count: > 0 } ids ||
            project.Transcript?.Words is not { } words || project.Edits.Clips.FirstOrDefault(clip => clip.Id == offer.Target) is not { } clip)
            return null;
        var wanted = ids.ToHashSet(StringComparer.Ordinal);
        var positions = Enumerable.Range(0, words.Count).Where(index => wanted.Contains(words[index].Id)).ToArray();
        if (positions.Length != wanted.Count || clip.PlayPartIndices(words)?.Any(part => part.Start <= positions[0] && part.End >= positions[^1]) != true)
            return null;
        var passage = words.Skip(positions[0]).Take(positions[^1] - positions[0] + 1).Where(word => word.Kind == WordKind.Word).ToArray();
        if (!wanted.SetEquals(passage.Select(word => word.Id))) return null;
        return (positions[0], positions[^1], offer.Brief ?? string.Join(" ", passage.Select(word => word.Text)));
    }

    internal async Task BuyAsync(AgentOffer offer, CancellationToken ct = default)
    {
        var current = FindOffer(offer.Id);
        if (current != offer || PresentOffer(offer).Reason is not null || openOffer is null) return;
        buying = true;
        localNotice = null;
        Refresh();
        try { await openOffer(current, ct); }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception) { localNotice = new("Couldn't open the offer. Your project and paid output are intact."); }
        finally { buying = false; Refresh(); }
    }

    internal const string PurchaseCapRefusalCopy = "The price or remaining cap changed. Nothing was bought.";

    internal Task<bool> PurchaseOfferAsync(AgentOffer offer, decimal approved,
        Func<CancellationToken, Task<AgentOffers.Receipt?>> purchase, CancellationToken ct,
        bool useRewriteBatchPrice = false) => PurchaseOfferAsync(offer, approved, (token, _) => purchase(token), ct, useRewriteBatchPrice);

    internal async Task<bool> PurchaseOfferAsync(AgentOffer offer, decimal approved,
        Func<CancellationToken, Action<decimal>, Task<AgentOffers.Receipt?>> purchase, CancellationToken ct,
        bool useRewriteBatchPrice = false, Action<string>? reportCapRefusal = null, Action? onRecorded = null)
    {
        var snapshot = project();
        var continuingRewrite = useRewriteBatchPrice && offer.Kind is (AgentOfferKind.Revoice or AgentOfferKind.LipSync);
        var current = FindOffer(offer.Id);
        if (purchasing || ct.IsCancellationRequested || EditReason is not null || current is null ||
            (continuingRewrite
                ? (current.State is not (AgentOfferState.Offered or AgentOfferState.Bought) || current with { State = offer.State, AssetId = offer.AssetId } != offer)
                : (current != offer || current.State != AgentOfferState.Offered)) ||
            !snapshot.Edits.Clips.Any(clip => clip.Id == offer.Target) || snapshot.AgentThread is null) return false;
        if ((!continuingRewrite && (!decimal.TryParse(offer.QuoteUSD, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var quote) || approved > quote)) ||
            cap()?.ReservePurchase(approved) is not { } reservation)
        {
            SetNotice(PurchaseCapRefusalCopy);
            reportCapRefusal?.Invoke(PurchaseCapRefusalCopy);
            return false;
        }

        purchasing = true;
        try
        {
            Refresh();
            AgentOffers.Receipt? receipt = null;
            decimal? charged = null;
            var recorded = false;
            try
            {
                receipt = await purchase(ct, amount =>
                {
                    reservation.Capture(amount);
                    charged = (charged ?? 0) + amount;
                });
            }
            finally
            {
                if (charged is { } accepted) receipt = new(receipt?.AssetId, accepted);
                if (receipt is { ChargeUSD: >= 0 })
                {
                    if (charged is null) reservation.Settle(receipt.ChargeUSD);
                    var live = project();
                    if (live.Id == snapshot.Id && live.AgentThread?.Id == snapshot.AgentThread.Id)
                    {
                        var next = AgentOffers.RecordPurchase(live, current, receipt, DateTimeOffset.UtcNow, continuingRewrite);
                        recorded = !ReferenceEquals(live, next) && replaceProject(next, "Chat purchase");
                        if (recorded) onRecorded?.Invoke();
                    }
                }
            }
            return recorded;
        }
        finally { reservation.Dispose(); purchasing = false; Refresh(); }
    }

    internal void SetNotice(string? text, string? action = null)
    {
        localNotice = text is null ? null : new(text, action);
        Refresh();
    }

    internal Task SendAsync(string text, CancellationToken ct = default)
    {
        ValidateAim();
        return SendAsync(new AgentRequest(text, [], CurrentAim), ct: ct);
    }

    internal Task SendAsync(AgentRequest request, bool steer = false, CancellationToken ct = default, bool startsNewTurn = false, Action? onAccepted = null)
    {
        if (SendReason is not null || string.IsNullOrWhiteSpace(request.Text) || session is not { } current) return Task.CompletedTask;
        request = request with { Text = request.Text.Trim() };
        // The whole refusal: a request the chat took as an answer comes back as that answer (#112).
        Task<AgentChatSession.Refusal?> SendRequest() => current.SubmitAsync(request, ct, startsNewTurn, onAccepted is null ? null : () =>
        {
            onAccepted();
            current.UpdateProject(project());
        });
        ClearLocalNotice();
        if (dispatching || current.IsRunning)
        {
            Refresh();
            var refusalsBefore = refusalsRestored;
            var queued = steer ? current.SubmitSteerAsync(request, ct) : SendRequest();
            // A refused send or steer returns at once with its reason, so it never reads as queued.
            if (queued.IsCompletedSuccessfully && queued.Result is { } refusal)
            {
                ShowRefusal(request, refusal.Reason, refusal.Answer);
                return Task.CompletedTask;
            }
            // Its preflight may already have refused it into the quote while the send ran.
            if (refusalsRestored == refusalsBefore) Announced?.Invoke(this, new("Message queued.", "chat.message"));
            return ShowRefusalAsync(request, queued);
        }
        return DispatchAsync(() => ShowRefusalAsync(request, SendRequest()));
    }

    private async Task ShowRefusalAsync(AgentRequest request, Task<AgentChatSession.Refusal?> sending)
    {
        if (await sending is { } refusal) ShowRefusal(request, refusal.Reason, refusal.Answer);
    }

    // An answer to turnId's question with the whole refusal (#112); a question that closed meanwhile is named from what this
    // chat showed.
    private async Task<AgentChatSession.Refusal?> SubmitAnswerAsync(AgentChatSession current, string turnId, AgentRequest request,
        CancellationToken ct) =>
        await current.SubmitAnswerAsync(turnId, request, ct) is { } refusal ? refusal with { Answer = refusal.Answer ?? ShownAnswer(turnId) } : null;

    private AgentChatSession.AnswerIdentity? ShownAnswer(string turnId) =>
        askedQuestions.TryGetValue(turnId, out var shown) ? new(turnId, shown.AnswerKey, shown.Question.Text, AskingAim(turnId)) : null;

    // A refusal the chat returned rather than recorded (#112): the request goes back into the composer when it holds nothing
    // but, at most, the request's own aim, and into the quote otherwise; either way its reason shows on the line and is
    // announced every time. An answer is keyed by its question and keeps the asking turn's aim, so a composer chip pointing
    // elsewhere quotes it rather than taking it back as a fresh message.
    private void ShowRefusal(AgentRequest request, string refusal, AgentChatSession.AnswerIdentity? answer = null)
    {
        var sequence = request.Acceptance ?? session?.NextSequence() ?? quote.Count + 1;
        var entry = answer is { } identity
            ? new QuoteEntry(identity.Key, request with { Aim = identity.Aim ?? request.Aim }, refusal, sequence, identity.TurnId,
                identity.Question.Length == 0 ? null : identity.Question)
            : new QuoteEntry("refused-" + sequence.ToString(System.Globalization.CultureInfo.InvariantCulture), request, refusal, sequence);
        string said;
        if (ComposerTakes(entry.Request))
        {
            refusalsRestored++;
            PutInComposer(EditedRequest(entry));
            said = refusal;
        }
        else
        {
            AddToQuote([entry]);
            said = QuoteAnnouncement(entry);
        }
        localNotice = new(refusal);
        aimResetNotice = null;
        Refresh();
        Announced?.Invoke(this, new(said, "chat.message"));
    }

    // The aim of the turn that asked turnId's question: its request's own, else the clip it ran on.
    private AgentAim? AskingAim(string turnId) =>
        project().AgentThread?.Turns.FirstOrDefault(turn => turn.Id == turnId)?.Request.Aim
        ?? (session?.OpenQuestions.FirstOrDefault(paused => paused.TurnId == turnId)?.Scope.TargetClipId is { } clip ? AgentAim.Clip(clip) : null);

    internal bool NeedsResumeQueued => session?.NeedsResume ??
        (project().AgentThread?.Turns.Any(turn => turn.State == AgentTurnState.Queued) == true);

    internal bool RemoveQueued(string id)
    {
        if (session is { } active) return active.RemoveQueued(id);
        var current = project();
        if (current.AgentThread?.Turns.Any(turn => turn.Id == id && turn.State == AgentTurnState.Queued) != true)
            return false;
        var updated = AgentTurns.RemoveQueued(current, id, PinnedTurnIds);
        if (!replaceProject(updated, "Remove queued request")) return false;
        Refresh();
        return true;
    }

    /// <summary>Run on (#112): runs the saved queue on the agent its header named. It carries that agent's binding, so a
    /// change since is refused, said on the composer line, and the header shows the new agent.</summary>
    internal Task ResumeQueuedAsync(string? binding = null, CancellationToken ct = default)
    {
        if (SendReason is not null || session is not { } active || !active.NeedsResume) return Task.CompletedTask;
        ClearLocalNotice();
        // Stopped work may still be unwinding in the current dispatch: the release reaches the session now, as a parallel send
        // does, and that dispatch waits for what it starts.
        if (dispatching)
        {
            if (active.ResumeQueued(binding) is { } refused) localNotice = new(refused);
            // It released newly authorized work: the composer's Stop and Escape reach it again. A refused click changes nothing.
            else stopRequested = false;
            Refresh();
            return Task.CompletedTask;
        }
        return DispatchAsync(async () =>
        {
            if (active.ResumeQueued(binding) is { } refusal)
            {
                localNotice = new(refusal);
                Refresh();
                return;
            }
            await active.WaitUntilIdleAsync(ct);
        });
    }

    internal void Stop(string turnId) => session?.Stop(turnId);

    /// <summary>Stops a turn paused on its question: it ends, keeps its transcript and frees its slot for the next request.</summary>
    internal void StopQuestion(string turnId, string scopeLabel)
    {
        if (session is not { } active || !active.OpenQuestions.Any(paused => paused.TurnId == turnId)) return;
        active.Stop(turnId);
        Refresh();
        Announced?.Invoke(this, new($"Stopped {scopeLabel}.", "chat.message"));
    }

    internal const string WaitingForLeaseReason = "Waiting for the current AI job to finish before answering.";
    internal const string WaitingToStartReason = "Waiting for the current AI job to finish before starting.";
    private readonly HashSet<string> waitingLeaseAnswers = new(StringComparer.Ordinal);
    private CancellationTokenSource? leaseWaitCts;

    // The chat's hold on the project's one AI lease (ai.md §16.12). Every chat start takes it or waits for it inline,
    // however it started (send, queue, budget, answer, resume). The chat keeps it while a request starts or runs, or a
    // page action uses it, and gives it back when the chat goes idle.
    private readonly object chatLeaseGate = new();
    private IDisposable? chatLease;
    private int chatLeaseUsers;
    private int startsWaitingForLease;

    internal bool HoldsChatLease { get { lock (chatLeaseGate) return chatLease is not null; } }

    // Takes the project's AI lease for this chat, or confirms the chat already holds it. True when no lease applies.
    private bool TryHoldChatLease()
    {
        if (WorkspaceEditor?.LlmRuns is not { } runs) return true;
        lock (chatLeaseGate) if (chatLease is not null) return true;
        var lease = runs.TryAcquire();
        lock (chatLeaseGate)
        {
            if (lease is null) return chatLease is not null;
            if (chatLease is null) { chatLease = lease; return true; }
        }
        lease.Dispose();
        return true;
    }

    // A page action (send, approval, resume) uses the chat's lease while it runs. False when another AI job holds it.
    internal bool BeginChatLeaseUse()
    {
        lock (chatLeaseGate) chatLeaseUsers++;
        if (TryHoldChatLease()) return true;
        EndChatLeaseUse();
        return false;
    }

    internal void EndChatLeaseUse()
    {
        lock (chatLeaseGate) chatLeaseUsers = Math.Max(0, chatLeaseUsers - 1);
        ReleaseChatLeaseIfIdle();
    }

    // Gives the lease back once the chat is idle and no page action or dispatch uses it. An open question keeps it, as on
    // main, so another AI job can't take the project meanwhile (#112).
    private void ReleaseChatLeaseIfIdle(bool force = false)
    {
        IDisposable? release;
        lock (chatLeaseGate)
        {
            if (chatLease is null || !force && (chatLeaseUsers > 0 || dispatching || session?.IsRunning == true || Busy)) return;
            release = chatLease;
            chatLease = null;
        }
        release.Dispose();
    }

    // Core runs this before each request's preflight: the start takes the chat's lease or waits for it inline.
    private async Task WaitToStartAsync(CancellationToken ct)
    {
        if (TryHoldChatLease() || WorkspaceEditor?.LlmRuns is not { } runs) return;
        Interlocked.Increment(ref startsWaitingForLease);
        localNotice = new(WaitingToStartReason);
        aimResetNotice = null;
        Refresh();
        try { await WaitForChatLeaseAsync(runs, ct); }
        finally
        {
            if (Interlocked.Decrement(ref startsWaitingForLease) == 0 && localNotice?.Text == WaitingToStartReason) localNotice = null;
            Refresh();
        }
    }

    internal string? QuestionWaitReason(string? turnId) =>
        turnId is not null && waitingLeaseAnswers.Contains(turnId) ? WaitingForLeaseReason : null;

    internal Task AnswerQuestionAsync(string turnId, string answer, CancellationToken ct = default) =>
        AnswerQuestionWithLeaseAsync(turnId, answer, null, null, ct);

    internal async Task AnswerQuestionWithLeaseAsync(string turnId, string answer,
        Action? onLeaseAcquired, Action? onLeaseReleased, CancellationToken ct = default)
    {
        if (SendReason is not null || string.IsNullOrWhiteSpace(answer) || session is not { } current) return;
        var request = new AgentRequest(answer.Trim(), [], CurrentAim);
        // Refused at once when its question closed meanwhile: the answer goes back to the composer or the quote (#112).
        // Answering from the card never touches the question's quote entry.
        if (!current.OpenQuestions.Any(paused => paused.TurnId == turnId))
        {
            ShowRefusal(request, AgentChatSession.QuestionClosedReason, ShownAnswer(turnId));
            return;
        }
        // An answer skips the lease only while this chat holds it, not because another request is starting or running.
        if (HoldsChatLease)
        {
            ClearLocalNotice();
            if (dispatching || current.IsRunning) await ShowRefusalAsync(request, SubmitAnswerAsync(current, turnId, request, ct));
            else await DispatchAsync(() => ShowRefusalAsync(request, SubmitAnswerAsync(current, turnId, request, ct)));
            return;
        }
        if (WorkspaceEditor?.LlmRuns is not { } runs)
        {
            ClearLocalNotice();
            await DispatchAsync(() => ShowRefusalAsync(request, SubmitAnswerAsync(current, turnId, request, ct)));
            return;
        }
        if (!waitingLeaseAnswers.Add(turnId)) return;
        CancellationTokenSource? linked = null;
        var used = false;
        try
        {
            lock (chatLeaseGate) chatLeaseUsers++;
            used = true;
            if (!TryHoldChatLease())
            {
                localNotice = new(WaitingForLeaseReason);
                aimResetNotice = null;
                Refresh();
                leaseWaitCts ??= new();
                linked = CancellationTokenSource.CreateLinkedTokenSource(ct, leaseWaitCts.Token);
                await WaitForChatLeaseAsync(runs, linked.Token);
            }
            if (!ReferenceEquals(session, current) || SendReason is not null) return;
            waitingLeaseAnswers.Remove(turnId);
            if (localNotice?.Text == WaitingForLeaseReason) localNotice = null;
            aimResetNotice = null;
            onLeaseAcquired?.Invoke();
            try
            {
                await DispatchAsync(() => ShowRefusalAsync(request, SubmitAnswerAsync(current, turnId, request, ct)));
            }
            finally
            {
                used = false;
                EndChatLeaseUse();
                onLeaseReleased?.Invoke();
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested || leaseWaitCts?.IsCancellationRequested == true) { }
        finally
        {
            if (used) EndChatLeaseUse();
            linked?.Dispose();
            var removed = waitingLeaseAnswers.Remove(turnId);
            if (removed && waitingLeaseAnswers.Count == 0 && localNotice?.Text == WaitingForLeaseReason) localNotice = null;
            if (removed) Refresh();
        }
    }

    // Waits until this chat holds the project's AI lease. A cancellation throws, like any preflight wait.
    private async Task WaitForChatLeaseAsync(ProjectLlmRuns runs, CancellationToken ct)
    {
        while (true)
        {
            ct.ThrowIfCancellationRequested();
            if (TryHoldChatLease()) return;
            var changed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            void OnChanged(object? sender, EventArgs args) => changed.TrySetResult();
            runs.Changed += OnChanged;
            try
            {
                if (TryHoldChatLease()) return;
                using var registration = ct.Register(() => changed.TrySetCanceled(ct));
                await changed.Task;
            }
            finally { runs.Changed -= OnChanged; }
        }
    }

    internal Task WaitUntilIdleAsync(CancellationToken ct = default) => session?.WaitUntilIdleAsync(ct) ?? Task.CompletedTask;

    // Try Again resends the request whose run failed (#112), not the last one seen running. It is a new send, so it drops the
    // failed attempt's acceptance and takes a fresh place in the quote.
    internal Task RetryAsync(CancellationToken ct) => SendReason is null && session is { } active && active.FailedRequest is { } failed &&
        failed with { Acceptance = null } is var request
        ? DispatchAsync(() => ShowRefusalAsync(request, active.SubmitAsync(request, ct))) : Task.CompletedTask;
    internal Task ContinueAsync(CancellationToken ct) => SendReason is null && session is { } active
        ? DispatchAsync(() => active.ResumeAsync(ct: ct)) : Task.CompletedTask;
    // An approval click goes straight to the session, as on Mac: it applies to the thread, so another clip's check or a
    // dispatch waiting for idle never drops it. Each start the answer launches takes the chat's lease itself.
    internal async Task RespondAsync(AgentChatApproval approval, bool allow, CancellationToken ct)
    {
        // Allow carries the binding the banner showed: when the agent changed since, it is refused, the hold ends and the
        // reason shows on the composer line (#112).
        if (session is not { } active) return;
        try
        {
            if (await active.RespondAsync(approval, allow, ct) is { } refusal) localNotice = new(refusal);
        }
        finally { Refresh(); ReleaseChatLeaseIfIdle(); }
    }

    internal void Keep(string turnId) => Edit("Keep turn", current => AgentTurns.Keep(current, turnId, pinned: PinnedTurnIds));

    private static bool SameProjectIgnoringScope(Project a, Project b) =>
        ReferenceEquals(a, b) || (a with { Edits = a.Edits with { ActiveClipId = b.Edits.ActiveClipId } }) == b;

    private (string TurnId, Project From, Project To)? effectRedo;
    internal bool CanRedoEffectUndo => EditReason is null && effectRedo is { } redo && SameProjectIgnoringScope(project(), redo.From);
    internal bool CanRedoEffectUndoFor(string turnId) => CanRedoEffectUndo && effectRedo?.TurnId == turnId;
    internal event Action<AgentEffectCard>? EffectPlayRequested;

    internal void PlayEffect(AgentEffectCard card)
    {
        if (PlaybackReason() is not null || AgentEffectCard.Actionable(project(), card) is not { } live) return;
        if (ComparingBefore) SetBefore(false);
        EffectPlayRequested?.Invoke(live);
    }

    internal string? EffectPlayReason(AgentEffectCard card) => card.ActionReason ?? PlaybackReason();
    internal string? EffectEditReason(AgentEffectCard card) => card.ActionReason ?? EditReason;
    internal string? EffectUndoReason(IReadOnlyList<AgentEffectCard> cards)
    {
        if (EditReason is { } edit) return edit;
        if (cards.Count == 0) return "No effects from this turn can be undone.";
        if (cards.Select(card => card.ActionReason).FirstOrDefault(reason => reason is not null) is { } blocked) return blocked;
        try { _ = AgentTurns.UndoEffects(project(), cards); return null; }
        catch (AgentTurnException error) { return UndoReason(error); }
    }

    internal void KeepEffect(AgentEffectCard card) => Edit($"Keep {card.Title}", current => AgentTurns.KeepEffect(current, card, pinned: PinnedTurnIds));
    internal void UndoEffect(AgentEffectCard card) => UndoEffects(card.TurnId, [card], $"Undo {card.Title}");

    internal void UndoAllEffects(string turnId)
    {
        var before = project();
        if (before.AgentThread?.Turns.FirstOrDefault(turn => turn.Id == turnId) is not { } turn) return;
        var cards = AgentEffectCard.ForTurn(turn, before).Where(card => card.ActionReason is null).ToArray();
        if (cards.Length == 0) return;
        UndoEffects(turnId, cards, "Undo all effects");
    }

    private void UndoEffects(string turnId, IReadOnlyList<AgentEffectCard> cards, string name)
    {
        if (cards.Count == 0) return;
        if (effectAdjustment is { } adjusting && cards.Any(card => card.TurnId == adjusting.TurnId && card.Path == adjusting.Path))
            ClearEffectAdjustmentState();
        Edit(name, current => AgentTurns.UndoEffects(current, cards, pinned: PinnedTurnIds),
            afterEdit: (before, after) => effectRedo = (turnId, after, before));
    }

    internal void RedoEffectUndo()
    {
        if (!CanRedoEffectUndo || effectRedo is not { } redo) return;
        effectRedo = null;
        var scope = project().Edits.ActiveClipId;
        var restored = scope is null || redo.To.Edits.Clips.Any(clip => clip.Id == scope)
            ? redo.To with { Edits = redo.To.Edits with { ActiveClipId = scope } }
            : redo.To;
        Edit("Redo effects", _ => restored);
    }

    internal void KeepAll() => Edit("Keep all turns", current => AgentTurns.KeepAll(current, pinned: PinnedTurnIds));
    internal void Undo(string turnId, string? changeId = null, bool confirmed = false) => Edit("Undo turn change",
        current => AgentTurns.Undo(current, AgentTurns.PlanUndo(current, turnId, changeId), confirmed, pinned: PinnedTurnIds));
    internal void Redo(string turnId, string changeId) => Edit("Redo turn change", current => AgentTurns.Redo(current, turnId, changeId, pinned: PinnedTurnIds));

    internal void UndoHandEdit(string turnId, int eventIndex, AgentEvent item) => Edit($"Undo {item.UndoName}",
        current => AgentTurns.UndoHandEdit(current, turnId, eventIndex, item, PinnedTurnIds));

    internal string? HandUndoReason(string turnId, int eventIndex, AgentEvent item)
    {
        if (EditReason is { } reason) return reason;
        try { _ = AgentTurns.UndoHandEdit(project(), turnId, eventIndex, item); return null; }
        catch (AgentTurnException error) { return UndoReason(error); }
    }

    internal void UndoAll() => Edit("Undo all turns", current =>
    {
        foreach (var turn in (current.AgentThread?.Turns ?? []).Reverse())
        {
            if (!turn.IsPending) continue;
            var live = current.AgentThread!.Turns.First(item => item.Id == turn.Id);
            if (live.IsPending) current = AgentTurns.Undo(current, AgentTurns.PlanUndo(current, turn.Id), pinned: PinnedTurnIds);
        }
        return current;
    });

    internal sealed record ReviewUndo(string Label, string? Reason, AgentTurns.UndoPlan? Plan = null)
    {
        internal bool Matches(ReviewUndo other) => Label == other.Label && Reason == other.Reason &&
            (Plan is null ? other.Plan is null : other.Plan is not null && Plan.Matches(other.Plan));

        internal bool Confirmed => Plan?.RequiresConfirmation == true;
        internal string? Explanation => !Confirmed ? null : "Also restores: " + string.Join("; ", Plan!.Dependants.Select(item =>
            string.Join(" · ", new[] { item.UndoName, item.Target }.OfType<string>())).Concat(Plan.ConflictingPaths.Select(path =>
            "Later edit to " + path.TrimStart('/').Replace("[id=", " · ").Replace("]", "").Replace("/", " › ") + ": " + Plan.ConflictValue(path))).Distinct());
    }

    internal ReviewUndo UndoAction(string turnId, string? changeId = null)
    {
        var label = changeId is null ? "Undo" : "✕";
        if ((changeId is null ? EditReason : CardEditReason(turnId, changeId)) is { } idleReason) return new(label, idleReason);
        try
        {
            var plan = AgentTurns.PlanUndo(project(), turnId, changeId);
            return new(plan.RequiresConfirmation ? "Undo Both" : label, null, plan);
        }
        catch (AgentTurnException error) { return new(label, UndoReason(error)); }
    }

    /// <param name="only">The one change this edit touches, which may change while other clips' turns run.</param>
    private void Edit(string name, Func<Project, Project> edit, Action<Project, Project>? afterEdit = null, (string Turn, string Change)? only = null)
    {
        if ((only is { } key ? CardEditReason(key.Turn, key.Change) : EditReason) is not null) return;
        try
        {
            var current = project();
            var next = edit(current);
            if (!ReferenceEquals(next, current) && replaceProject(next, name))
            {
                var applied = project();
                if (session is { } active)
                {
                    active.UpdateProject(applied);
                    syncedSessionProjectRevision = active.ProjectRevision;
                }
                afterEdit?.Invoke(current, applied);
            }
            localNotice = null;
        }
        catch (AgentTurnException error) { localNotice = new(UndoReason(error)); }
        Refresh();
    }

    private static readonly IReadOnlySet<string> NoPinnedTurns = new HashSet<string>(StringComparer.Ordinal);

    /// <summary>Rows the live session is running or resuming. Every edit this chat saves passes them to history retention,
    /// which never trims them (#112).</summary>
    internal IReadOnlySet<string> PinnedTurnIds => session?.PinnedTurnIds ?? NoPinnedTurns;

    private static string UndoReason(AgentTurnException error) => error.Error switch
    {
        AgentTurnError.ThreadFull => AgentChatSession.ChatFullReason,
        AgentTurnError.Unavailable => error.Message == error.Error.ToString() ? AgentTurns.PrunedReason : error.Message,
        AgentTurnError.ConfirmationRequired or AgentTurnError.Conflict =>
            string.IsNullOrEmpty(error.Message) || error.Message == error.Error.ToString()
                ? "A later edit changed the same part of the project. Review the affected change before undoing it."
                : error.Message,
        AgentTurnError.StalePlan => "The affected changes have changed. Review them again before undoing.",
        _ => "This chat change can't be undone. Your edits are safe.",
    };

    private static string Dollars(decimal amount) => "$" + amount.ToString("0.00", CultureInfo.InvariantCulture);

}
