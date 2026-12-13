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
/// <summary>What the chat didn't send: “Not sent: “…””, with an inline Dismiss. It is its own transcript item, so it never
/// hides another notice's action (#114 C2, C3).</summary>
internal sealed record AgentChatQuote(string Text);
/// <summary>A question card under the turn that asked it. Why it can't answer now is part of the card, so its transcript row
/// renders again, with its accessible state, when that changes (#114 V2).</summary>
internal sealed record AgentChatQuestionCard(AgentChatSession.TurnKey Turn, AgentChatSession.Question Question, string? Reason);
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
    private Project? presentedProject;
    private AgentRequest? lastRequest;
    /// <summary>The one passing line: an error, a refusal, a fallback, a reset of the composer's aim or a notice about a request
    /// that went out. A new line replaces it; a successful decision or a new send removes it, and the quote stays (#114 C3,
    /// XT1, H1).</summary>
    private AgentChatNotice? localNotice;
    /// <summary>What wasn't sent, one entry per request in the order it was accepted, keyed by the session that accepted it and
    /// its acceptance number, never by its words. It stays across sessions until the creator dismisses it (#114 X1, R14,
    /// C3, C5).</summary>
    private readonly List<(int Session, int Order, string Text)> unsent = [];
    /// <summary>Numbers each session the chat attaches, so a new session's acceptance numbers never meet an older one's.</summary>
    private int sessionSerial;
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
        init
        {
            if (field is not null) field.AskClaudeChanged -= WorkspaceAskClaudeChanged;
            field = value;
            if (field is not null) field.AskClaudeChanged += WorkspaceAskClaudeChanged;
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

    /// <summary>The quote of what wasn't sent, if anything wasn't (#114 C3).</summary>
    internal AgentChatQuote? Quote { get; private set; }
    /// <summary>The questions turns ended with, by turn instance. Each card sits under its turn, and a session built for
    /// another connector or model takes them over, so an answer still carries its question (#114 round 8, V6).</summary>
    internal IReadOnlyDictionary<AgentChatSession.TurnKey, AgentChatSession.Question> Questions { get; private set; } =
        new Dictionary<AgentChatSession.TurnKey, AgentChatSession.Question>();
    /// <summary>The card the creator can answer now: the latest turn's, by the same rule as in the transcript. The inbox shows
    /// and counts only it (#114 V7).</summary>
    internal AgentChatQuestionCard? ReviewQuestion =>
        project().AgentThread?.Turns.LastOrDefault() is { } last && QuestionCard(last) is { Reason: null } card ? card : null;
    internal AgentChatSession.Question? Question => ReviewQuestion?.Question;
    internal AgentChatApproval? Approval => (session?.Status as Status.ApprovalRequired)?.Approval;
    internal int PendingCount => Turns.Count(row => row.Turn.IsPending);
    internal bool IsRunning => session?.Status is Status.Running || dispatching && Approval is null;
    /// <summary>A turn can still publish: it is running or being checked before it starts. Every decision on the project
    /// (Keep, Undo, choosing a version, effects, offers, settings, clips) waits for it. A question ends its turn, so it
    /// blocks nothing (#114 round 8).</summary>
    internal bool TurnCanPublish => IsRunning || dispatching && Approval is null;

    /// <summary>Why a decision waits for a running or checked turn (#114): “Stop the running turn to …”. Null when no turn can
    /// publish.</summary>
    internal string? PublishReason(string action) => TurnCanPublish ? $"Stop the running turn to {action}." : null;

    /// <summary>Why a question card can't answer now. It answers only while its turn is the thread's latest, nothing runs or
    /// is checked, no message waits to go out and the connector can send, so its answer is always the request that answers
    /// it. The transcript, the inbox and the announcements all follow this rule (#114 R2, V7).</summary>
    internal string? QuestionReason(AgentChatSession.TurnKey turn) =>
        project().AgentThread?.Turns.LastOrDefault() is not { } last || AgentChatSession.TurnKey.Of(last) != turn
            ? "A later request came after this question."
            : SendReason ?? (TurnCanPublish ? "Claude is working on a later request."
                : session?.HasWaitingRequests == true ? "A message is waiting to go out." : null);

    /// <summary>The card under a turn that ended with a question, with why it can't answer now. The reason is part of the
    /// card, so its row renders again when the reason changes (#114 V2).</summary>
    internal AgentChatQuestionCard? QuestionCard(AgentTurn turn) =>
        Questions.TryGetValue(AgentChatSession.TurnKey.Of(turn), out var question) && AgentChatSession.Ended(turn, question)
            ? new(AgentChatSession.TurnKey.Of(turn), question, QuestionReason(AgentChatSession.TurnKey.Of(turn))) : null;

    /// <summary>The turn the session still runs; a restored snapshot keeps only it running (#114 round 7).</summary>
    internal string? LiveTurnId => session?.LiveTurnId;
    internal string? EditReason => editReason() ?? PublishReason("change this proposal");
    internal string? SendReason => sendReason() ?? (session?.Status switch
    {
        Status.ApprovalRequired => "Approve this key for the thread to send.",
        Status.Unavailable unavailable => ConnectorReason(unavailable.Availability, Provider),
        _ => null,
    });
    internal event EventHandler? Changed;

    internal void AttachSession(AgentChatSession next, string? activitySharedRoot = null)
    {
        if (session is not null)
        {
            session.OnChange = null;
            session.SaveProposal = null;
            session.MarkCut = null;
            session.PicturesCapped = null;
            session.PictureUnavailable = null;
            session.Unsent = null;
        }
        session = next;
        // A session built for another connector or model takes the cards over and keeps its own (#114 round 8, V6).
        next.Adopt(Questions);
        Questions = next.Questions;
        session.UpdateProject(project());
        session.SaveProposal = saveProposal;
        session.Learnings = Learnings?.Store;
        session.OnChange = SessionChanged;
        session.MarkCut = QueuedMarkCut;
        session.PicturesCapped = PicturesCapped;
        session.PictureUnavailable = PictureUnavailable;
        session.Log ??= UiError.FailureLog;
        var serial = ++sessionSerial;
        session.Unsent = items => QuoteUnsent(items, serial);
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
        NoteAim();
        ValidateAim();
        if (effectRedo is { } redo && !SameProjectIgnoringScope(current, redo.From)) effectRedo = null;
        session?.UpdateProject(current);
        Refresh();
    }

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
            Refresh();
            return true;
        }
        if (localNotice is null) (localNotice, noticeGeneration) = (line, generation);
        return false;
    }

    /// <summary>Steers and messages that never went out were dropped; the quote holds each request once under its own key, in
    /// the order it was accepted, and says so (#114 X1, A4, C5).</summary>
    private void QuoteUnsent(IReadOnlyList<AgentChatSession.UnsentRequest> items, int serial)
    {
        foreach (var item in items)
            if (!unsent.Any(entry => entry.Session == serial && entry.Order == item.Order)) unsent.Add((serial, item.Order, item.Request.Text));
        unsent.Sort((left, right) => (left.Session, left.Order).CompareTo((right.Session, right.Order)));
        // Each batch is spoken in full and in order, never replaced by the next one or by "Message queued." (#114 D5).
        Announced?.Invoke(this, new(AgentChatSession.NotSentNotice(items.Select(item => item.Request.Text)), "chat.unsent", Queue: true));
        Refresh();
    }

    /// <summary>Clears the quote of what wasn't sent (#114 C3).</summary>
    internal void DismissQuote()
    {
        unsent.Clear();
        Refresh();
    }

    /// <summary>Shows the one passing line; a new line replaces the old one and the quote stays (#114 C3).</summary>
    private void PostNotice(string text, string? action = null)
    {
        localNotice = new(text, action);
        noticeGeneration = null;
    }

    /// <summary>A reset of the composer's own aim: its words are gone or its marked frame was cut. The aim has fallen back
    /// first, so the reset belongs to the aim as it is now, and it shows until that aim moves on (#114 ZM1, YW1).</summary>
    private void PostReset(string text)
    {
        NoteAim();
        localNotice = new(text);
        noticeGeneration = aimGeneration;
    }

    /// <summary>Clears the passing line after a decision or at a new send; the quote stays (#114 C3, XT1, D3).</summary>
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
        Questions = current.Questions;
        var next = current.Project;
        if (next.AgentThread?.Turns.LastOrDefault() is { State: AgentTurnState.Running } turn && turn.Id != lastObservedTurn)
        {
            lastObservedTurn = turn.Id;
            lastRequest = turn.Request;
            stopRequested = false;
        }
        if (current.Status is Status.Stopped) stopRequested = false;
        if (!ReferenceEquals(next, project()))
        {
            replaceProject(next, "Chat update");
            current.UpdateProject(project());
        }
        if (current.Status is not Status.Running) RefreshLearnings();
        Refresh();
        AnnounceActivityStep();
        AnnounceSessionChange(current);
    }

    internal void Refresh()
    {
        NoteAim();
        if (WorkspaceEditor is { } editor) editor.AgentChatPublishReason = PublishReason("change this proposal");
        if (effectAdjustment is not null && AdjustingEffectCard is null) ClearEffectAdjustmentState();
        var current = project();
        var sameProject = ReferenceEquals(presentedProject, current);
        RefreshReview(current);
        presentedProject = current;
        var turns = current.AgentThread?.Turns ?? [];
        var previousRows = Turns.ToDictionary(row => row.Turn.Id);
        var bulkTurnId = turns.Count(turn => turn.IsPending) > 1 ? turns.Last(turn => turn.IsPending).Id : null;
        Turns = turns.Select((turn, index) =>
        {
            var previous = previousRows.GetValueOrDefault(turn.Id);
            var next = Present(turn, index, turns.Count, turn.Id == bulkTurnId, sameProject ? previous : null);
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
        Quote = unsent.Count > 0 ? new(AgentChatSession.NotSentNotice(unsent.Select(entry => entry.Text))) : null;
        // A passing line never hides the session's action, such as Continue: both show, with that action (#114 C2).
        // A reset of the composer's aim shows only while that aim hasn't moved since (#114 F3, YM1, ZM1).
        var shown = localNotice is { } posted && (noticeGeneration is not { } generation || generation == aimGeneration) ? posted : null;
        Notice = shown is { } line && sessionNotice is { Action: not null } acting
            ? acting with { Text = $"{line.Text}\n{acting.Text}" }
            : shown ?? sessionNotice;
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
        ClearNotice();
        Refresh();
        try { await openOffer(current, ct); }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (Exception) { PostNotice("Couldn't open the offer. Your project and paid output are intact."); }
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
        if (text is null) ClearNotice();
        else PostNotice(text, action);
        Refresh();
    }

    internal Task SendAsync(string text, CancellationToken ct = default)
    {
        ValidateAimForSend();
        return SendAsync(new AgentRequest(text, [], CurrentAim), ct: ct);
    }

    internal Task SendAsync(AgentRequest request, bool steer = false, CancellationToken ct = default, bool startsNewTurn = false, Action? onAccepted = null)
    {
        if (session is not { } current || SendReason is not null || string.IsNullOrWhiteSpace(request.Text) ||
            (dispatching && !IsRunning)) return Task.CompletedTask;
        current.ReviewLevel = ReadReviewLevel();
        request = request with { Text = request.Text.Trim() };
        Task SendRequest() => current.SendAsync(request, ct, startsNewTurn, () =>
        {
            if (onAccepted is null) return;
            onAccepted();
            current.UpdateProject(project());
        });
        if (!ReferenceEquals(localNotice, sendNotice)) ClearNotice();
        sendNotice = null;
        if (dispatching)
        {
            Refresh();
            Announced?.Invoke(this, new("Message queued.", "chat.message"));
            return steer ? current.SteerAsync(request, ct) : SendRequest();
        }
        lastRequest = request;
        return DispatchAsync(SendRequest);
    }

    internal Task RetryAsync(CancellationToken ct)
    {
        if (SendReason is not null || session is not { } active || lastRequest is not { } request) return Task.CompletedTask;
        // A retry starts from a fresh passing line, as a send does, so a busy error doesn't outlive it (#114 D4).
        ClearNotice();
        return DispatchAsync(() => active.SendAsync(request, ct));
    }

    internal Task ContinueAsync(CancellationToken ct)
    {
        if (SendReason is not null || session is not { } active) return Task.CompletedTask;
        // Continue starts from a fresh passing line, as a send does, so a busy error doesn't outlive it (#114 D4).
        ClearNotice();
        return DispatchAsync(() => active.ResumeAsync(ct));
    }
    internal Task RespondAsync(AgentChatApproval approval, bool allow, CancellationToken ct) =>
        session is { } active ? DispatchAsync(() => active.RespondAsync(approval, allow, ct)) : Task.CompletedTask;

    internal void Keep(string turnId) => Edit("Keep turn", current => AgentTurns.Keep(current, turnId));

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

    internal void KeepEffect(AgentEffectCard card) => Edit($"Keep {card.Title}", current => AgentTurns.KeepEffect(current, card));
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
        Edit(name, current => AgentTurns.UndoEffects(current, cards),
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

    internal void KeepAll() => Edit("Keep all turns", current => AgentTurns.KeepAll(current));

    internal void Undo(string turnId, string? changeId = null, bool confirmed = false) =>
        Edit("Undo turn change", current => AgentTurns.Undo(current, AgentTurns.PlanUndo(current, turnId, changeId), confirmed));
    internal void Redo(string turnId, string changeId) => Edit("Redo turn change", current => AgentTurns.Redo(current, turnId, changeId));

    internal void UndoHandEdit(string turnId, int eventIndex, AgentEvent item) => Edit($"Undo {item.UndoName}",
        current => AgentTurns.UndoHandEdit(current, turnId, eventIndex, item));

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
            if (live.IsPending) current = AgentTurns.Undo(current, AgentTurns.PlanUndo(current, turn.Id));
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
        if (EditReason is { } reason) return new(label, reason);
        try
        {
            var plan = AgentTurns.PlanUndo(project(), turnId, changeId);
            return new(plan.RequiresConfirmation ? "Undo Both" : label, null, plan);
        }
        catch (AgentTurnException error) { return new(label, UndoReason(error)); }
    }

    /// <summary>Every proposal edit, Keep, Undo and choosing a version included, waits while a turn can still publish (#114).</summary>
    private void Edit(string name, Func<Project, Project> edit, Action<Project, Project>? afterEdit = null)
    {
        if (EditReason is not null) return;
        try
        {
            var current = project();
            var next = edit(current);
            // Cleared before the edit lands, as on Mac: a reset the edit's own update posts stays (#114 YW1).
            ClearNotice();
            if (!ReferenceEquals(next, current) && replaceProject(next, name))
            {
                var applied = project();
                session?.UpdateProject(applied);
                afterEdit?.Invoke(current, applied);
            }
        }
        catch (AgentTurnException error) { PostNotice(UndoReason(error)); }
        Refresh();
    }

    private static string UndoReason(AgentTurnException error) => error.Error switch
    {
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
