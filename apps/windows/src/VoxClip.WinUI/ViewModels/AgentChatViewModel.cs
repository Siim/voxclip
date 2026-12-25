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

internal sealed record AgentChatNotice(string Text, string? Action = null, string? ActionReason = null);
/// <summary>The restore warning's own row in the chat (r23 C1), apart from the passing line.</summary>
internal sealed record AgentChatRestoreWarning(string Text);
/// <summary>A question card under the turn that asked it. Why it can't answer now is part of the card, so its transcript row
/// renders again, with its accessible state, when that changes (#114 V2).</summary>
internal sealed record AgentChatQuestionCard(AgentChatSession.TurnKey Turn, AgentChatSession.Question Question, string? Reason,
    AgentChatScope? Scope = null);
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
    /// <summary>The one passing line: an error, a refusal, a fallback, a reset of the composer's aim or a notice about a request
    /// that went out. A new line replaces it; a successful decision or a new send removes it, and the quote stays (#114 C3,
    /// XT1, H1).</summary>
    private AgentChatNotice? localNotice;
    /// <summary>The aim generation a reset of the composer's aim was posted at; null for any other line. A reset shows only
    /// while the generation is still this one, so it never comes back once the aim moves on (#114 D3, ZM1).</summary>
    private int? noticeGeneration;
    /// <summary>Goes up each time the composer's effective aim changes: another aim, scope or project (#114 ZM1, H2).</summary>
    private int aimGeneration;
    /// <summary>The effective aim the generation was last moved on for.</summary>
    private AimKey? notedAim;
    /// <summary>The line the aim check of the send being made posted: that send keeps it, so the creator sees why its target
    /// changed (#114 D3).</summary>
    private AgentChatNotice? sendNotice;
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
        set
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
            if (binding?.Notice is { } fallback) { PostNotice(fallback); Refresh(); }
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
    /// <summary>The one inline spending-approval banner, derived from the session's state (#112).</summary>
    internal AgentChatApproval? Approval => session is null ? null : Activity.ApprovalBanner;
    /// <summary>The approval waiting work needs (#112).</summary>
    internal AgentChatApproval? NeededApproval => session is null ? null : Activity.NeededApproval;
    internal int PendingCount => Turns.Count(row => row.Turn.IsPending);
    internal bool IsRunning => session?.IsRunning == true || (dispatching && Approval is null);
    /// <summary>A turn can still publish: it is running or being checked before it starts. Every decision on the project
    /// (Keep, Undo, choosing a version, effects, offers, settings, clips) waits for it. A question ends its turn, so it
    /// blocks nothing (#114 round 8).</summary>
    internal bool TurnCanPublish => IsRunning;

    /// <summary>The one decision guard (#114, #112): why a decision waits for a turn that can still publish, “Stop the running
    /// turn to …”. With a change, only a running or checked request that could publish over that change's clips holds it, so
    /// a card acts on its own change while other clips' turns run (#110 under #112). Null when nothing holds it.</summary>
    internal string? PublishReason(string action, string? turnId = null, string? changeId = null) =>
        !TurnCanPublish ? null
        : turnId is not null && changeId is not null && session is { } current && !current.MayPublishOver(turnId, changeId) ? null
        : $"Stop the running turn to {action}.";
    internal const string RunningEditReason = "Stop the running turn to change this proposal.";
    internal string? EditReason => editReason() ?? PublishReason("change this proposal");

    /// <summary>A card action on one change waits only for a request that could still publish over that change's clips; another
    /// clip's running turn doesn't block it (#110 under #112). Anything else waits for every running turn.</summary>
    internal string? CardEditReason(string turnId, string changeId) => editReason() ?? PublishReason("change this proposal", turnId, changeId);
    private string? CardEditReason((string Turn, string Change)[] changes) =>
        changes.Select(change => CardEditReason(change.Turn, change.Change)).FirstOrDefault(reason => reason is not null);

    /// <summary>The changes undoing one change edits: its own, and each later change that goes with it.</summary>
    private static (string Turn, string Change)[] UndoneChanges(AgentTurns.UndoPlan plan) =>
        [.. new[] { (plan.TurnId, plan.ChangeId) }.Concat(plan.Dependants.Select(item => (item.TurnId, item.ChangeId)))
            .Where(item => item.ChangeId is not null).Select(item => (item.TurnId, item.ChangeId!))];

    /// <summary>A stopped answer waits behind Run on, holding its card (#112).</summary>
    internal const string AnswerHeldReason = "Your answer waits behind Run on. Run on, or remove it to answer again.";
    /// <summary>An answer that failed before it went out waits for Try Again, holding its card (r19 W2).</summary>
    internal const string AnswerAwaitsTryAgainReason = "Your answer is below. Use Try Again to send it.";

    /// <summary>Why a question card can't answer now (#114 R2, V7; #112). It answers while its question is open, nothing
    /// running, checking, promoted, queued or held is on its scope, and the chat can send. Another clip running leaves it
    /// open. The transcript, the inbox and the announcements all follow this rule, so a second answer can't go out, even
    /// after an Undo restores a snapshot without the running answer's row (r17 R5). While the card's own answer runs, the card
    /// stays closed and names where that answer works, even after a steer moved it to another clip (r21 A3).</summary>
    internal string? QuestionReason(AgentChatSession.TurnKey turn)
    {
        // While the card's own answer runs, the card names where it works, even once that answer's row closed the question
        // (r22 B5); when the answer ends, the closed reason takes over.
        if (session?.AnsweringScope(turn) is { } answering && CardScope(turn) is { } cardScope) return WorkingReason(answering, cardScope);
        if (OpenQuestions.FirstOrDefault(card => card.Turn == turn) is not { } open) return "A later request came after this question.";
        if (SendReason is { } reason) return reason;
        if (session is { } waiting && waiting.IsAnswerWaiting(turn) && waiting.NeedsResume) return AnswerHeldReason;
        if (session?.AnswerAwaitsTryAgain(turn) == true) return AnswerAwaitsTryAgainReason;
        // The reason names the request running, which can be the full take's or another clip's (r18 RULEHOLES5).
        if (session?.RunningScope(open.Scope) is { } running) return WorkingReason(running, open.Scope);
        if (session?.HasWaitingRequests(open.Scope) == true)
            return open.Scope is AgentChatScope.Clip ? "A message for this clip is waiting to go out." : "A message is waiting to go out.";
        return null;
    }

    /// <summary>The scope of the card under <paramref name="turn"/>, open or closed: the scope its question was asked on.</summary>
    private AgentChatScope? CardScope(AgentChatSession.TurnKey turn) =>
        session is { } active && active.Project.AgentThread?.Turns.FirstOrDefault(row => AgentChatSession.TurnKey.Of(row) == turn) is { } asked
            ? active.AskedCard(asked)?.Scope : null;

    private string WorkingReason(AgentChatScope running, AgentChatScope card) =>
        running is not AgentChatScope.Clip ? "Claude is working on the full take."
            : running == card ? "Claude is working on this clip." : $"Claude is working on {ScopeLabel(running)}.";

    /// <summary>The card under a turn that ended with a question in this chat, with why it can't answer now; disabled once a
    /// later turn on its scope came after it (#114 W5). The reason is part of the card, so its row renders again when the
    /// reason changes (#114 V2).</summary>
    internal AgentChatQuestionCard? QuestionCard(AgentTurn turn) =>
        session?.AskedCard(turn) is { } asked ? new(asked.Turn, asked.Question, QuestionReason(asked.Turn), asked.Scope) : null;

    /// <summary>The questions the creator can answer now, in clip-tab order (#114 V7, #112).</summary>
    internal IReadOnlyList<AgentChatActivity.OpenQuestion> AnswerableQuestions => [.. OpenQuestions.Where(card => QuestionReason(card.Turn) is null)];
    internal AgentChatSession.Question? Question => AnswerableQuestions.FirstOrDefault()?.Question;

    /// <summary>The turns a run owns right now: a restored snapshot keeps only these running (#114 round 7, #112).</summary>
    internal IReadOnlySet<string> RunningTurnIds => session?.RunningTurnIds ?? new HashSet<string>();
    /// <summary>The saved rows of the requests the chat holds queued or held, in its order; null without a session (#112).</summary>
    internal IReadOnlyList<string>? QueuedTurnIds => session?.QueuedTurnIds;
    /// <summary>Why the chat can't write its project now, or null (r25 E1): the editor's one predicate.</summary>
    internal string? WriteReason => WorkspaceEditor?.ChatWriteReason;
    /// <summary>Allow on the spending banner starts what it releases, so it waits while the project can't be written (r25
    /// E1).</summary>
    internal string? AllowReason => WriteReason;

    internal const string StoppedRecordingMissing = "Stopped: the recording is missing.";
    private string? lastWriteReason;

    /// <summary>A project the chat can't write pauses the chat (r25 E1). With the recording missing, work in flight stops at
    /// once, as Stop does, and waiting work goes behind Run on; a close or a relink holds new work and stops nothing at once.
    /// Nothing starts again until the project can be written, when the stop line clears and Run on works. The × reasons
    /// and controls refresh either way (E5).</summary>
    internal void WritabilityChanged()
    {
        var reason = WriteReason;
        if (reason != lastWriteReason && !sessionClosed)
        {
            lastWriteReason = reason;
            if (reason == EditorViewModel.ChatRecordingMissingReason)
            {
                if (session?.PauseForUnwritable() == true) PostNotice(StoppedRecordingMissing);
            }
            else if (reason is null && localNotice?.Text == StoppedRecordingMissing) ClearNotice();
        }
        Refresh();
    }

    internal string? SendReason => WriteReason ?? sendReason() ?? (session?.Status switch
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
            session.WriteReason = null;
            session.AdmitsRunningRow = null;
            session.AcceptResume = null;
            session.PicturesCapped = null;
            session.PictureUnavailable = null;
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
        // The one predicate (r25 E1): nothing starts, and nothing goes out, while the chat can't write the project; and a
        // request's first send goes out only once the editor holds its running row (r24 D8, II7).
        session.WriteReason = () => WriteReason;
        session.AdmitsRunningRow = id =>
            project().AgentThread?.Turns.Any(turn => turn.Id == id && turn.State == AgentTurnState.Running) == true;
        session.AcceptResume = candidate =>
        {
            if (!replaceProject(candidate, "Chat update")) return null;
            return project();
        };
        session.PicturesCapped = PicturesCapped;
        session.PictureUnavailable = PictureUnavailable;
        session.Log ??= UiError.FailureLog;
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
        // Rendered isn't synchronized (r26 F2): a refresh, such as a writability change during Locate, can render the
        // editor's project before the session has it, so the session is brought up to date whatever was rendered.
        if (ReferenceEquals(current, presentedProject) && (session is null || ReferenceEquals(current, sessionSyncedProject))) return;
        NoteAim();
        ValidateAim();
        if (effectRedo is { } redo && !SameProjectIgnoringScope(current, redo.From)) effectRedo = null;
        if (session is { } active)
        {
            active.UpdateProject(current);
            sessionSyncedProject = current;
            syncedSessionProjectRevision = active.ProjectRevision;
        }
        Refresh();
    }

    /// <summary>The editor project this chat last put into its session through <see cref="UpdateProject"/> (r26 F2).</summary>
    private Project? sessionSyncedProject;

    /// <summary>A message went out with <paramref name="fallback"/>, not its mark, because the marked frame was cut
    /// (ADR-R48). The line is about that message, not the composer's aim (#114 H1, QW1).</summary>
    private void QueuedMarkCut(AgentAim fallback)
    {
        PostNotice(MarkCutRequestNotice(fallback));
        Refresh();
    }

    /// <summary>A request went out with more marks than it carries pictures for: <paramref name="pictures"/> pictures went and
    /// <paramref name="positions"/> marks went as positions only (ADR-R48, #114 I1).</summary>
    private void PicturesCapped(int pictures, int positions)
    {
        PostNotice(PicturesCappedNotice(pictures, positions));
        Refresh();
    }

    // The newest check this chat has looked at (#112).
    private long seenCheckSequence;

    /// <summary>A request went out with a mark whose picture couldn't be taken, so Claude gets its position (ADR-R48, #114 I4).</summary>
    internal void PictureUnavailable(AgentAim _)
    {
        PostNotice(PictureUnavailableNotice);
        Refresh();
    }

    /// <summary>A decision made outside the turn's own Keep and Undo, such as Keep, Dismiss or Undo on a chat clip wherever it
    /// is made, Keep All and Export or a mode change: the passing line from before it goes when it succeeds, and a reset its
    /// own edit posts stays. The quote stays (#114 I5, J4, YW1).</summary>
    internal bool Decide(Func<bool> decision)
    {
        var (line, generation) = (localNotice, noticeGeneration);
        ClearNotice();
        if (decision())
        {
            // A decision that succeeds clears the restore warning; one that fails leaves it (r20 Z5, r23 C1).
            ClearRestoreWarning();
            Refresh();
            return true;
        }
        if (localNotice is null) (localNotice, noticeGeneration) = (line, generation);
        Refresh();
        return false;
    }

    /// <summary>Shows the one passing line; a new line replaces the old one and the quote stays (#114 C3).</summary>
    private void PostNotice(string text, string? action = null)
    {
        localNotice = new(text, action);
        noticeGeneration = null;
    }

    /// <summary>The restore warning (r17 R4, r23 C1): Undo or Redo changed nothing because the chat from then can't fit. It has
    /// elements of its own, a row in the chat while the transcript shows and an InfoBar on the editor while it is hidden, and
    /// never shares the chat's passing line or the editor's notice. Each refusal sets it, opens it even after a dismiss and
    /// says it once. A dismiss hides it until the next refusal. A send, a decision that succeeds or a Run on that goes ahead
    /// clears it; nothing else does.</summary>
    private string? restoreWarning;
    private bool restoreWarningDismissed;
    internal string? RestoreWarning => restoreWarning;

    /// <summary>Whether the warning is up and not dismissed. Where it shows goes by the transcript: the chat's row while it
    /// shows, the editor's InfoBar while it is hidden.</summary>
    internal bool RestoreWarningOpen => restoreWarning is not null && !restoreWarningDismissed;

    /// <summary>The chat's own row for the warning, after the passing line; null while it is cleared or dismissed.</summary>
    internal AgentChatRestoreWarning? RestoreWarningLine => RestoreWarningOpen ? new(restoreWarning!) : null;

    /// <summary>Undo or Redo changed nothing because the chat from then can't fit (r17 R4): the restore warning opens, even
    /// after a dismiss, and is announced once for this refusal (r20 Z5, Z7, r23 C1).</summary>
    internal void RestoreDidNotFit(string text)
    {
        restoreWarning = text;
        restoreWarningDismissed = false;
        Announced?.Invoke(this, new(text, "chat.restore"));
        Refresh();
    }

    /// <summary>The creator closed the warning, on the chat's row or the editor's InfoBar: it stays hidden, whatever the
    /// layout does, until the next refusal (r23 C1).</summary>
    internal void DismissRestoreWarning()
    {
        if (!RestoreWarningOpen) return;
        restoreWarningDismissed = true;
        Refresh();
    }

    private void ClearRestoreWarning()
    {
        restoreWarning = null;
        restoreWarningDismissed = false;
    }

    /// <summary>A reset of the composer's own aim: its words are gone or its marked frame was cut. The aim has fallen back
    /// first, so the reset belongs to the aim as it is now, and it shows until that aim moves on (#114 ZM1, YW1).</summary>
    private void PostReset(string text)
    {
        NoteAim();
        localNotice = new(text);
        noticeGeneration = aimGeneration;
    }

    /// <summary>Clears the passing line after a decision or at a new send; the quote and the restore warning stay (#114 C3,
    /// XT1, D3; r23 C1).</summary>
    private void ClearNotice()
    {
        localNotice = null;
        noticeGeneration = null;
    }

    /// <summary>Moves the aim generation on when the effective aim isn't the one last noted. Called wherever the aim, the
    /// scope or the project can change; the same mark placed again is the same aim (#114 ZM1, YM1).</summary>
    private void NoteAim()
    {
        var key = CurrentAimKey;
        if (key.Equals(notedAim)) return;
        notedAim = key;
        aimGeneration++;
    }

    /// <summary>The composer's effective aim now: its project, its scope and its aim.</summary>
    private AimKey CurrentAimKey => new(project().Id, project().Edits.ActiveClipId, CurrentAim);

    /// <summary>The composer's effective aim: the project, the scope it resolves to (a clip, or null for Full Take) and the
    /// aim. A mark is the same mark wherever its source frame is placed now, and words compare by their IDs (#114 YM1, H2).</summary>
    private sealed record AimKey(string Project, string? Scope, AgentAim Aim)
    {
        public bool Equals(AimKey? other) => other is not null && Project == other.Project && Scope == other.Scope && Same(Aim, other.Aim);

        public override int GetHashCode() => HashCode.Combine(Project, Scope, Aim.Kind);

        private static bool Same(AgentAim left, AgentAim right) => left.IsSameMark(right) ||
            (left with { WordIds = null } == right with { WordIds = null } && (left.WordIds ?? []).SequenceEqual(right.WordIds ?? []));
    }

    /// <summary>A send starts with a fresh passing line: the old one goes, then the aim is checked, and a notice that check
    /// posts stays with this send (#114 D3).</summary>
    private void ValidateAimForSend()
    {
        ClearNotice();
        ValidateAim();
        sendNotice = localNotice;
    }

    private void SessionChanged()
    {
        if (session is not { } current) return;
        // Everything said for one update comes in the Mac's order (r17 R11, r18 V5): the progress or stop line, then the
        // quote, and the question last, even when a refresh nested in the project update finds its card can answer.
        holdsQuestionSpeech++;
        try { SessionChanged(current); }
        finally
        {
            holdsQuestionSpeech--;
            AnnounceAnswerableQuestion();
        }
    }

    private void SessionChanged(AgentChatSession current)
    {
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
        var handedBack = current.TakeRefusedRequests();
        var refusalNotice = handedBack.Count > 0
            ? AddToQuote(handedBack.Select(item => new QuoteEntry(item.Key, item.Request, item.Reason, item.Sequence)))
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
        // #114 D5: the quote speaks on its own activity, queued, so Narrator says every batch in order and "Message queued."
        // can't replace one.
        if (refusalNotice is not null) Announced?.Invoke(this, new(refusalNotice, UnsentActivity, Queue: true));
    }

    /// <summary>The Narrator activity the quote's "Not sent" lines speak on (#114 D5).</summary>
    internal const string UnsentActivity = "chat.unsent";

    internal const string LeaseBusyReason = "Another AI request on this project is still running. Try again when it finishes.";

    /// <summary>Takes the chat's lease for a page send, or refuses the request with the reason when another AI job holds it
    /// (#112), so a lease refusal never consumes the draft.</summary>
    internal bool TryBeginSend(AgentRequest request)
    {
        if (BeginChatLeaseUse()) return true;
        ShowRefusal(request, LeaseBusyReason);
        return false;
    }

    // The quote (#112, with #114's notice text: the whole request, its reason, and its own Edit and Dismiss). Invariant: every
    // request the chat didn't send and the composer didn't take back has exactly one entry, in the order the chat accepted
    // it. An entry leaves only through its own Edit, which moves the request whole into the composer, or its own Dismiss.
    // Memory only: nothing here is saved, and it takes none of the thread's capacity.
    //
    // Each entry is keyed by its acceptance and announced once.
    internal sealed record QuoteEntry(string Key, AgentRequest Request, string Reason, long Sequence);

    /// <summary>One quote row as shown: the entry and why its Edit is unavailable now, or null.</summary>
    internal sealed record AgentQuoteRow(QuoteEntry Entry, string? EditReason);

    internal const string EditBlockedReason = "Send or clear the composer first.";
    private int refusalsRestored;
    private readonly List<QuoteEntry> quote = [];
    private readonly HashSet<string> announcedQuote = new(StringComparer.Ordinal);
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

    /// <summary>The quote's line for an entry: #114's notice, “Not sent: “…””, with its reason.</summary>
    internal static string QuoteAnnouncement(QuoteEntry entry) => $"{AgentChatSession.NotSentNotice([entry.Request.Text])}. {entry.Reason}";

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
            if (announcedQuote.Add(entry.Key)) said.Add(QuoteAnnouncement(entry));
        }
        quote.Sort((left, right) => left.Sequence != right.Sequence ? left.Sequence.CompareTo(right.Sequence) : string.CompareOrdinal(left.Key, right.Key));
        return said.Count == 0 ? null : string.Join(" ", said);
    }

    // Puts a request back into the composer whole: text, attachments, aim, skill or kit, and whether its words are the creator's.
    private void PutInComposer(AgentRequest request)
    {
        var generated = request.Skill is { } skill ? $"/{skill.Name}"
            : request.StyleKit is { } kit ? $"Apply @{kit.MentionName()}." : null;
        Draft = request.Text == generated ? "" : request.Text;
        DraftIsNotCreators = !request.WrittenByCreator && !string.IsNullOrWhiteSpace(Draft);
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
        var moved = entry.Request;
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
        NoteAim();
        if (WorkspaceEditor is { } editor) editor.AgentChatPublishReason = PublishReason("change this proposal");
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
        var resumeReason = WriteReason;
        // Continue shows exactly while a click on it would resume something.
        var continues = session?.OffersContinue == true ? "Continue" : null;
        AgentChatNotice? sessionNotice = session?.Status switch
        {
            Status.Budget limit => new($"Stopped after {limit.Steps} steps. What's done is pending.", continues, resumeReason),
            Status.Stopped => new("Stopped. What Claude proposed is pending."),
            // Try Again shows only while there is a request to resend; one the quote took back is resent from there (r21 A2).
            Status.Failed failure => new(failure.Message.Replace("Couldn't reach claude-code.", "Couldn't reach Claude Code.", StringComparison.Ordinal)
                .Replace("Couldn't reach codex.", "Couldn't reach Codex.", StringComparison.Ordinal), session?.FailedRequest is null ? null : "Try Again",
                session?.FailedRequest is null ? null : resumeReason),
            Status.ModelUnavailable failure => new($"{failure.Model} isn't available. Pick another in the agent menu. Your project and paid output are intact.", "AI Settings…"),
            null when turns.LastOrDefault()?.State == AgentTurnState.Stopped => new("Stopped when VoxClip quit. What it proposed is still pending."),
            _ => null,
        };
        // A passing line never hides the session's action, such as Continue: both show, with that action (#114 C2).
        // A reset of the composer's aim shows only while that aim hasn't moved since (#114 F3, YM1, ZM1).
        var posted = localNotice is { } local && (noticeGeneration is not { } generation || generation == aimGeneration) ? local : null;
        var shown = posted;
        // One turn can finish while another still waits for its Continue, such as one a write hold kept (WRITABILITY3).
        if (sessionNotice?.Action is null && continues is not null)
            sessionNotice = new("Stopped. What's done is pending.", continues, resumeReason);
        Notice = shown is { } line && sessionNotice is { Action: not null } acting
            ? acting with { Text = $"{line.Text}\n{acting.Text}" }
            : shown ?? sessionNotice;
        shownEditReason = QuoteEditReason;
        QuoteRows = quote.Select(entry => new AgentQuoteRow(entry, shownEditReason)).ToArray();
        Changed?.Invoke(this, EventArgs.Empty);
        AnnounceAnswerableQuestion();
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
        // A turn whose question is still open stays open too, so its card stays in sight while another clip's turn runs after
        // it (r17 R8); closed cards may fold.
        var collapsed = index < count - 1 && !turn.IsPending && clipCards.Length == 0 && effectCards.Length == 0 && turn.Steps.All(step => step.Ok) && turn.Offers.All(offer => offer.State != AgentOfferState.Offered)
            && !OpenQuestions.Any(open => open.Turn == AgentChatSession.TurnKey.Of(turn));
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
        return new(turn, index + 1, collapsed, visible, folded, label, spoken, turn.Offers.Where(offer => LaterReason(offer.Id) is null).Select(PresentOffer).ToArray(), edit, PlaybackReason(), showBulkActions, undo, handUndo, clipCards, effectCards, effectUndoReasons, undoAllEffectsReason, CanRedoEffectUndoFor(turn.Id), retargetedEffects, adjustingPath, adjustingFaces, trackingProgress)
        { SkillDraft = SkillDraftRow(turn), Learning = Learnings?.Line(project().Id, turn) };
    }

    private AgentChatOfferRow PresentOffer(AgentOffer offer)
    {
        if (!decimal.TryParse(offer.QuoteUSD, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var quote))
            return new(offer, offer.Label, "The price couldn't be read. Ask Chat for a new offer.");
        var budget = cap();
        var label = $"{offer.Label} · {Dollars(quote)}" + (budget is { } funds ? $" · {Dollars(funds.Remaining)} left" : "");
        var reason = offer.State != AgentOfferState.Offered ? offer.State.ToString() : LaterReason(offer.Id) ??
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
        ClearNotice();
        Refresh();
        try { await openOffer(current, ct); }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception) { PostNotice("Couldn't open the offer. Your project and paid output are intact."); }
        finally { buying = false; Refresh(); }
    }

    internal const string PurchaseCapRefusalCopy = "The price or remaining cap changed. Nothing was bought.";

    internal MakeItBudget? VideoBudget => cap();
    internal bool CanRaiseCap => approveTopUp is not null && CanTopUp();
    internal bool TryRaiseCap(decimal amount) => amount > 0 && approveTopUp?.Invoke(amount) == true;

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
        if (text is null) ClearNotice();
        else PostNotice(text, action);
        Refresh();
    }

    internal Task SendAsync(string text, CancellationToken ct = default)
    {
        ValidateAimForSend();
        return SendAsync(new AgentRequest(text, [], CurrentAim), ct: ct);
    }

    internal Task SendAsync(AgentRequest request, bool steer = false, CancellationToken ct = default, bool startsNewTurn = false, Action? onAccepted = null,
        AgentChatSession.TurnKey? answering = null)
    {
        if (SendReason is not null || string.IsNullOrWhiteSpace(request.Text) || session is not { } current) return Task.CompletedTask;
        request = request with { Text = request.Text.Trim() };
        // A card's answer carries its card's turn, so it answers that card (#114, #112).
        Task<AgentChatSession.Refusal?> SendRequest() => current.SubmitAsync(request, ct, startsNewTurn, onAccepted is null ? null : () =>
        {
            onAccepted();
            current.UpdateProject(project());
        }, answering);
        // A send starts from a fresh passing line; the line its own aim check posted stays with it (#114 D3).
        if (!ReferenceEquals(localNotice, sendNotice)) ClearNotice();
        ClearRestoreWarning();
        sendNotice = null;
        if (dispatching || current.IsRunning)
        {
            Refresh();
            var refusalsBefore = refusalsRestored;
            var queued = steer ? current.SubmitSteerAsync(request, ct) : SendRequest();
            // A refused send or steer returns at once with its reason, so it never reads as queued.
            if (queued.IsCompletedSuccessfully && queued.Result is { } refusal)
            {
                ShowRefusal(request, refusal.Reason);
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
        var refusal = await sending;
        // A send that ends after the page closed the chat touches nothing of the page (r23 C4).
        if (sessionClosed) return;
        if (refusal is not null) ShowRefusal(request, refusal.Reason);
        AnnounceAnswerableQuestion();
    }

    // A refusal the chat returned rather than recorded (#112): the request goes back into the composer when it holds nothing
    // but, at most, the request's own aim, and into the quote otherwise; either way its reason shows on the line and is
    // announced every time.
    private void ShowRefusal(AgentRequest request, string refusal)
    {
        var sequence = request.Acceptance ?? session?.NextSequence() ?? quote.Count + 1;
        var entry = new QuoteEntry("refused-" + sequence.ToString(System.Globalization.CultureInfo.InvariantCulture), request, refusal, sequence);
        AgentChatAnnouncement said;
        if (ComposerTakes(entry.Request))
        {
            refusalsRestored++;
            PutInComposer(entry.Request);
            said = new(refusal, "chat.message");
        }
        else
        {
            AddToQuote([entry]);
            said = new(QuoteAnnouncement(entry), UnsentActivity, Queue: true);
        }
        PostNotice(refusal);
        Refresh();
        Announced?.Invoke(this, said);
    }

    internal bool NeedsResumeQueued => session?.NeedsResume ??
        (project().AgentThread?.Turns.Any(turn => turn.State == AgentTurnState.Queued) == true);

    internal const string RelinkingQueueReason = "Finish locating the recording first.";

    /// <summary>Where focus goes after × removes a waiting row: the next activity row, or the composer.</summary>
    internal string? ActivityFocusId { get; private set; }
    internal bool ActivityFocusComposer { get; private set; }
    internal void ClearActivityFocus() { ActivityFocusId = null; ActivityFocusComposer = false; }

    /// <summary>Whether a relink waits for its confirmation (r24 D1): the page's answer. A queued row's × waits for it.</summary>
    internal Func<bool>? IsRelinking { get; set; }

    /// <summary>Why row <paramref name="id"/>'s × can't remove it now, or null; the × stays in sight, disabled, with it. A
    /// relink waiting for its confirmation holds the queue (r24 D1). Otherwise × works without the recording, a row that
    /// holds a receipt too: its receipt moves into the history through the chat's row merge (r25 E1).</summary>
    internal string? RemoveQueuedReason(string id) => IsRelinking?.Invoke() == true ? RelinkingQueueReason : null;

    internal bool RemoveQueued(string id)
    {
        if (RemoveQueuedReason(id) is not null) return false;
        bool removed;
        if (session is { } active)
        {
            // From the editor's latest project first, as Send does (r24 D1).
            active.UpdateProject(project());
            syncedSessionProjectRevision = active.ProjectRevision;
            removed = active.RemoveQueued(id);
        }
        else
        {
            var current = project();
            if (current.AgentThread?.Turns.Any(turn => turn.Id == id && turn.State == AgentTurnState.Queued) != true)
                return false;
            var updated = AgentTurns.RemoveQueued(current, id, PinnedTurnIds);
            if (!(WorkspaceEditor?.MergeChatRows(updated) ?? replaceProject(updated, "Remove queued request"))) return false;
            Refresh();
            removed = true;
        }
        if (!removed) return false;
        var next = ActivityList.FirstOrDefault(item => item.Id != id && item.Kind is "running" or "waiting");
        if (next is null) ActivityFocusComposer = true;
        else ActivityFocusId = next.Id;
        return true;
    }

    /// <summary>Run on (#112): runs the saved queue on the agent its header named. It carries that agent's binding, so a
    /// change since is refused, said on the composer line, and the header shows the new agent.</summary>
    internal Task ResumeQueuedAsync(string? binding = null, CancellationToken ct = default)
    {
        if (SendReason is not null || session is not { } active || !active.NeedsResume) return Task.CompletedTask;
        // The old passing line goes; the restore warning stays unless the queue goes ahead (r21 A5).
        localNotice = null;
        noticeGeneration = null;
        // Stopped work may still be unwinding in the current dispatch: the release reaches the session now, as a parallel send
        // does, and that dispatch waits for what it starts.
        if (dispatching)
        {
            if (active.ResumeQueued(binding) is { } refused) localNotice = new(refused);
            // It released newly authorized work: the composer's Stop and Escape reach it again. A refused click changes nothing.
            else
            {
                stopRequested = false;
                ClearRestoreWarning();
            }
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
            ClearRestoreWarning();
            Refresh();
            await active.WaitUntilIdleAsync(ct);
        });
    }

    internal void Stop(string turnId) => session?.Stop(turnId);

    /// <summary>Stops a turn paused on its question: it ends, keeps its transcript and frees its slot for the next request.</summary>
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

    // Gives the lease back once the chat is idle and no page action or dispatch uses it (#112). A question ends its turn, so
    // an open question keeps nothing; its answer takes the lease again like any request.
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
        PostNotice(WaitingToStartReason);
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

    internal Task AnswerQuestionAsync(AgentChatSession.TurnKey turn, string answer, CancellationToken ct = default) =>
        AnswerQuestionWithLeaseAsync(turn, answer, null, null, ct);

    /// <summary>A question card's answer (#114 R2, V4; #112): an ordinary request that answers its own card, built by
    /// <see cref="TakeAnswer"/> and sent with the card's turn, after this chat holds the project's AI lease.</summary>
    internal async Task AnswerQuestionWithLeaseAsync(AgentChatSession.TurnKey turn, string answer,
        Action? onLeaseAcquired, Action? onLeaseReleased, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(answer) || session is not { } current || TakeAnswer(turn, answer) is not { } request) return;
        var turnId = turn.Id;
        // An answer is a send: it clears the restore warning as it goes (r23 C1).
        Task Submit()
        {
            ClearRestoreWarning();
            return ShowRefusalAsync(request, current.SubmitAsync(request, ct, answering: turn));
        }
        // An answer skips the lease only while this chat holds it, not because another request is starting or running.
        if (HoldsChatLease)
        {
            ClearNotice();
            if (dispatching || current.IsRunning) await Submit();
            else await DispatchAsync(() => Submit());
            return;
        }
        if (WorkspaceEditor?.LlmRuns is not { } runs)
        {
            ClearNotice();
            await DispatchAsync(() => Submit());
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
                PostNotice(WaitingForLeaseReason);
                Refresh();
                leaseWaitCts ??= new();
                linked = CancellationTokenSource.CreateLinkedTokenSource(ct, leaseWaitCts.Token);
                await WaitForChatLeaseAsync(runs, linked.Token);
            }
            if (!ReferenceEquals(session, current) || SendReason is not null) return;
            waitingLeaseAnswers.Remove(turnId);
            if (localNotice?.Text == WaitingForLeaseReason) localNotice = null;
            onLeaseAcquired?.Invoke();
            try
            {
                await DispatchAsync(() => Submit());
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
    internal Task RetryAsync(CancellationToken ct)
    {
        if (SendReason is not null || session is not { } active || active.FailedRequest is not { } failed) return Task.CompletedTask;
        // Try Again starts from a fresh passing line, as a send and Continue do, so a busy message from an earlier attempt
        // doesn't outlive it (r17 R10, as main). It is a send, so it clears the restore warning too (r23 C1).
        ClearNotice();
        ClearRestoreWarning();
        var request = failed with { Acceptance = null };
        return DispatchAsync(() => ShowRefusalAsync(request, active.SubmitAsync(request, ct, retries: failed)));
    }
    internal Task ContinueAsync(CancellationToken ct)
    {
        if (SendReason is not null || session is not { } active) return Task.CompletedTask;
        // Continue starts from a fresh passing line, as a send does, so a busy error doesn't outlive it (#114 D4).
        ClearNotice();
        return DispatchAsync(() => active.ResumeAsync(ct: ct));
    }
    // An approval click goes straight to the session, as on Mac: it applies to the thread, so another clip's check or a
    // dispatch waiting for idle never drops it. Each start the answer launches takes the chat's lease itself.
    internal async Task RespondAsync(AgentChatApproval approval, bool allow, CancellationToken ct)
    {
        // Allow carries the binding the banner showed: when the agent changed since, it is refused, the hold ends and the
        // reason shows on the composer line (#112).
        if (session is not { } active || allow && AllowReason is not null) return;
        try
        {
            if (await active.RespondAsync(approval, allow, ct) is { } refusal) PostNotice(refusal);
        }
        finally { Refresh(); ReleaseChatLeaseIfIdle(); AnnounceAnswerableQuestion(); }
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
            // Undo Both edits each later change too, so it waits for every one of them.
            if (changeId is not null && CardEditReason(UndoneChanges(plan)) is { } busy) return new("Undo Both", busy);
            return new(plan.RequiresConfirmation ? "Undo Both" : label, null, plan);
        }
        catch (AgentTurnException error) { return new(label, UndoReason(error)); }
    }

    /// <summary>Every proposal edit, Keep, Undo and choosing a version included, waits while a turn can still publish over it
    /// (#114, #112).</summary>
    /// <param name="only">The changes this edit touches, which may change while other clips' turns run.</param>
    private void Edit(string name, Func<Project, Project> edit, Action<Project, Project>? afterEdit = null, (string Turn, string Change)[]? only = null)
    {
        if ((only is not null ? CardEditReason(only) : EditReason) is not null) return;
        try
        {
            var current = project();
            var next = edit(current);
            // Cleared before the edit lands, as on Mac: a reset the edit's own update posts stays (#114 YW1).
            ClearNotice();
            if (!ReferenceEquals(next, current) && replaceProject(next, name))
            {
                // A decision that lands clears the restore warning (r23 C1).
                ClearRestoreWarning();
                var applied = project();
                if (session is { } active)
                {
                    active.UpdateProject(applied);
                    syncedSessionProjectRevision = active.ProjectRevision;
                }
                afterEdit?.Invoke(current, applied);
            }
        }
        catch (AgentTurnException error) { PostNotice(UndoReason(error)); }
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
