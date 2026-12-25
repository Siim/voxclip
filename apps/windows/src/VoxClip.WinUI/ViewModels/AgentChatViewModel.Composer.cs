using System.Globalization;
using System.Text.Json;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using Status = VoxClip.Core.Services.LLM.AgentChatSession.SessionStatus;

namespace VoxClip.App.ViewModels;

internal sealed record AgentChatAgent(ConnectorId Id, string Name, string Billing, string? InstallHint = null, string? SignInHint = null, bool? UsesApiKey = null);
internal sealed record AgentChatAnnouncement(string Text, string Activity, bool Queue = false);
internal enum AgentChatKey { None, Send, Steer, Stop, StopAndHold }

internal enum ComposerStopKind { Hidden, Preflight, All, Hold }

internal sealed partial class AgentChatViewModel
{
    private readonly List<AgentContext> attachments = [];
    private readonly HashSet<AgentContext> selectionAttachments = [];
    private readonly HashSet<(string Turn, string Offer)> announcedOffers = [];
    private readonly HashSet<AgentChatSession.TurnKey> announcedQuestions = [];
    /// <summary>Set while a session update is handled (r18 V5). A refresh in it, or one nested in its project update, keeps
    /// the cards current but leaves the question to the update's end, after the progress line and the quote.</summary>
    private int holdsQuestionSpeech;
    private Status? announcedStatus;
    private (string Turn, int Step)? announcedProgress;
    private (string Turn, int Step)? announcedActivityStep;
    private IReadOnlyList<AgentChatActivity.Worker> workerActivity = [];
    private string? workerActivityTurnId;
    private Dictionary<string, string> stepLabels = [];
    private string? lastObservedTurn;
    private AgentMode? chosenMode;
    private bool dispatching;
    private bool stopRequested;
    private Project? clockProject;
    private ProjectClock? projectClock;
    private string draft = "";
    private SkillLibrary skillLibrary = new(new Dictionary<string, string>(), new Dictionary<string, string>());
    private bool skillsDismissed;
    private int skillIndex;
    private int styleKitIndex;
    private bool mentionsDismissed;

    private AgentChatAgent? provider;
    internal AgentChatAgent? Provider
    {
        get => provider;
        set
        {
            provider = value;
            // A placeholder before the probe knows nothing about the sign-in and is never recorded (#112).
            if (value is { Id: ConnectorId.ClaudeCode or ConnectorId.Codex, UsesApiKey: not null }) NoteProbe(value);
        }
    }
    internal Func<AgentMode> DefaultMode { get; set; } = () => AgentMode.Propose;
    /// <summary>The chat agents the picker lists, so the composer can name the pinned one while busy (#112).</summary>
    internal IReadOnlyList<AgentChatAgent> Agents { get; set; } = [];
    /// <summary>The binding the chat would start on now and its agent's short name, or null when it can't start (#112). The
    /// session reads the page's provider only at its idle → busy edge; this is what the Run on header names.</summary>
    internal Func<(AgentChatBinding Binding, string Name)?> CurrentBinding { get; set; } = () => null;
    /// <summary>The editor's live context, read by the session at each admission and step (#112).</summary>
    internal Func<AgentChatSession.Context> ReadLiveContext { get; set; } = () => new();

    /// <summary>While the chat is busy its agent is pinned (#112): the picker and every action that changes the agent wait.</summary>
    internal const string AgentRunningReason = "Stop or finish the running requests to change the agent.";
    /// <summary>Whether the session is busy; held work (waiting for approval or for Run on) isn't.</summary>
    internal bool Busy => session?.IsBusy == true;
    /// <summary>The binding the session pinned for this busy period, or null while idle.</summary>
    internal AgentChatBinding? PinnedBinding => session is { IsBusy: true } active ? active.Binding : null;
    /// <summary>Why the agent can't change now: the picker and the fixes that change the agent wait while the chat is busy.</summary>
    internal string? AgentChangeReason => Busy ? AgentRunningReason : null;
    /// <summary>The binding the app shows and gates on (#112), its one owner: the session's pinned binding while busy, the
    /// provider's while idle. Labels, billing, the Run on header, the mark disclosure, and approval for learnings and skill
    /// drafts read it.</summary>
    internal AgentChatBinding? GateBinding => Busy ? PinnedBinding : CurrentBinding()?.Binding;
    /// <summary>The agent the composer shows, with the billing <see cref="ShownBilling"/> picks (#112).</summary>
    internal AgentChatAgent? ShownAgent => GateBinding is { } gate
        ? (Agents.FirstOrDefault(agent => agent.Id == gate.ConnectorId) ?? (Provider?.Id == gate.ConnectorId ? Provider : null)) is { } agent
            ? agent with { Billing = ShownBilling(gate) } : Provider
        : Provider;

    /// <summary>The billing the agent menu shows next to <paramref name="agent"/> (#112): for the agent the chat shows, the
    /// same answer as the collapsed button; for the others, what their probe found.</summary>
    internal string AgentMenuBilling(AgentChatAgent agent) => ShownAgent is { } shown && shown.Id == agent.Id ? shown.Billing : agent.Billing;

    /// <summary>The billing the agent label shows (#112): <see cref="BillingFinding"/> of the binding the chat shows (the
    /// pinned one while busy), the same answer a priced row's Allow and a learning's Approve read; the pinned binding's own
    /// check counts by recency like any other. Billing never changes what the gates compare.</summary>
    private string ShownBilling(AgentChatBinding gate) => BillingFinding(gate) is { Label: { } label } ? label : gate.Billing;

    /// <summary>How a binding bills (#112): the newest, on <see cref="AgentChatSession.NextBillingRecency"/>, of the app's
    /// completed probe of its own connector and CLI path, the chat's newest check of that connector and path, and a priced
    /// prepare that found this exact binding billed to a key. Whether it bills to a key (null when the newest couldn't tell)
    /// and its label; null when nothing has looked yet.</summary>
    private (bool? UsesKey, string? Label)? BillingFinding(AgentChatBinding binding)
    {
        (bool? UsesKey, string? Label, long Recency)? newest =
            cliProbes.TryGetValue(ProbeKey(binding.ConnectorId, binding.CliPath), out var probe)
                ? (probe.UsesKey, AgentChatBinding.BillingLabel(binding.ConnectorId, probe.UsesKey), probe.Recency) : null;
        if (session?.CheckedBillingFor(binding.ConnectorId, binding.CliPath) is { } check && check.Sequence > (newest?.Recency ?? 0))
            newest = (check.UsesKey, check.Label, check.Sequence);
        if (session?.NeedsApprovalRecency(binding.Key) is { } found && found > (newest?.Recency ?? 0))
            newest = (true, AgentChatBinding.BillingLabel(binding.ConnectorId, true), found);
        return newest is { } seen ? (seen.UsesKey, seen.Label) : null;
    }

    /// <summary>The CLI path the app runs a connector from, for keying its sign-in probe (#112).</summary>
    internal Func<ConnectorId, string> CliPathOf { get; set; } = _ => "";

    // What each completed probe found a CLI's sign-in to be, by connector and CLI path, and its recency (#112).
    private readonly Dictionary<string, (bool? UsesKey, long Recency)> cliProbes = new(StringComparer.Ordinal);

    private static string ProbeKey(ConnectorId id, string cliPath) => $"{id}:{cliPath}";

    private void NoteProbe(AgentChatAgent agent) =>
        cliProbes[ProbeKey(agent.Id, CliPathOf(agent.Id))] = (agent.UsesApiKey, session?.NextBillingRecency() ?? 0);

    /// <summary>The page's probe of the chat's provider completed (#112): what it found, even an unknown sign-in, is now the
    /// newest word on that connector and CLI path.</summary>
    internal void ProbeCompleted()
    {
        if (Provider is not { Id: ConnectorId.ClaudeCode or ConnectorId.Codex } shown) return;
        NoteProbe(shown);
        SignInChanged();
    }

    // A sign-in answer changed (a probe, a check or a priced prepare, #112): this chat's rows, and the open Learnings pane's
    // lines, look again. The learnings model's change refreshes this chat; this chat's own refresh never notifies it back.
    private void SignInChanged()
    {
        if (Learnings is { } learnings) learnings.RowsChanged();
        else Refresh();
    }

    // Whether a CLI binding bills to a key (#112): its BillingFinding, else the picker's entry before anything looked.
    private bool? CliUsesKey(AgentChatBinding binding, bool? offered) => BillingFinding(binding) is { } found ? found.UsesKey : offered;

    /// <summary>The mark's privacy note for the agent the chat shows, or null with no agent: what goes is what is sent (#112).</summary>
    internal string? MarkSendNote => ShownAgent is not { } shown ? null : new LlmCatalog().SupportsImages(shown.Id)
        ? "On send: one small marked frame goes to this connector if it accepts images. Otherwise, only the time and coordinates go."
        : "On send: only the mark’s time and coordinates go to this connector.";

    /// <summary>Spending approval for a learning or a skill draft (#112): whether the thread allowed the binding it really
    /// sends to.</summary>
    internal bool KeyApproved(AgentChatBinding? binding) => binding is not null && session?.IsApproved(binding) == true;

    /// <summary>The binding a learning or a skill draft from a turn on <paramref name="wireId"/> and <paramref name="model"/>
    /// sends to (#112): the connector it goes through (<see cref="RequestConnector"/>) with that turn's model, never just the
    /// model the chat shows. Null when that connector isn't the chat's, so it asks for approval.</summary>
    internal AgentChatBinding? RequestBinding(string wireId, string model) =>
        GateBinding is { } gate && Enum.TryParse<ConnectorId>(wireId.Replace("-", ""), true, out var id) && id == gate.ConnectorId
            ? gate with { Model = model, EstimatedUSD = Estimate(model) } : null;

    /// <summary>The binding a learning or a skill draft on another connector than the chat's sends to (#112): that connector
    /// with the turn's model, or null when the app can't name it. The page supplies one with the connector's own settings.</summary>
    internal Func<ConnectorId, string, AgentChatBinding?> ConnectorBinding { get; set; } = (id, model) => new(id, model);

    /// <summary>The chat agent the app offers for <paramref name="id"/>: a picker entry, the provider, or the one the chat
    /// would start on.</summary>
    private (string Name, bool? UsesApiKey)? OfferedAgent(ConnectorId id) =>
        (Agents.FirstOrDefault(agent => agent.Id == id) ?? (Provider?.Id == id ? Provider : null)) is { } agent ? (agent.Name, agent.UsesApiKey)
        : CurrentBinding() is { } current && current.Binding.ConnectorId == id ? (current.Name, null)
        : PinnedBinding?.ConnectorId == id ? (id.ToString(), null) : null;

    /// <summary>The one lookup for a learning or a skill draft from a turn on <paramref name="wireId"/> and
    /// <paramref name="model"/> (#112): exactly one of ready, needing this thread's Allow for that exact binding, or
    /// unavailable with a reason that names the connector and model.</summary>
    internal PricedBinding PricedBindingFor(string wireId, string model)
    {
        var label = PricedLabel(wireId, model);
        if (!Enum.TryParse<ConnectorId>(wireId.Replace("-", ""), true, out var id) || OfferedAgent(id) is not { } offered ||
            (RequestBinding(wireId, model) ?? ConnectorBinding(id, model)) is not { } binding)
            return new PricedBinding.Unavailable($"{label} isn’t available now.");
        bool? usesKey = id switch
        {
            ConnectorId.ClaudeCode or ConnectorId.Codex => CliUsesKey(binding, offered.UsesApiKey),
            ConnectorId.Ollama or ConnectorId.LmStudio or ConnectorId.AppleFoundation => false,
            _ => true,
        };
        if (usesKey is null) return new PricedBinding.Unavailable($"Select {label} in the chat to check how it’s signed in.");
        return usesKey == false || KeyApproved(binding) ? new PricedBinding.Ready(binding) : new PricedBinding.NeedsApproval(binding);
    }

    /// <summary>The name a binding's Allow and reasons use: its connector and model.</summary>
    internal string PricedLabel(string wireId, string model)
    {
        var name = Enum.TryParse<ConnectorId>(wireId.Replace("-", ""), true, out var id) ? OfferedAgent(id)?.Name ?? wireId : wireId;
        return $"{name} · {model}";
    }

    /// <summary>The binding a priced action prepares its quote for: only one that is ready (#112).</summary>
    internal AgentChatBinding? ReadyBinding(string wireId, string model) =>
        PricedBindingFor(wireId, model) is PricedBinding.Ready ready ? ready.Binding : null;

    /// <summary>A priced row's Allow as the row showed it (#112): the exact binding, and the session and thread it was shown
    /// for.</summary>
    internal sealed record PricedOffer(string WireId, string Model, AgentChatBinding Binding, AgentChatSession? Session, string? ThreadId);

    /// <summary>The Allow a priced row shows now, or null when its binding needs none.</summary>
    internal PricedOffer? PricedOfferFor(string wireId, string model) =>
        PricedBindingFor(wireId, model) is PricedBinding.NeedsApproval needed
            ? new(wireId, model, needed.Binding, session, project().AgentThread?.Id) : null;

    /// <summary>The inline Allow on a priced action's own row (#112): it grants exactly the binding the row showed. At the click
    /// it looks again only to compare: when the session, the thread or the binding's key changed since, it grants nothing and
    /// the row shows what it needs now. When the banner held the thread for the same binding and the agent changed since, the
    /// hold ends as Not Now ends it and the reason shows on the row.</summary>
    internal bool AllowPriced(PricedOffer offer, string row)
    {
        if (session is not { } active || !ReferenceEquals(active, offer.Session) || project().AgentThread?.Id != offer.ThreadId ||
            PricedBindingFor(offer.WireId, offer.Model) is not PricedBinding.NeedsApproval now || now.Binding.Key != offer.Binding.Key)
        {
            Refresh();
            return false;
        }
        if (active.Allow(offer.Binding) is { } refusal) allowRefusals[row] = new(offer.Binding.Key, Approval, refusal);
        else allowRefusals.Remove(row);
        Refresh();
        return true;
    }

    /// <summary>A priced prepare found <paramref name="binding"/> billed to a key this thread hasn't allowed (#112): its row
    /// then offers Allow for it, whatever an older probe said.</summary>
    internal void NoteNeedsApproval(AgentChatBinding? binding)
    {
        if (binding is null || session is not { } active) return;
        active.NoteNeedsApproval(binding);
        SignInChanged();
    }

    // Why a row's Allow ended the banner's hold instead of releasing it (#112): the binding it granted, the hold as the refusal
    // left it, and the reason.
    private sealed record AllowRefusal(string Key, AgentChatApproval? Hold, string Reason);

    // Each refused Allow, by the row that was clicked (#112): a turn's skill draft row by turn ID, a learning line by its ID.
    private readonly Dictionary<string, AllowRefusal> allowRefusals = new(StringComparer.Ordinal);

    /// <summary>The row's next priced step starts, so its refused Allow's reason has been read (#112).</summary>
    internal void ClearAllowRefusal(string row)
    {
        if (allowRefusals.Remove(row)) Refresh();
    }

    /// <summary>Why the Allow on <paramref name="row"/>, for <paramref name="wireId"/> and <paramref name="model"/>, ended the
    /// banner's hold instead of releasing it, or null (#112). Only the clicked row shows it, and only while the hold and that
    /// row's binding are as the refusal left them.</summary>
    internal string? AllowRefusalReason(string row, string wireId, string model) =>
        allowRefusals.TryGetValue(row, out var refused) && refused.Hold == Approval && PricedBindingFor(wireId, model) switch
        {
            PricedBinding.Ready ready => ready.Binding.Key,
            PricedBinding.NeedsApproval needed => needed.Binding.Key,
            _ => null,
        } == refused.Key ? refused.Reason : null;

    /// <summary>The per-reply estimate a binding on <paramref name="model"/> carries.</summary>
    internal static (decimal Minimum, decimal Maximum)? Estimate(string model) => model == "claude-sonnet-5-5" ? (0.02m, 0.06m) : null;

    /// <summary>The connector a learning or a skill draft on <paramref name="wireId"/> sends through: the pinned one while
    /// busy, or null for Settings' connector while idle, so it is the binding its approval was checked for (#112).</summary>
    internal ILlmConnector? RequestConnector(string wireId) =>
        Busy && PinnedBinding is { } pinned && Enum.TryParse<ConnectorId>(wireId.Replace("-", ""), true, out var id) &&
        id == pinned.ConnectorId ? session?.PinnedConnector : null;

    /// <summary>Whether the last check's Unavailable status was about the agent the chat would use now.</summary>
    private bool UnavailableIsCurrent => session?.LastBinding is not { } checkedBinding
        || (PinnedBinding is { } pinned ? checkedBinding.Key == pinned.Key : CurrentBinding()?.Binding.Key == checkedBinding.Key);
    internal Func<bool> CanTopUp { get; set; } = () => true;
    internal event EventHandler<AgentChatAnnouncement>? Announced;
    /// <summary>The composer's words are gone, so it aims at the clip, or at the full take when no clip is open (#114 H5).</summary>
    internal static string MissingWordsNotice(string? clip) =>
        "The words you pointed at are gone. Aiming at " + (clip is null ? "the full take." : "the clip.");
    internal const string MarkCutNotice = "The marked frame was cut. Mark it again.";
    internal const string PictureUnavailableNotice = "Picture not available for that message, so Claude gets the mark’s position.";
    /// <summary>A message's marked frame was cut, so it went out with <paramref name="fallback"/>: its clip, or the full take.
    /// The message may be a queued one, a steer or the turn's own on a later step or a retry (#114 H1, QW1).</summary>
    internal static string MarkCutRequestNotice(AgentAim fallback) =>
        "A message’s marked frame was cut, so it went out with " + (fallback.ClipId is null ? "the full take." : "its clip.");
    /// <summary>What a request with more marks than pictures carried: <paramref name="pictures"/> pictures went and
    /// <paramref name="positions"/> marks went as positions only (#114 I1).</summary>
    internal static string PicturesCappedNotice(int pictures, int positions) =>
        (pictures == 0 ? "No pictures" : pictures == 1 ? "1 picture" : $"{pictures} pictures") + " went with those messages, so Claude gets the "
        + (pictures == 0 ? "" : "other ") + (positions == 1 ? "mark’s position." : $"{positions} marks’ positions.");
    /// <summary>The composer's aim; null aims at the open clip, or the full take. Every change moves the aim generation on
    /// when the effective aim changes (#114 ZM1).</summary>
    internal AgentAim? Aim
    {
        get => composerAim;
        private set
        {
            composerAim = value;
            NoteAim();
        }
    }
    private AgentAim? composerAim;
    internal Action? UndoPictureMark { get; set; }
    internal AgentAim CurrentAim => Aim ?? AgentAim.Clip(project().Edits.ActiveClipId);
    internal IReadOnlyList<AgentContext> Attachments => attachments;
    internal string Placeholder => CurrentAim.Kind switch
    {
        AgentAimKind.Moment => "Ask about this moment…",
        AgentAimKind.Mark => "Ask about this mark…",
        AgentAimKind.Range => "Ask about this range…",
        AgentAimKind.Words => "Say this more simply…",
        AgentAimKind.Change => "Ask about this change…",
        _ => IsRunning ? "Queue a follow-up…" : Turns.Count == 0 ? "Tell VoxClip what to make…" : "Tell VoxClip what to change…",
    };
    internal string Draft
    {
        get => draft;
        set
        {
            if (draft == value) return;
            var previous = HighlightedStyleKit?.Id;
            if (value.StartsWith('/') && !draft.StartsWith('/')) skillLibrary = LoadSkills();
            if (!value.StartsWith('/')) skillsDismissed = false;
            draft = value;
            // Emptied once, whatever the creator writes next is theirs (review 3c).
            if (string.IsNullOrWhiteSpace(value)) DraftIsNotCreators = false;
            RefreshEditIfChanged();
            skillIndex = 0;
            styleKitIndex = 0;
            mentionsDismissed = false;
            if (HighlightedStyleKit is { } kit && kit.Id != previous)
                Announced?.Invoke(this, new(StyleKitAccessibilityName(kit), "chat.style-kit"));
        }
    }
    /// <summary>The composer holds words the creator didn't write (review 3c): a request an answer button or a chip sent that
    /// came back here, by a refusal or by Edit. A send from it isn't the creator's (<see cref="AgentRequest.WrittenByCreator"/>)
    /// until the composer has been emptied once; text added to it doesn't change that. Memory only.</summary>
    internal bool DraftIsNotCreators { get; private set; }
    internal ResolvedSkill? ChosenSkill { get; private set; }
    internal StyleKit? ChosenStyleKit { get; private set; }
    internal Func<StyleKitLibrary>? OpenStyleKits { get; init; }

    internal string? MentionQuery
    {
        get
        {
            var at = Draft.LastIndexOf('@');
            return !mentionsDismissed && !SkillPickerOpen && at >= 0 && (at == 0 || char.IsWhiteSpace(Draft[at - 1])) &&
                Draft[(at + 1)..] is { } query && !query.Contains('\n') && !query.Contains('\r') ? query : null;
        }
    }

    internal StyleKit? HighlightedStyleKit => MentionQuery is { } query ? StyleKitMatches(query).ElementAtOrDefault(styleKitIndex) : null;

    internal string StyleKitAccessibilityName(StyleKit kit) =>
        $"{kit.Name}, {(kit.Id == CurrentStyleKitId ? "Current kit" : "Not current")}, {kit.Summary()}";

    internal bool MoveStyleKitHighlight(int offset)
    {
        if (MentionQuery is not { } query) return false;
        var matches = StyleKitMatches(query);
        var count = matches.Count;
        if (count == 0) return false;
        var previousIndex = styleKitIndex % count;
        styleKitIndex = (previousIndex + offset + count) % count;
        if (styleKitIndex != previousIndex)
            Announced?.Invoke(this, new(StyleKitAccessibilityName(matches[styleKitIndex]), "chat.style-kit"));
        return true;
    }

    internal bool DismissMentions()
    {
        if (MentionQuery is null) return false;
        mentionsDismissed = true;
        return true;
    }

    internal IReadOnlyList<StyleKit> StyleKitMatches(string query)
    {
        try { return OpenStyleKits?.Invoke().List().Where(kit => kit.Name.Contains(query, StringComparison.CurrentCultureIgnoreCase) ||
            kit.MentionName().Contains(query, StringComparison.OrdinalIgnoreCase)).Take(8).ToArray() ?? []; }
        catch (Exception error) when (error is IOException or FormatException or UnauthorizedAccessException or VoxClipException) { return []; }
    }

    internal string? CurrentStyleKitId
    {
        get
        {
            try { return project().StyleKit?.Id ?? OpenStyleKits?.Invoke().DefaultId; }
            catch (Exception error) when (error is IOException or FormatException or UnauthorizedAccessException or VoxClipException) { return null; }
        }
    }

    internal void PickStyleKit(StyleKit kit)
    {
        ChosenStyleKit = kit;
        if (Draft.LastIndexOf('@') is var at && at >= 0) Draft = Draft[..at];
    }

    internal void RemoveStyleKit()
    {
        ChosenStyleKit = null;
        RefreshEditIfChanged();
    }
    private string? SkillQuery => Draft.StartsWith('/') && !Draft.Contains('\r') && !Draft.Contains('\n') ? Draft[1..] : null;
    internal bool SkillPickerOpen => SkillQuery is not null && !skillsDismissed;
    internal IReadOnlyList<SkillLibrary.Entry> SkillMatches => SkillPickerOpen ? skillLibrary.Matching(SkillQuery ?? "") : [];
    private SkillLibrary.Entry[] EnabledSkills
    {
        get
        {
            var entries = SkillMatches.Where(skill => skill.Resolved is not null).ToArray();
            return entries.Where(skill => skill.Preference.Starred).Concat(SkillLibrary.Categories.SelectMany(category =>
                entries.Where(skill => skill.Category == category && !skill.Preference.Starred))).ToArray();
        }
    }
    internal SkillLibrary.Entry? HighlightedSkill => EnabledSkills.ElementAtOrDefault(skillIndex);

    internal void MoveSkillHighlight(int offset)
    {
        var count = EnabledSkills.Length;
        if (count > 0) skillIndex = (skillIndex + offset + count) % count;
    }
    internal void PickHighlightedSkill() { if (HighlightedSkill is { } skill) PickSkill(skill); }
    internal void PickSkill(SkillLibrary.Entry entry)
    {
        if (entry.Resolved is not { } skill) return;
        ChosenSkill = skill;
        Draft = "";
    }
    internal void DismissSkills() => skillsDismissed = true;
    internal void RemoveSkill()
    {
        ChosenSkill = null;
        RefreshEditIfChanged();
    }

    internal void RefreshSkillLibrary()
    {
        if (!SkillPickerOpen && ChosenSkill is null) return;
        skillLibrary = LoadSkills();
        skillIndex = 0;
        if (ChosenSkill is { } chosen) ChosenSkill = skillLibrary.EnabledSkill(chosen.Name);
        Refresh();
    }

    private SkillLibrary LoadSkills()
    {
        var root = data?.Root ?? (TestProcess.IsRunning && string.IsNullOrEmpty(Environment.GetEnvironmentVariable("VOXCLIP_DATA_DIR"))
            ? null : DataLocations.Resolve().Root);
        try { return SkillLibrary.Load(SharedResources.ResolveRoot(), root); }
        catch (VoxClipException) { return new(new Dictionary<string, string>(), new Dictionary<string, string>()); }
    }
    internal string? DraftReason => SendReason ?? (SkillPickerOpen ? "Choose a skill or enter a message." :
        ChosenSkill is null && ChosenStyleKit is null && string.IsNullOrWhiteSpace(Draft) ? "Enter a message to send." : null);
    internal string? OptionReason => Approval is not null ? "Answer the key approval first." :
        PublishReason("change this setting") ?? editReason();
    /// <summary>Why the agent can't change now: the busy period's agent is pinned until it ends (#112); held work doesn't lock
    /// the picker.</summary>
    internal string? ProviderReason => AgentChangeReason ?? editReason();
    /// <summary>The composer's Stop is there whenever the chat is busy (#112). A question ends its turn, so it keeps nothing
    /// busy.</summary>
    internal bool StopAvailable => IsRunning || Busy;
    internal bool CanStop => StopAvailable && !stopRequested;
    internal AgentChatActivity Activity => session?.GetActivity(workerActivity) ??
        new(new Status.Idle(), null, null, null, null, [], workerActivity);

    internal TimeSpan ElapsedTime(DateTimeOffset? at = null)
    {
        var snapshot = Activity;
        if (snapshot.StartedAt is not { } start) return TimeSpan.Zero;
        var elapsed = (snapshot.EndedAt ?? at ?? DateTimeOffset.UtcNow) - start;
        return elapsed < TimeSpan.Zero ? TimeSpan.Zero : elapsed;
    }

    internal string? CurrentStepLabel => Activity.ActiveStep is { } step ? StepLabelFor(step) : null;

    private string StepLabelFor(AgentChatActivity.Step step)
    {
        var label = stepLabels.GetValueOrDefault(step.LabelKey, "Working");
        var clip = project().Edits.Clips.FirstOrDefault(item => item.Id == step.TargetClipId);
        var target = clip is null ? "the edit"
            : string.IsNullOrEmpty(clip.Title) ? (ClipNumber(clip.Id) is { } number ? $"Clip {number}" : "Clip") : clip.Title;
        return label.Replace("{target}", target, StringComparison.Ordinal);
    }

    internal string? FoldedActivitySummary
    {
        get
        {
            var steps = Activity.FinishedSteps;
            if (steps.Count == 0) return null;
            return StepSummary(steps.Count, Seconds(ElapsedTime()));
        }
    }

    internal static string WorkerLabel(AgentChatActivity.Worker worker) => $"Clip {worker.ClipNumber}";
    internal void UpdateWorkerActivity(IReadOnlyList<AgentChatActivity.Worker> workers)
    {
        var previous = workerActivity;
        if (previous.Count == 0 && workers.Count != 0) workerActivityTurnId = Activity.TurnId;
        workerActivity = workers;
        Changed?.Invoke(this, EventArgs.Empty);
        foreach (var worker in workers)
        {
            var old = previous.FirstOrDefault(item => item.Id == worker.Id);
            if (old?.State == worker.State) continue;
            Announced?.Invoke(this, new(WorkerRow(worker, worker.StartedAt).Announcement, $"chat.worker.{worker.Id}", Queue: true));
        }
    }

    private static Dictionary<string, string> LoadStepLabels(string? sharedRoot)
    {
        if (sharedRoot is null) return [];
        try
        {
            var path = Path.Combine(sharedRoot, "fixtures", "agent-activity", "step-labels.json");
            return JsonSerializer.Deserialize<Dictionary<string, string>>(File.ReadAllText(path)) ?? [];
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException) { return []; }
    }

    private void AnnounceActivityStep()
    {
        var snapshot = Activity;
        if (snapshot.TurnId is not { } id || snapshot.ActiveStep is not { } step || announcedActivityStep == (id, step.Ordinal) ||
            CurrentStepLabel is not { } label) return;
        announcedActivityStep = (id, step.Ordinal);
        Announced?.Invoke(this, new(label, "chat.step", Queue: true));
    }
    internal AgentMode Mode => project().AgentThread?.Mode ?? chosenMode ?? DefaultMode();
    internal string? CapLine => cap() is { } funds ? $"Cap {Dollars(funds.Cap)} · {Dollars(funds.Remaining)} left" : null;
    internal string? CapRemainingLabel => cap() is { } funds ? $"{Dollars(funds.Remaining)} left" : null;

    /// <summary>Set once the page closed the chat (r23 C4): a send still finishing then touches nothing of the page.</summary>
    private bool sessionClosed;

    /// <summary>Closes the chat's one session when the page goes (#112): the only place it closes.</summary>
    internal void CloseSession()
    {
        // Held charges settle first, while their receipts can still reach the project (r24 D3).
        SettleCharges();
        sessionClosed = true;
        leaseWaitCts?.Cancel();
        leaseWaitCts?.Dispose();
        leaseWaitCts = null;
        waitingLeaseAnswers.Clear();
        if (session is not null)
        {
            // Every reader of the page goes before the close (r23 C4): a run the close stops can still be finishing its
            // preparation, and it then reads the session's own defaults, never this chat or its page.
            session.OnChange = null;
            session.SaveProposal = null;
            session.BeforeStartAsync = null;
            session.MarkCut = null;
            session.WriteReason = null;
            session.AdmitsRunningRow = null;
            session.AcceptResume = null;
            session.PicturesCapped = null;
            session.PictureUnavailable = null;
            session.ReadLiveContext = null;
            session.ReadReviewLevel = null;
            session.MarkedFrame = null;
            session.Close();
        }
        session = null;
        ReleaseChatLeaseIfIdle(force: true);
    }

    internal static string ModeTitle(AgentMode mode) => mode == AgentMode.Claude ? "Claude does it all" : "Propose";

    internal bool SetMode(AgentMode mode)
    {
        if (OptionReason is not null || Mode == mode || mode == AgentMode.AskFirst) return false;
        // A chat setting is a decision: the line from before it goes once the mode changes (#114 J4).
        if (!Decide(() =>
        {
            var current = project();
            if (current.AgentThread is { } thread && !replaceProject(current with { AgentThread = thread with { Mode = mode } }, "Change chat mode")) return false;
            chosenMode = mode;
            return true;
        })) return false;
        session?.UpdateProject(project());
        Refresh();
        Announced?.Invoke(this, new($"Mode: {ModeTitle(mode)}.", "chat.mode"));
        return true;
    }

    internal void Attach(AgentContext context)
    {
        selectionAttachments.Remove(context);
        if (attachments.Contains(context)) return;
        attachments.Add(context);
        Refresh();
        Announced?.Invoke(this, new($"Attached: {AttachmentLabel(context)}.", "chat.context"));
    }

    internal void AttachSelection(IEnumerable<AgentContext> contexts, bool adding)
    {
        if (!adding)
        {
            attachments.RemoveAll(selectionAttachments.Contains);
            selectionAttachments.Clear();
        }
        var added = contexts.Where(context => !attachments.Contains(context)).Distinct().ToArray();
        foreach (var context in added)
        {
            selectionAttachments.Add(context);
            attachments.Add(context);
        }
        Refresh();
        if (added.Length > 0) Announced?.Invoke(this, new($"Attached: {string.Join(", ", added.Select(AttachmentLabel))}.", "chat.context"));
    }

    internal void Remove(AgentContext context)
    {
        selectionAttachments.Remove(context);
        if (!attachments.Remove(context)) return;
        RefreshEditIfChanged();
        Refresh();
        Announced?.Invoke(this, new($"Removed {AttachmentLabel(context)}.", "chat.context"));
    }

    internal AgentRequest? TakeDraft()
    {
        // The draft keeps the skill's name; its effective text is read at send, so a Save or Restore in Settings reaches it.
        if (ChosenSkill is { } chosen)
        {
            ChosenSkill = LoadSkills().EnabledSkill(chosen.Name);
            if (ChosenSkill is null)
            {
                Refresh();
                return null;
            }
        }
        if (DraftReason is not null) return null;
        ValidateAimForSend();
        var text = string.IsNullOrWhiteSpace(Draft) && ChosenSkill is { } skill ? $"/{skill.Name}" :
            string.IsNullOrWhiteSpace(Draft) && ChosenStyleKit is { } kit ? $"Apply @{kit.MentionName()}." :
            SkillQuery is not null ? Draft : Draft.Trim();
        // Only the composer's own text is the creator's: an answer button or a chip sends the model's or the app's words, also
        // when it comes back into the composer.
        var request = new AgentRequest(text, attachments.ToArray(), CurrentAim, ChosenSkill, ChosenStyleKit) { WrittenByCreator = !DraftIsNotCreators };
        ChosenSkill = null;
        ChosenStyleKit = null;
        Draft = "";
        attachments.Clear();
        selectionAttachments.Clear();
        Refresh();
        return request;
    }

    // Requests the composer's Stop cancels: running turns and those still checking their connector.
    internal int StopAllCount => Math.Max(Activity.StoppableRequestCount, WorkingRows.Count);

    /// <summary>One running row owns Stop. One run with waiting work is Stop and hold. A check with no running row keeps
    /// Stop. Several stoppable requests are Stop all.</summary>
    internal ComposerStopKind ComposerStop
    {
        get
        {
            if (!StopAvailable) return ComposerStopKind.Hidden;
            if (StopAllCount > 1) return ComposerStopKind.All;
            if (WorkingRows.Count > 0) return QueuedBubbles.Count > 0 ? ComposerStopKind.Hold : ComposerStopKind.Hidden;
            return ComposerStopKind.Preflight;
        }
    }

    internal string ComposerStopLabel => ComposerStop switch
    {
        ComposerStopKind.All => $"Stop all ({StopAllCount})",
        ComposerStopKind.Hold => "Stop and hold",
        _ => "Stop",
    };

    internal string ComposerStopHelp => ComposerStop switch
    {
        ComposerStopKind.All => $"Stop all {StopAllCount} running requests at the next safe point",
        ComposerStopKind.Hold => "Stop this request and hold queued work. Escape.",
        _ => "Stop at the next safe point",
    };

    /// <summary>A card's answer (#114 V4, XW1; #112): an ordinary request with the option's text that answers its own card. It
    /// keeps the composer's chip and attached context only when the chip (its stored aim, never the open clip it falls back
    /// to) resolves inside the asking turn's scope; otherwise it aims at that scope, its clip or the full take. The draft stays
    /// as typed. Null when the card can't answer now.</summary>
    internal AgentRequest? TakeAnswer(AgentChatSession.TurnKey turn, string answer)
    {
        if (OpenQuestions.FirstOrDefault(card => card.Turn == turn) is not { } open || QuestionReason(turn) is not null) return null;
        if (!ChipResolvesInside(open.Scope))
        {
            Refresh();
            return new AgentRequest(answer.Trim(), [], AgentAim.Clip(open.Scope.TargetClipId));
        }
        ValidateAimForSend();
        var request = new AgentRequest(answer.Trim(), attachments.ToArray(), CurrentAim);
        attachments.Clear();
        selectionAttachments.Clear();
        Refresh();
        return request;
    }

    /// <summary>Whether the composer's own chip resolves inside <paramref name="scope"/>: a mark, range or words on that clip,
    /// or any chip for a full-take question (#114 V4, #112).</summary>
    private bool ChipResolvesInside(AgentChatScope scope)
    {
        if (Aim is not { } chip) return false;
        if (scope.TargetClipId is not { } clip) return true;
        if (chip.Kind == AgentAimKind.Change) return AgentChatScope.Resolve(new AgentRequest("", [], chip), project()) == scope;
        return chip.ClipId == clip;
    }

    internal void Stop()
    {
        if (!CanStop || session is not { } current) return;
        stopRequested = true;
        current.Stop();
        Refresh();
    }

    internal void StopFromComposer()
    {
        if (!CanStop || session is null) return;
        var command = ComposerStop;
        var count = StopAllCount;
        Stop();
        var text = command switch
        {
            ComposerStopKind.All => $"Stopping all {count} requests.",
            ComposerStopKind.Hold => "Stopping this request and holding queued work.",
            _ => "Stopping request.",
        };
        Announced?.Invoke(this, new(text, "chat.stop"));
    }

    internal static AgentChatKey ComposerKey(string key, bool shift, bool control, bool alt, bool empty, bool running,
        bool? stoppable = null, bool holdQueue = false) => key switch
    {
        "Enter" when !shift && !alt => control && running ? AgentChatKey.Steer : AgentChatKey.Send,
        "Escape" when !shift && !control && !alt && empty && holdQueue => AgentChatKey.StopAndHold,
        "Escape" when !shift && !control && !alt && empty && (stoppable ?? running) => AgentChatKey.Stop,
        _ => AgentChatKey.None,
    };

    internal bool PointAt(AskClaudeSelection selection)
    {
        var clock = ClockForProject();
        var aim = selection.Kind switch
        {
            AskClaudeSelection.Scope.Clip clip when project().Edits.Clips.Any(item => item.Id == clip.Id) => AgentAim.Clip(clip.Id),
            AskClaudeSelection.Scope.Words words when words.First >= 0 && words.Last >= words.First && words.Last < clock.Words.Count =>
                WordAim(clock.Words.Skip(words.First).Take(words.Last - words.First + 1).Select(word => word.Id)),
            AskClaudeSelection.Scope.Time time => RangeAim(selection.ClipId, time.Start, time.End),
            _ => null,
        };
        if (aim is null) return false;
        SetAim(aim);
        return true;
    }

    internal AgentAim? RangeAim(string? clipId, double sourceStart, double sourceEnd)
    {
        if (!double.IsFinite(sourceStart) || !double.IsFinite(sourceEnd) || sourceEnd <= sourceStart) return null;
        try
        {
            var current = project();
            var timeline = RenderCallerInputs.Timeline(current, clipId);
            var start = timeline.MapTime(Math.Max(0, sourceStart));
            var end = timeline.MapEndTime(Math.Max(0, sourceEnd));
            var fps = WorkspaceEditor?.TimelineFrameRate ?? 30;
            return new AgentAim(AgentAimKind.Range, ClipId: clipId, Start: start, End: end).Normalized(timeline.Duration, fps, timeline.SampleRate);
        }
        catch (VoxClipException) { return null; }
    }

    internal AgentAim? WordAim(IEnumerable<string> wordIds)
    {
        var ids = wordIds.Distinct(StringComparer.Ordinal).ToArray();
        var clock = ClockForProject();
        var key = ids.Length == 0 ? null : clock.RegionOf(ids[0])?.Key;
        return key is not null && ids.All(id => clock.RegionOf(id)?.Key == key) ? AgentAim.Words(key, ids) : null;
    }

    internal void SetAim(AgentAim? aim)
    {
        if (Aim == aim) return;
        Aim = aim;
        ValidateAim();
        Refresh();
    }

    private void ValidateAim()
    {
        if (Aim is { Kind: AgentAimKind.Mark } mark)
        {
            // A mark follows its source frame on the clip clock; a trim or delete that cuts the frame drops it (ADR-R48).
            if (mark.ResolvingMark(project()) is { } placed)
            {
                if (!placed.Equals(mark)) Aim = placed;
                return;
            }
            Aim = null;
            PostReset(MarkCutNotice);
            return;
        }
        if (Aim is not { Kind: AgentAimKind.Words } aim) return;
        if (WordAim(aim.WordIds ?? []) is { } available && available.RecordingKey == aim.RecordingKey) return;
        Aim = null;
        PostReset(MissingWordsNotice(project().Edits.ActiveClipId));
    }

    /// <summary>The chat's one session (#112), made when the chat attaches. <paramref name="provider"/> is read only at each
    /// idle → busy edge; a Send, and any marked frame with it, goes only to the connector it pinned (ADR-R48).</summary>
    internal AgentChatSession NewSession(Project project, string root, Func<AgentChatProvision> provider, string? projectPath = null,
        AgentChatWorkers? agentWorkers = null, FrameMarkComposer? marks = null, Func<AgentAim, CancellationToken, Task<LlmImage?>>? recapture = null)
    {
        var composer = marks ?? new FrameMarkComposer();
        return new(project, root, provider, projectPath: projectPath, agentWorkers: agentWorkers)
        {
            MarkedFrame = (aim, ct) => MarkedImageAsync(aim, composer, recapture, ct)
        };
    }

    /// <summary>Undo the latest mark; a mark restored from a saved turn has no earlier aim here, so it returns to the clip.</summary>
    internal bool UndoMark(FrameMarkComposer composer)
    {
        if (composer.Undo(Aim) is { } entry) SetAim(entry.Previous);
        else if (Aim is { Kind: AgentAimKind.Mark }) SetAim(null);
        else return false;
        return true;
    }

    /// <summary>A restored mark's picture at Send (ADR-R48): the viewer's still through the same pipeline and look as the first
    /// capture, at the edited time from the Core mapping of the project the viewer shows. Only when the viewer shows the mark's
    /// clip, is paused and shows the After state; otherwise null, and Claude gets the mark's position. A restored mark never
    /// reads its recording file directly: that frame would skip the clip's crop, blur and look.</summary>
    internal static async Task<LlmImage?> RecaptureMarkAsync(AgentAim aim, Project? shown, string? viewerClipId, bool viewerPaused,
        bool showsAfter, Func<double, FrameMark, CancellationToken, Task<LlmImage?>>? viewer, CancellationToken ct)
    {
        if (viewer is null || !viewerPaused || !showsAfter || shown is null || aim.ClipId != viewerClipId ||
            aim.Shape is not { } shape || aim.FrameTime(shown) is not { } time) return null;
        try { return await viewer(time.Edited, shape, ct); }
        catch (Exception error) when (error is not OperationCanceledException) { return null; }
    }

    /// <summary>The JPEG for a mark at Send: the drawn mark's own, or for a mark restored from a saved turn the same still
    /// captured again (<paramref name="recapture"/>). Without one, Claude gets the mark's time and coordinates and the
    /// composer says so.</summary>
    internal async Task<LlmImage?> MarkedImageAsync(AgentAim aim, FrameMarkComposer composer,
        Func<AgentAim, CancellationToken, Task<LlmImage?>>? recapture, CancellationToken ct)
    {
        var image = composer.Image(aim);
        if (image is null && recapture is not null)
        {
            try { image = await recapture(aim, ct); }
            catch (Exception error) when (error is InvalidOperationException or VoxClip.Core.Domain.Shared.VoxClipException) { }
        }
        // The session says when a picture couldn't be taken, once the request goes out (#114 I4).
        return image;
    }

    internal void PointAtPause(string? clipId, double seconds)
    {
        if (CurrentAim.Kind != AgentAimKind.Clip || !double.IsFinite(seconds)) return;
        SetAim(new(AgentAimKind.Moment, ClipId: clipId, Seconds: Math.Max(0, seconds)));
    }

    internal string? AimLabel(AgentAim aim) => aim.Kind switch
    {
        AgentAimKind.Range or AgentAimKind.Mark => aim.Label(clip: AimClipLabel(aim.ClipId)),
        AgentAimKind.Words => aim.Label(words: AimedWords(aim)),
        AgentAimKind.Change => aim.Label(change: Turns.FirstOrDefault(row => row.Turn.Id == aim.TurnId)?.Turn.Changes
            .FirstOrDefault(change => change.Id == aim.ChangeId)?.Label),
        _ => aim.Label(),
    };

    private string? AimClipLabel(string? clipId) =>
        ClipNumber(clipId) is { } number ? $"Clip {number}" : null;

    private string AimedWords(AgentAim aim)
    {
        var selected = aim.WordIds?.ToHashSet(StringComparer.Ordinal) ?? [];
        return string.Join(" ", ClockForProject().Words.Where(word => selected.Contains(word.Id))
            .Select(word => project().Edits.Corrections.GetValueOrDefault(word.Id, word.Text)));
    }

    internal AgentContext? ContextFor(TimelineItemId item, string? clipId)
    {
        if (item.Type == TimelineItemType.Clip) return new(AgentContextKind.Clip, item.Value);
        if (item.Type == TimelineItemType.Part)
            return project().Edits.Clips.FirstOrDefault(clip => clip.Id == clipId) is { } owner
                ? Parts(owner.Id, owner.Parts).FirstOrDefault(part => part.Id == item.Value).Context
                : null;
        return new(AgentContextKind.LaneItem, clipId, ItemId: item.Value,
            ItemKind: item.Type == TimelineItemType.ContextDemo ? "context demo" : item.Type.ToString().ToLowerInvariant());
    }

    private IEnumerable<(string Id, AgentContext Context)> Parts(string clipId, IReadOnlyList<ClipPart>? parts)
    {
        var clock = ClockForProject();
        return (parts ?? []).Select((part, index) => (part.Id, new AgentContext(AgentContextKind.Part, clipId, index + 1,
            clock.RegionOf(part.StartWordId)?.Key, part.StartWordId, part.EndWordId)));
    }

    internal IEnumerable<(string Label, AgentContext Context)> Mentions()
    {
        var current = project();
        foreach (var region in ClockForProject().Regions) yield return (region.Label, new(AgentContextKind.Recording, SourceKey: region.Key));
        foreach (var clip in current.Edits.Clips)
        {
            var name = ClipLabel(clip.Id);
            yield return (name, new(AgentContextKind.Clip, clip.Id));
            foreach (var part in Parts(clip.Id, clip.Parts)) yield return ($"{name} · {AttachmentLabel(part.Context)}", part.Context);
        }
        foreach (var panel in new[] { "Captions", "Music", "Picture", "Rewrite", "Export" })
            yield return (panel, new(AgentContextKind.Panel, Panel: panel.ToLowerInvariant()));
    }

    internal string AttachmentLabel(AgentContext context)
    {
        var clock = ClockForProject();
        var region = clock.Regions.FirstOrDefault(region => region.Key == context.SourceKey);
        var baseLabel = context.Kind switch
        {
            AgentContextKind.Clip => ClipLabel(context.ClipId),
            AgentContextKind.Recording => region?.Label ?? "Recording",
            AgentContextKind.Part => $"Part {context.Part}",
            AgentContextKind.Line => $"Line {context.Line}",
            AgentContextKind.Panel => CultureInfo.InvariantCulture.TextInfo.ToTitleCase(context.Panel ?? "Panel"),
            AgentContextKind.LaneItem => context.ItemKind is { } kind ? CultureInfo.InvariantCulture.TextInfo.ToTitleCase(kind) : "Timeline item",
            AgentContextKind.TimeRange => "Time range",
            _ => "Words",
        };
        var offset = region is null ? 0 : (double)region.OffsetSamples / clock.SampleRate;
        string Span(double start, double end) => $"{Clock(start - offset)}–{Clock(end - offset)}";
        if (context.Kind == AgentContextKind.TimeRange && context.StartSeconds is { } start && context.EndSeconds is { } end)
            return region is null ? Span(start, end) : $"{region.Label} {Span(start, end)}";
        if (region is not null && context.StartWordId is { } first && context.EndWordId is { } last &&
            clock.Words.FirstOrDefault(word => word.Id == first) is { } head && clock.Words.FirstOrDefault(word => word.Id == last) is { } tail &&
            clock.RegionOf(last)?.Key == region.Key)
            return $"{baseLabel} · {region.Label} {Span(head.Start, tail.End)}";
        return baseLabel;
    }

    private string ClipLabel(string? id)
    {
        if (project().Edits.Clips.FirstOrDefault(clip => clip.Id == id) is { } clip)
            return string.IsNullOrWhiteSpace(clip.Title) ? (ClipNumber(clip.Id) is { } number ? $"Clip {number}" : "Clip") : clip.Title;
        return "Clip";
    }

    private ProjectClock ClockForProject()
    {
        var current = project();
        if (projectClock is not null && ReferenceEquals(clockProject?.Media, current.Media) && ReferenceEquals(clockProject?.Transcript, current.Transcript)) return projectClock;
        clockProject = current;
        return projectClock = ProjectClock.Build(current);
    }

    private static string Clock(double seconds)
    {
        var total = (int)Math.Max(0, seconds);
        return $"{total / 60}:{total % 60:00}";
    }

    internal static string? ConnectorReason(ConnectorStatus availability, AgentChatAgent? agent)
    {
        var name = agent?.Name is { } label ? label.EndsWith(" key", StringComparison.Ordinal) ? label[..^4] : label : "The connector";
        var reason = availability switch
        {
            ConnectorStatus.Ready => null,
            ConnectorStatus.CliMissing => $"{name} isn't installed. {agent?.InstallHint ?? $"Set it up in {SettingsSections.ProviderSettingsPath}."}",
            ConnectorStatus.CliSignedOut => $"{name} isn't signed in. {agent?.SignInHint ?? $"Sign in from {SettingsSections.ProviderSettingsPath}."}",
            ConnectorStatus.CliTooOld old => $"{name} {old.Version} can't use VoxClip's chat tools. Update {name}, or switch to Claude Code.",
            ConnectorStatus.NeedsKey => $"Add your {name} API key in {SettingsSections.ProviderSettingsPath}, or switch agents.",
            ConnectorStatus.NoModels => $"Choose a model for {name} in {SettingsSections.ProviderSettingsPath}.",
            ConnectorStatus.NotRunning => $"{name} isn't running. Start it, or switch agents.",
            ConnectorStatus.Unavailable unavailable => unavailable.Reason,
            _ => null,
        };
        return reason is null ? null : SettingsSections.WindowsCopy(reason);
    }

    private async Task DispatchAsync(Func<Task> run)
    {
        if (dispatching) return;
        dispatching = true;
        stopRequested = false;
        try
        {
            var work = run();
            if (!work.IsCompleted) Refresh();
            await work;
            if (session is { IsRunning: true } active) await active.WaitUntilIdleAsync();
        }
        finally
        {
            dispatching = false;
            stopRequested = false;
            // After the page closed the chat, its sends end without reading the page (r23 C4).
            if (!sessionClosed) { Refresh(); ReleaseChatLeaseIfIdle(); }
        }
    }

    /// <summary>The questions' own Narrator activity, queued (r17 R11).</summary>
    internal const string QuestionActivity = "chat.question";

    /// <summary>#114's words, naming the clip as the card's header does, so two clips' questions are told apart (r17 R11):
    /// "Claude asks about Clip 1: …". A question on the full take keeps "Claude asks: …".</summary>
    internal static string QuestionAnnouncement(string agent, string scopeLabel, string question) =>
        scopeLabel == "All" ? $"{agent} asks: {question}" : $"{agent} asks about {scopeLabel}: {question}";

    /// <summary>Says the latest question once, when its card first can answer: after the request that asked it, and anything
    /// queued behind it, settle. A question a later request superseded at once is never said, and a session taking the cards
    /// over says nothing new (#114 V8, W4).</summary>
    private void AnnounceAnswerableQuestion()
    {
        if (holdsQuestionSpeech > 0) return;
        // Each question is said once, with its clip, the first time its card can answer (#112).
        foreach (var card in AnswerableQuestions)
        {
            if (!announcedQuestions.Add(card.Turn)) continue;
            var agent = Turns.FirstOrDefault(row => AgentChatSession.TurnKey.Of(row.Turn) == card.Turn)?.Agent ?? "Claude";
            // Its own queued activity, so another clip's progress or a second question never replaces it (r17 R11).
            Announced?.Invoke(this, new(QuestionAnnouncement(agent, ScopeLabel(card.Scope), card.Question.Text), QuestionActivity, Queue: true));
        }
    }

    private void AnnounceSessionChange(AgentChatSession current)
    {
        if (Turns.LastOrDefault() is not { } row) return;
        if (!ReferenceEquals(current.Status, announcedStatus))
        {
            announcedStatus = current.Status;
            var text = current.Status switch
            {
                Status.Running running when announcedProgress != (row.Turn.Id, running.Step) => $"{row.Agent} is working, step {running.Step}.",
                Status.Finished when row.Turn.IsPending && row.Turn.Changes.FirstOrDefault() is { } change => $"{row.Agent} proposed {change.Label}, pending. Keep, Undo.",
                Status.Finished => $"{row.Agent} finished.",
                Status.Stopped => $"{row.Agent} stopped.",
                _ => null,
            };
            announcedProgress = current.Status is Status.Running progress ? (row.Turn.Id, progress.Step) : null;
            if (text is not null) Announced?.Invoke(this, new(text, "chat.progress"));
        }
        foreach (var offer in row.Offers.Where(offer => offer.Offer.State == AgentOfferState.Offered && announcedOffers.Add((row.Turn.Id, offer.Offer.Id))))
        {
            var quote = decimal.TryParse(offer.Offer.QuoteUSD, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var cost) ? $", {SpokenDollars(cost)}" : "";
            var left = cap() is { } funds ? $", {SpokenDollars(funds.Remaining)} left" : "";
            Announced?.Invoke(this, new($"{row.Agent} offered {offer.Offer.Label}{quote}{left}.", "chat.offer"));
        }
    }

    private static string SpokenDollars(decimal amount)
    {
        var rounded = decimal.Round(Math.Max(0, amount), 2);
        var dollars = decimal.Truncate(rounded);
        var cents = (rounded - dollars) * 100;
        var whole = $"{dollars:0} {(dollars == 1 ? "dollar" : "dollars")}";
        var fraction = $"{cents:0} {(cents == 1 ? "cent" : "cents")}";
        return dollars == 0 ? fraction : cents == 0 ? whole : $"{whole} {cents:0}";
    }
}
