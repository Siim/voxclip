using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using VoxClip.App.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.VoiceLab;
using Windows.System;
using Status = VoxClip.Core.Services.LLM.AgentChatSession.SessionStatus;

namespace VoxClip.App.Pages;

public sealed partial class EditorPage
{
    private AgentChatViewModel? agentChat;
    private AgentChatView? chatView;
    private bool chatWasPlaying;
    private IReadOnlyList<ProviderEntry> chatProviders = [];
    private ConnectorId? chatProviderOverride;
    private ConnectorStatus? chatAvailability;
    private string? chatProbeKey;
    private int chatProbeRevision;
    // Each agent pick, so one a later pick took over opens nothing, even a pick of the same agent (r24 HH6).
    private int chatPickRevision;
    private bool probingChat;

    private void InitializeAgentChat()
    {
        var chat = agentChat = new AgentChatViewModel(() => ViewModel.Project,
            ViewModel.ReplaceChatProject,
            editReason: () => ViewModel.IsReadOnly ? "This project opened read-only, so the chat can't change it. Save a copy to edit." : null,
            offerReason: ChatOfferReason, openOffer: OpenChatOfferAsync,
            duration: () => (int)Math.Round(ViewModel.ProjectClockDuration), cap: () => ViewModel.VideoSpendBudget, sendReason: ChatSendReason, approveTopUp: ApproveChatTopUp,
            saveProposal: ViewModel.SaveChatProposal, data: App.Services.Data)
        {
            WorkspaceEditor = ViewModel,
            OpenStyleKits = MainWindow.OpenStyleKitLibrary,
            StyleKitSaved = owner.RefreshClipStyle,
            WorkspaceJobReason = ChatWorkspaceJobReason,
            RunWorkspaceJob = RunChatWorkspaceJobAsync,
            PrepareSkill = PrepareSkillAsync,
            OpenSkill = OpenSkillDraft
        };
        ViewModel.Chat = chat;
        ViewModel.ChatShown = ChatOn;
        chat.ReviewLearning = id =>
        {
            App.OpenSettings();
            App.Settings?.ShowLearning(id);
        };
        chat.AttachLearnings(App.Learnings);
        if (Enum.TryParse<AgentChatSteps>(App.Services.Get("ui.chat.steps", ""), out var steps)) chat.Steps = steps;
        chat.DefaultMode = () => ViewModel.ClaudeModeOn ? AgentMode.Claude : AgentMode.Propose;
        chat.ReadReviewLevel = () => Enum.TryParse<AgentReviewLevel>(App.Services.Get("llm.reviewLevel", "balanced"), true, out var level)
            ? level : AgentReviewLevel.Balanced;
        chat.WriteReviewLevel = level => _ = RunAsync(() => App.Services.SetAsync("llm.reviewLevel", level.ToString().ToLowerInvariant(), lifetime.Token), "Save settings");
        chat.PlaybackReason = () => media is null || ViewModel.IsReadOnly ? "Locate the recording to play this change." : RecordingPlaybackHold;
        chat.PaidVersions.HasElevenKey = () => Directory.Exists(App.Services.Data.Root) &&
            Directory.EnumerateFiles(App.Services.Data.Root, "elevenlabs-api-key.bin", SearchOption.AllDirectories).Any();
        chat.PaidVersions.VoiceLabRewriteEnabled = () => App.Services.VoiceLabEnabled;
        chat.PaidVersions.HasVerifiedVoice = () => ViewModel.Project.VoiceLab.Voices is { Count: > 0 } ||
            !string.IsNullOrEmpty(App.Services.Settings.GetString(VoxClip.Core.Domain.VoiceLab.VoiceRebuild.RewriteVoiceKey));
        chat.PaidVersions.SharedRoot = App.Services.SharedRoot;
        chat.IsRelinking = () => ViewModel.IsRelinking;
        chat.CanTopUp = () => ViewModel.ClaudeMode.Budget is { PaidAllowed: true, Needed: null };
        chat.CurrentBinding = () => ResolveChatBinding().Bound is { } bound ? (bound.Binding, bound.Provider.ShortName) : null;
        chat.ConnectorBinding = ChatConnectorBinding;
        chat.CliPathOf = id => chatProviders.FirstOrDefault(entry => entry.Id == id) is { } entry
            ? App.Services.Get("llm.cliPath." + entry.WireId, "") : "";
        chat.ReadLiveContext = () => new(ViewModel.Project.Edits.ActiveClipId, ViewModel.SourceTime, CapLeft: ViewModel.VideoSpendBudget.Remaining);
        // The chat's one session (#112): made here, never replaced, closed only when the page goes. The provider is read at
        // each idle → busy edge.
        if (App.Services.SharedRoot is { } sharedRoot)
            chat.AttachSession(chat.NewSession(ViewModel.Project, sharedRoot, ChatProvision, owner.ProjectPath, ViewModel.MakeIt.AgentWorkers,
                markComposer, RecaptureMark), sharedRoot);
        chat.Announced += (_, announcement) => Ui.Announce(Transcript, announcement.Text, announcement.Activity,
            announcement.Queue ? AutomationNotificationProcessing.All : AutomationNotificationProcessing.MostRecent);
        ViewModel.LlmRuns.Changed += (_, _) => chat.Refresh();
        ViewModel.MakeItWorkerActivityChanged += (_, snapshot) => DispatcherQueue.TryEnqueue(() => chat.UpdateWorkerActivity(snapshot));
        ViewModel.OpenAskClaudeInChat = AskInChat;
        chat.UndoPictureMark = () => chat.UndoMark(markComposer);
        chatView = new AgentChatView(chat, lifetime.Token, FollowChatLink, (request, steer) => SendChatAsync(request, steer), AnswerChatQuestionAsync,
            ChatActionAsync, RespondToChatAsync,
            ChatFixes, SelectChatMode, id => SelectChatAgentAsync(id), RunQueueAsync);
        ChatHost.Content = chatView;
        chatView.ChangeCardHost.PreviewKeyDown += ChangeCardPreviewKeyDown;
        chat.ChangeClosed += (source, turn, change) =>
        {
            if (source == AgentChatViewModel.ChangeCardSource.Timeline) Timeline.Focus(FocusState.Programmatic);
            else chatView?.ReturnFromChange(turn, change);
        };
        UpdateViewerChat(preview?.Position.IsPlaying);
        Timeline.ChatTimeRequested += (_, seconds) => { if (RevealChat()) chatView?.InsertTime(seconds); };
        ViewModel.AskClaudeChanged += (_, _) => AimAtTimelineSelection();
        var lastNeedsYou = chat.NeedsYouCount;
        var lastRunning = chat.IsRunning;
        chat.Changed += (_, _) =>
        {
            if (lastNeedsYou != chat.NeedsYouCount || lastRunning != chat.IsRunning)
            {
                lastNeedsYou = chat.NeedsYouCount;
                lastRunning = chat.IsRunning;
                owner.RecordSummary(ViewModel);
                owner.ShelfProbeFinished();
            }
            Timeline.SetChatAim(chat.CurrentAim);
            UpdateMarkTools(preview?.Position.IsPlaying);
            Timeline.SetWorkingClips(chat.ActiveWorkerClipIds);
            RefreshProposalBar();
            UpdateExport();
        };
        chat.ReviewRequested += (entry, play) =>
        {
            if (chat.OpenChange is not null && !ChatOn) ShowChatColumn(true);
            _ = RunAsync(() => RevealProposalAsync(entry, play), "Preview");
        };
        chat.ChangeComposerRequested += () => RevealChat();
        chat.ChangePreviewEnded += () => RefreshComparisonPreview(stopEarlier: true);
        chat.ChangePreviewRequested += entry => _ = RunAsync(() => PlayChangePreviewAsync(entry), "Preview");
        Timeline.ReviewMarkerRequested += entry => chat.OpenChangeCard(entry, AgentChatViewModel.ChangeCardSource.Timeline);
        chat.ClipPlayRequested += id => _ = RunAsync(() => PlayChatClipAsync(id), "Preview");
        chat.EffectPlayRequested += card => _ = RunAsync(() => PlayChatEffectAsync(card), "Preview");
        chat.EffectAdjustRevealRequested += card => _ = RunAsync(() => RevealChatEffectAsync(card), "Preview");
        chat.EffectZoomEditRequested += card =>
        {
            if (card.Motion is not { } motion) return;
            SetViewerVisible(true);
            SelectScope(motion.ClipID);
            if (!TimelineShown) ToggleShellTimeline();
            Timeline.FocusMotionCue(motion.Id);
        };
        chat.ComposerFocusRequested += () => RevealChat();
        ViewModel.TimelineEffectOpenRequested += (_, effectId) =>
        {
            if (agentChat?.FindEffectCard(effectId) is { } card)
            {
                agentChat.BeginEffectAdjustment(card);
                RevealChat();
            }
        };
        AskClaudeBox.Attach(ViewModel, chat);
        ViewModel.ExportStatesChanged += ChatExportStatesChanged;
        RefreshProposalBar();
        _ = RefreshChatAgentsAsync();
    }

    private string ChatSelection => chatProviderOverride is { } selected
        ? chatProviders.FirstOrDefault(entry => entry.Id == selected)?.WireId ?? ""
        : App.Services.Get("llm.connector", "");
    private ProviderEntry? ChatProvider => chatProviders.FirstOrDefault(entry => entry.WireId == ChatSelection);
    private static bool SupportsChat(ProviderEntry provider) => provider.Id is ConnectorId.ClaudeCode or ConnectorId.Codex or ConnectorId.Anthropic or ConnectorId.OpenAI or ConnectorId.Ollama or ConnectorId.LmStudio;
    private string ChatModel(ProviderEntry provider) => App.Services.Get("llm.model." + provider.WireId, provider.DefaultModel);
    private string ChatProviderKey(ProviderEntry provider) => string.Join('\n', provider.WireId, ChatModel(provider),
        App.Services.Get("llm.cliPath." + provider.WireId, ""), App.Services.Get("llm.baseUrl." + provider.WireId, ""));
    private string NoChatAgentReason => $"Choose an AI in {SettingsSections.ProviderSettingsPath} to chat. Start from a recording, the panels and Export work without one.";
    private string UnsupportedChatReason(ProviderEntry provider) =>
        $"Choose a chat connector in {SettingsSections.ProviderSettingsPath}. Find Clips still uses {ChatModel(provider)}.";

    /// <summary>A local server on another machine never gets the chat: its project and frames would leave this PC (W9).</summary>
    private string? RemoteChatServerReason(ProviderEntry provider) =>
        provider.Id is ConnectorId.Ollama or ConnectorId.LmStudio &&
        Uri.TryCreate(App.Services.Get("llm.baseUrl." + provider.WireId, ""), UriKind.Absolute, out var server) && !server.IsLoopback
            ? "For chat, use a server on this PC or choose another connector." : null;

    /// <summary>The binding the chat would start on now, or why it can't (#112): no agent chosen, the agents still loading, one
    /// chat doesn't support, or a local server on another machine.</summary>
    private ((AgentChatBinding Binding, ProviderEntry Provider)? Bound, string? Refusal) ResolveChatBinding()
    {
        if (ChatSelection.Length == 0) return (null, NoChatAgentReason);
        if (ChatProvider is not { } provider) return (null, "Checking the chat agent…");
        if (!SupportsChat(provider)) return (null, UnsupportedChatReason(provider));
        if (RemoteChatServerReason(provider) is { } remote) return (null, remote);
        var model = ChatModel(provider);
        var estimate = AgentChatViewModel.Estimate(model);
        var billing = agentChat?.Provider is { } shown && shown.Id == provider.Id ? shown.Billing : PresentChatAgent(provider).Billing;
        var binding = new AgentChatBinding(provider.Id, model, App.Services.Get("llm.cliPath." + provider.WireId, ""),
            App.Services.Get("llm.baseUrl." + provider.WireId, ""), Effort.High, estimate, billing, agentChat?.Mode ?? AgentMode.Propose);
        return ((binding, provider), null);
    }

    /// <summary>The binding a learning or a skill draft on another connector than the chat's sends to (#112): that connector's
    /// own settings with the turn's model, or null when the app no longer offers it for chat.</summary>
    private AgentChatBinding? ChatConnectorBinding(ConnectorId id, string model) =>
        chatProviders.FirstOrDefault(entry => entry.Id == id) is { } provider && SupportsChat(provider) && RemoteChatServerReason(provider) is null
            ? new AgentChatBinding(provider.Id, model, App.Services.Get("llm.cliPath." + provider.WireId, ""),
                App.Services.Get("llm.baseUrl." + provider.WireId, ""), Effort.High, AgentChatViewModel.Estimate(model),
                PresentChatAgent(provider).Billing, agentChat?.Mode ?? AgentMode.Propose)
            : null;

    /// <summary>The session's provider (#112), read only at its idle → busy edge.</summary>
    private AgentChatProvision ChatProvision() => ResolveChatBinding() switch
    {
        { Bound: { } bound } => new AgentChatProvision.Bound(bound.Binding, App.Services.Connector(bound.Provider.Id)),
        { Refusal: { } refusal } => new AgentChatProvision.Refused(refusal),
        _ => new AgentChatProvision.Refused(NoChatAgentReason),
    };

    private string? ChatConnectorReason()
    {
        if (ChatProvider is { } provider && !SupportsChat(provider)) return UnsupportedChatReason(provider);
        if (ChatProvider is { } local && RemoteChatServerReason(local) is { } remote) return remote;
        return chatAvailability is { } availability ? AgentChatViewModel.ConnectorReason(availability, agentChat?.Provider) : null;
    }

    private string? ChatWorkspaceJobReason(AgentSuggestions.WorkspaceAction action)
    {
        if (ViewModel.IsReadOnly || ViewModel.IsLeaving) return "This project isn't editable.";
        if (!ViewModel.HasTranscript) return ShellViewModel.TranscribeFirst;
        if (!ShellReady || ViewModel.Busy) return "Wait for the current work to finish.";
        if (action == AgentSuggestions.FindClips)
            return ShellJobAvailable(ShellJob.FindClips) ? null : "Find Clips isn't ready yet.";
        if (ViewModel.State?.ActiveClipId is not { } clip) return "Open a clip to make it postable.";
        return ViewModel.CanMakeItPostable(clip) ? null : ViewModel.MakeItRecordingReason(clip) ?? "Open a clip with words to keep, and finish the current task first.";
    }

    private Task RunChatWorkspaceJobAsync(AgentSuggestions.WorkspaceAction action) => RunAsync(async () =>
    {
        if (action == AgentSuggestions.FindClips) await OpenShellJobAsync(ShellJob.FindClips);
        else if (ViewModel.State?.ActiveClipId is { } clip) MakeItPostable(clip);
    }, action.Label);

    private string? ChatSendReason()
    {
        // The one predicate (r25 E1): a close, a missing recording or a relink still choosing its file.
        if (ViewModel.ChatWriteReason is { } unwritable) return unwritable;
        // A busy chat holds the project's lease; when another AI job holds it, the draft is never taken (#112).
        if (agentChat?.HoldsChatLease != true && ViewModel.LlmRuns.IsBusy) return AgentChatViewModel.LeaseBusyReason;
        // While busy the pinned agent already passed these checks; they read the provider again once idle (#112).
        if (agentChat?.Busy == true) return null;
        if (App.Services.SharedRoot is null) return "VoxClip is missing some of its files. Reinstall VoxClip. Your edits are safe.";
        if (ChatSelection.Length == 0) return NoChatAgentReason;
        if (ChatConnectorReason() is { } unavailable) return unavailable;
        if (probingChat || ChatProvider is null) return "Checking the chat agent…";
        if (TranscribingRecordingLabel is { } recording)
        {
            var percent = recordingProgress?.Split(" · ").LastOrDefault();
            return $"The chat starts when {recording} is transcribed · {(percent?.EndsWith('%') == true ? percent : "0%")}.";
        }
        if (!ViewModel.HasTranscript) return $"The chat starts when {ProjectClock.Label(ViewModel.Project.Media.Source)} is transcribed · 0%.";
        if (!demo && MediaPath is null) return "Locate the recording to chat. Your edits are all here.";
        return null;
    }

    private async Task RefreshChatAgentsAsync(bool force = false)
    {
        if (disposed || agentChat is not { } chat) return;
        try
        {
            if (chatProviders.Count == 0) chatProviders = await ProviderCatalog.ReadAsync(lifetime.Token);
            if (disposed) return;
            var provider = ChatProvider;
            var key = provider is null ? ChatSelection : ChatProviderKey(provider);
            if (!force && chatProbeKey == key) return;
            chatProbeKey = key;
            var revision = ++chatProbeRevision;
            chatAvailability = null;
            probingChat = provider is not null && SupportsChat(provider);
            chat.Provider = provider is null ? null : PresentChatAgent(provider);
            chat.Agents = chatProviders.Where(SupportsChat).Select(entry => PresentChatAgent(entry)).ToArray();
            chatView?.SetAgents(chat.Agents);
            chat.Refresh();
            if (probingChat && provider is not null)
            {
                var connector = App.Services.Connector(provider.Id);
                ConnectorStatus status;
                try { status = await connector.GetStatusAsync(lifetime.Token); }
                catch (Exception) when (!lifetime.IsCancellationRequested) { status = new ConnectorStatus.Unavailable($"The connector isn't ready. Choose another in {SettingsSections.ProviderSettingsPath}."); }
                if (disposed || revision != chatProbeRevision) return;
                status = AgentChatSession.ChatAvailability(status, provider.Id, ChatModel(provider));
                chatAvailability = status;
                probingChat = false;
                if (status is ConnectorStatus.Ready) chat.ConnectorReady();
                chat.Provider = PresentChatAgent(provider, connector);
                // The probe completed: what it found is the newest word on this connector and CLI path (#112).
                chat.ProbeCompleted();
                chat.Agents = chatProviders.Where(SupportsChat).Select(entry => PresentChatAgent(entry, entry.Id == provider.Id ? connector : null)).ToArray();
                chatView?.SetAgents(chat.Agents);
            }
            else if (provider is null && ChatSelection.Length > 0) chatAvailability = new ConnectorStatus.Unavailable($"Choose an AI in {SettingsSections.ProviderSettingsPath} to chat.");
            chat.Refresh();
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception) when (!disposed)
        {
            probingChat = false;
            chatAvailability = new ConnectorStatus.Unavailable("VoxClip couldn't load the chat agents. Your edits are safe.");
            chat.Refresh();
        }
    }

    internal void RefreshChatAvailability()
    {
        if (!probingChat && (chatAvailability is not (null or ConnectorStatus.Ready) || agentChat?.Session?.Status is Status.Unavailable))
            _ = RefreshChatAgentsAsync(force: true);
    }

    private static AgentChatAgent PresentChatAgent(ProviderEntry provider, LlmConnector? connector = null)
    {
        // Before detection a CLI's billing is unknown, never assumed to be its plan (#112).
        // One classification with the chat's own check: a ready CLI whose sign-in can't be told is "billing unknown" (#112).
        var billing = provider.Cloud ? "billed to your key"
            : AgentChatBinding.BillingLabel(provider.Id, AgentChatApproval.UsesKey(connector?.KnownCliAuthMethod, provider.Id));
        string? Hint(string key) => provider.Metadata.TryGetProperty("cli", out var cli) && cli.TryGetProperty(key, out var hint) ? hint.GetString() : null;
        var name = provider.Id switch { ConnectorId.Anthropic => "Anthropic key", ConnectorId.OpenAI => "OpenAI key", _ => provider.ShortName };
        return new(provider.Id, name, billing, Hint("installHint"), Hint("signInHint"), AgentChatApproval.UsesKey(connector?.KnownCliAuthMethod, provider.Id));
    }

    private Task SendChatAsync(AgentRequest request, bool steer, bool startsNewTurn = false, Action? onAccepted = null)
    {
        if (disposed || agentChat is not { } chat || chat.SendReason is not null) return Task.CompletedTask;
        return GuardChatStepAsync(chat, chat.SendStepAsync(request, steer, lifetime.Token, startsNewTurn, onAccepted, ChatStepSettled));
    }

    private async Task AnswerChatQuestionAsync(AgentChatSession.TurnKey turn, string answer)
    {
        if (disposed || agentChat is not { } chat) return;
        if (chat.StepRunning)
        {
            await chat.AnswerQuestionAsync(turn, answer, lifetime.Token);
            return;
        }
        try
        {
            await chat.AnswerQuestionWithLeaseAsync(turn, answer,
                onLeaseAcquired: () => chat.StepRunning = true,
                onLeaseReleased: () =>
                {
                    chat.StepRunning = false;
                    if (!disposed) { chat.Refresh(); _ = RefreshChatAgentsAsync(); }
                },
                lifetime.Token);
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception) { if (!disposed) chat.SetNotice("Couldn't finish the chat step. Your project and paid output are intact."); }
    }

    private Task<AgentSkillDraft.Prepared> PrepareSkillAsync(AgentTurn turn, CancellationToken cancellationToken)
    {
        if (App.Services.SharedRoot is not { } shared || !Enum.TryParse<ConnectorId>(turn.Connector.Replace("-", ""), true, out var connector))
            throw new VoxClip.Core.Services.Settings.SkillEditorStore.EditException("The connector that ran this turn is unavailable.");
        // It sends on the agent its approval is checked for (#112).
        var through = agentChat?.RequestConnector(turn.Connector) ?? App.Services.Connector(connector);
        // Priced only for the binding it really sends to, once that is ready (#112).
        return AgentSkillDraft.PrepareAsync(turn, shared, through, cancellationToken, agentChat?.ReadyBinding(turn.Connector, turn.Model));
    }

    private static void OpenSkillDraft(string markdown, bool paid)
    {
        if (App.Services.SharedRoot is not { } shared)
            throw new VoxClip.Core.Services.Settings.SkillEditorStore.EditException("The skill library is unavailable.");
        var store = new VoxClip.Core.Services.Settings.SkillEditorStore(shared, VoxClip.Core.Services.Project.DataLocations.Resolve().Root);
        if (!paid) store.Validate(markdown);
        SettingsWindow.ShowSkillDraft(store, markdown, paid);
    }

    // Allow and Decline go straight to the session, not through RunChatAsync: a click while another clip's request is
    // sending or checking must apply at once, as on Mac (#112).
    private async Task RespondToChatAsync(AgentChatApproval approval, bool allow)
    {
        if (disposed || agentChat is not { } chat) return;
        try { await chat.RespondAsync(approval, allow, lifetime.Token); }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception) { if (!disposed) chat.SetNotice("Couldn't finish the chat step. Your project and paid output are intact."); }
        finally { if (!disposed) { chat.Refresh(); _ = RefreshChatAgentsAsync(); } }
    }

    private Task ChatActionAsync(string action)
    {
        if (action == "AI Settings…") { App.OpenSettings(SettingsSections.ProvidersAndKeys); return Task.CompletedTask; }
        if (action == "Save a Copy…") return SaveAsAsync();
        if (action == "Set Up Claude Code…") return SelectChatAgentAsync(ConnectorId.ClaudeCode, setup: true);
        if (action == "Set Up Codex…") return SelectChatAgentAsync(ConnectorId.Codex, setup: true);
        if (action == "Switch to Claude Code") return SelectChatAgentAsync(ConnectorId.ClaudeCode);
        return RunChatAsync((chat, ct) => action == "Continue" ? chat.ContinueAsync(ct) : chat.RetryAsync(ct));
    }

    /// <summary>Run on (#112): the saved queue's one action, carrying the binding its header showed. While stopped work still
    /// unwinds, the release joins the step that holds the lease.</summary>
    private Task RunQueueAsync(string? binding) =>
        disposed || agentChat is not { } chat ? Task.CompletedTask : GuardChatStepAsync(chat, chat.RunQueueStepAsync(binding, lifetime.Token, ChatStepSettled));

    private Task RunChatAsync(Func<AgentChatViewModel, CancellationToken, Task> action) =>
        disposed || agentChat is not { } chat ? Task.CompletedTask : GuardChatStepAsync(chat, chat.RunStepAsync(action, lifetime.Token, ChatStepSettled));

    // A chat step gave the lease back.
    private void ChatStepSettled()
    {
        if (disposed || agentChat is not { } chat) return;
        chat.Refresh();
        _ = RefreshChatAgentsAsync();
    }

    private async Task GuardChatStepAsync(AgentChatViewModel chat, Task step)
    {
        try
        {
            await step;
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception) { if (!disposed) chat.SetNotice("Couldn't finish the chat step. Your project and paid output are intact."); }
    }

    private async Task SelectChatAgentAsync(ConnectorId id, bool setup = false)
    {
        // While busy the agent is pinned: the picker and the fixes that change it wait (#112).
        if (agentChat is not { AgentChangeReason: null } chat) return;
        var pick = ++chatPickRevision;
        chatProviderOverride = id;
        await RefreshChatAgentsAsync(force: true);
        // A pick that finishes after the page closed, its chat was replaced or a later pick took over opens nothing (r23 FF6),
        // even when the later pick chose the same agent and its probe is still out (r24 HH6).
        if (disposed || !ReferenceEquals(agentChat, chat) || pick != chatPickRevision || chatProviderOverride != id) return;
        if (setup || chatAvailability is not ConnectorStatus.Ready) App.OpenSettings(SettingsSections.ProvidersAndKeys);
    }

    private void SelectChatMode(AgentMode mode) => agentChat?.SetMode(mode);

    private IReadOnlyList<(string Label, Func<Task> Action)> ChatFixes()
    {
        if (ViewModel.IsReadOnly) return [("Save a Copy…", SaveAsAsync)];
        if (ChatSelection.Length == 0) return [("Set Up Claude Code…", () => SelectChatAgentAsync(ConnectorId.ClaudeCode, true)), ("Set Up Codex…", () => SelectChatAgentAsync(ConnectorId.Codex, true))];
        if (ChatConnectorReason() is not null || agentChat?.Session?.Status is Status.Unavailable)
            return ChatProvider?.Id == ConnectorId.ClaudeCode ? [("AI Settings…", () => ChatActionAsync("AI Settings…"))] : [("Switch to Claude Code", () => SelectChatAgentAsync(ConnectorId.ClaudeCode))];
        return [];
    }

    private bool AskInChat(AskClaudeSelection selection)
    {
        if (agentChat is not { } chat || !chat.PointAt(selection)) return false;
        return RevealChat();
    }

    private void PreviewAskClaudeClicked(object sender, RoutedEventArgs args)
    {
        if (!ViewModel.CanAskClaude || preview?.Position is not { IsPlaying: false } position || agentChat is not { } chat || !RevealChat()) return;
        chat.SetAim(new(AgentAimKind.Moment, ClipId: ViewModel.Project.Edits.ActiveClipId,
            Seconds: Math.Max(0, position.EditedTime)));
    }

    private void UpdateViewerChat(bool? playing)
    {
        var reason = !ViewModel.CanAskClaude ? "Transcribe to ask Claude" : playing switch
        {
            true => "Pause to ask Claude about this moment",
            null => "Open a recording to ask Claude about a moment",
            _ => null,
        };
        PreviewAskClaude.IsEnabled = reason is null;
        ToolTipService.SetToolTip(PreviewAskClaude, reason ?? "Ask Claude about this moment");
        AutomationProperties.SetHelpText(PreviewAskClaude, reason ?? "");
        UpdateMarkTools(playing);
    }

    private void AimAtTimelineSelection()
    {
        if (agentChat is not { } chat) return;
        var source = ViewModel.ExactRangeSource;
        var range = source is { } exact ? (exact.Start, exact.End) : ViewModel.AskClaudeTimeRange;
        if (range is not { } bounds) return;
        if (chat.RangeAim(ViewModel.Project.Edits.ActiveClipId, bounds.Start, bounds.End) is { } aim) chat.SetAim(aim);
    }

    private void FocusChatFromShortcut()
    {
        if (agentChat is not { } chat || !RevealChat()) return;
        var clip = ViewModel.Project.Edits.ActiveClipId;
        if (Timeline.ChatSelection.Count > 0)
            chat.AttachSelection(Timeline.ChatSelection.Select(item => chat.ContextFor(item, clip)).OfType<AgentContext>(), adding: true);
        else if ((ViewModel.AskClaudeTimeRange is { } range ? new AskClaudeSelection(new AskClaudeSelection.Scope.Time(range.Start, range.End), clip) : ViewModel.AskClaudeWordSelection) is { } selection)
            chat.PointAt(selection);
    }

    private void ChatExportStatesChanged(object? sender, EventArgs args) => agentChat?.Refresh();

    internal void ReviewWaiting()
    {
        if (agentChat is not { NeedsYouCount: > 0 } chat || !RevealChat()) return;
        chat.ShowChanges = true;
        if (chat.ReviewRows.FirstOrDefault(row => row.State == AgentReviewState.NeedsYou) is { } first) chat.OpenReviewRow(first);
    }

    private bool RevealChat(bool mode = false)
    {
        if (chatView is null) return false;
        if (!ChatOn) ShowChatColumn(true);
        if (mode) chatView.FocusMode(); else chatView.FocusComposer();
        return true;
    }

    private bool ApproveChatTopUp(decimal amount)
    {
        if (ViewModel.ClaudeMode.Budget is not { PaidAllowed: true, Needed: null } budget) return false;
        var approval = budget.AskAsync(amount);
        ViewModel.ContinueClaudeMode();
        return approval.IsCompletedSuccessfully && approval.Result;
    }

    private string? ChatOfferReason(AgentOffer offer) => offer.Kind switch
    {
        AgentOfferKind.GenerateMusic when timelineMusicSection is null => "Music generation isn't available here.",
        AgentOfferKind.GenerateMusic when ViewModel.Music.Phase == MusicPanelPhase.Using => "Finish the current music task first.",
        AgentOfferKind.Revoice or AgentOfferKind.LipSync when !App.Services.VoiceLabEnabled => "Enable Voice Lab in Settings to use this offer.",
        AgentOfferKind.Illustration when ViewModel.EffectAssets?.Price is null => "Illustration pricing isn't available.",
        AgentOfferKind.MakeItPostable when offer.Target is not { } clip || !ViewModel.CanMakeItPostable(clip) => "Choose an editable clip first.",
        _ => null,
    };

    private async Task OpenChatOfferAsync(AgentOffer offer, CancellationToken ct)
    {
        if (offer.Target is not { } clip) return;
        if (offer.Kind is AgentOfferKind.Revoice or AgentOfferKind.LipSync)
        {
            await OpenChatVoiceOfferAsync(offer, clip, ct);
            return;
        }
        SelectScope(clip);
        switch (offer.Kind)
        {
            case AgentOfferKind.GenerateMusic when timelineMusicSection is { } music && agentChat is { } chat:
                ShowChatMusic();
                await music.ReviewChatOfferAsync(offer, chat);
                break;
            case AgentOfferKind.MakeItPostable when ShellReady && agentChat is { } postable &&
                decimal.TryParse(offer.QuoteUSD, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture, out var approved):
                await ViewModel.PurchaseMakeItPostableAsync(offer, approved, postable, ct, () => Tabs.PinActive());
                break;
            case AgentOfferKind.Illustration:
                await ApplyChatIllustrationAsync(offer, clip, ct);
                break;
        }
    }

    private async Task OpenChatVoiceOfferAsync(AgentOffer offer, string clip, CancellationToken ct)
    {
        if (agentChat is not { } chat || rightContent is null || ViewModel.Busy || ViewModel.IsLeaving || ViewModel.IsReadOnly) return;
        if (AgentChatViewModel.VoiceOfferSelection(ViewModel.Project, offer) is not { } passage)
        {
            chat.SetNotice("Choose a continuous selection of words in the clip to open Rewrite.");
            return;
        }
        if (rewrite is { IsOpen: true, HoldsPaidWork: true })
        {
            chat.SetNotice("Finish the current Rewrite before opening this offer.");
            return;
        }
        var project = ViewModel.Project;
        var envelope = !demo && media is not null ? await App.Services.Waveform.GetEnvelopeAsync(media, project.Media.Source.ContentKey, ct) : null;
        if (ct.IsCancellationRequested || disposed || ViewModel.IsLeaving || !ReferenceEquals(project, ViewModel.Project) ||
            rewrite is { IsOpen: true, HoldsPaidWork: true }) return;
        SelectScope(clip, keepSelection: true);
        ViewModel.Select(passage.First);
        ViewModel.Select(passage.Last, extend: true);
        Transcript.RevealWord(passage.First);
        var session = new RewriteSession(ViewModel, passage.First, passage.Last, envelope, null, prices: VoiceLabPrices.Load(), forClipId: clip);
        session.ConfigureChatOffer(offer, chat);
        if (!demo) session.ConfigureSavedProposal(Path.Combine(App.Services.Data.Root, "VoiceLab"), restore: false);
        ConfigureRewriteGeneration(session);
        session.Edit(passage.Text);
        SetViewerVisible(true);
        ShowRewriteSession(session, null);
    }

    private async Task ApplyChatIllustrationAsync(AgentOffer offer, string clipId, CancellationToken ct)
    {
        if (agentChat is not { } chat) return;
        var snapshot = ViewModel.Project;
        if (snapshot.Edits.Clips.FirstOrDefault(item => item.Id == clipId) is not { } clip) return;
        var first = ViewModel.Index(offer.Words?.FirstOrDefault() ?? clip.StartWordId);
        var last = ViewModel.Index(offer.Words?.LastOrDefault() ?? clip.EndWordId);
        if (first < 0 || last < first || !ReferenceEquals(snapshot, ViewModel.Project))
        {
            chat.SetNotice("The words changed. Ask for the illustration again. Nothing was bought.");
            return;
        }
        var request = new ClipAutopilotAction.Asset(offer.Id, "illustration", clipId, ViewModel.Words[first].Start, ViewModel.Words[last].End, offer.Brief ?? offer.Label);
        await ViewModel.BuyChatIllustrationAsync(offer, request, chat, ct);
    }

    private void ShowChatMusic()
    {
        if (Viewer.IsChecked != true) SetViewerVisible(true);
        rightContent?.ShowMusic();
    }

    private void FollowChatLink(AgentLink link)
    {
        var clip = ViewModel.Project.Edits.Clips.FirstOrDefault(item => item.Id == link.Target || item.PlayParts.Any(part => part.Id == link.Target));
        if (clip is not null) SelectScope(clip.Id);
        if (link.Target is { } target)
        {
            var part = clip?.Parts?.FirstOrDefault(item => item.Id == target);
            var word = ViewModel.Index(part?.StartWordId ?? target);
            if (word >= 0)
            {
                if (part is not null) ViewModel.SelectPart(part.Id);
                ViewModel.Select(word);
                var time = ViewModel.Words[word].Start;
                RevealRecordingAt(time);
                Transcript.RevealWord(word);
                _ = RunAsync(() => SeekSourceAsync(time), "Preview");
            }
            else if (ViewModel.RecordingRegions.Any(region => region.Key == target))
                ViewModel.ChooseRecordingView(new(RecordingViewKind.Recording, target));
        }
        switch (link.Panel)
        {
            case "captions": ShowCaptions(); break;
            case "music": ShowChatMusic(); break;
            case "picture": ShowPicture(); break;
            case "rewrite" when rightContent?.Select("Rewrite") != true: _ = RunAsync(() => OpenRewriteAsync(false), "Rewrite"); break;
            case "export": _ = OpenExportTargetAsync(clip?.Id ?? ViewModel.Project.Edits.ActiveClipId); break;
            case "settingsAI": App.OpenSettings(SettingsSections.ProvidersAndKeys); break;
        }
    }
}
