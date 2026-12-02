using System.Globalization;
using VoxClip.App.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.LLM;

namespace VoxClip.App.Pages;

public sealed partial class EditorPage
{
    private AgentChatViewModel? agentChat;
    private string? agentChatProvider;
    private bool sendingChat;

    private void InitializeAgentChat(Controls.RightColumn column)
    {
        var chat = agentChat = new AgentChatViewModel(() => ViewModel.Project,
            (next, name) => ViewModel.ReplaceProject(next, name, joinsEarlierUndo: true, allowsUntranscribed: true),
            editReason: () => ViewModel.IsReadOnly ? "This project opened read-only, so the chat can't change it. Save a copy to edit." : null,
            offerReason: ChatOfferReason, openOffer: OpenChatOfferAsync,
            duration: () => (int)Math.Round(ViewModel.ProjectClockDuration), cap: ChatCap, sendReason: ChatSendReason, approveTopUp: ApproveChatTopUp);
        if (Enum.TryParse<AgentChatSteps>(App.Services.Get("ui.chat.steps", ""), out var steps)) chat.Steps = steps;
        ViewModel.Changed += (_, _) => chat.UpdateProject();
        column.SetChat(new AgentChatView(chat, lifetime.Token, FollowChatLink, SendChatAsync, ChatActionAsync, RespondToChatAsync));
    }

    private string? ChatSendReason()
    {
        if (ViewModel.IsReadOnly) return "This project opened read-only, so the chat can't change it. Save a copy to edit.";
        if (TranscribingRecordingLabel is { } recording) return $"The chat starts when {recording} is transcribed.";
        if (ViewModel.State is null) return "The chat starts when the recording is transcribed.";
        return App.Services.Get("llm.connector", "").Length == 0
            ? "Choose an AI in Settings › Providers & Keys to chat. Start from a recording, the panels and Export work without one."
            : null;
    }

    private Task SendChatAsync(string prompt) => RunChatAsync(async (chat, ct) =>
    {
        if (ChatSendReason() is { } reason) { chat.SetNotice(reason, "AI Settings…"); return; }
        if (App.Services.SharedRoot is not { } root)
        {
            chat.SetNotice("VoxClip is missing some of its files. Reinstall VoxClip. Your edits are safe.");
            return;
        }
        if (chat.Question is null)
        {
            var selected = App.Services.Get("llm.connector", "");
            var provider = ClipCallouts.Chosen(selected, await ProviderCatalog.ReadAsync(ct), item => item.WireId);
            if (provider is null || provider.Id is not (ConnectorId.ClaudeCode or ConnectorId.Codex or ConnectorId.Anthropic or ConnectorId.OpenAI))
            {
                chat.SetNotice("The chat needs Claude Code, Codex or an Anthropic or OpenAI key for now.", "AI Settings…");
                return;
            }
            var model = App.Services.Get("llm.model." + provider.WireId, provider.DefaultModel);
            var key = string.Join('\n', provider.WireId, model, App.Services.Get("llm.cliPath." + provider.WireId, ""));
            if (chat.Session is null || agentChatProvider != key)
            {
                var connector = App.Services.Connector(provider.Id);
                chat.AttachSession(new(ViewModel.Project, root, connector, model, projectPath: owner.ProjectPath));
                agentChatProvider = key;
            }
        }
        UpdateChatContext(chat);
        await chat.SendAsync(prompt, ct);
    });

    private Task RespondToChatAsync(AgentChatApproval approval, bool allow) => RunChatAsync((chat, ct) =>
    {
        UpdateChatContext(chat);
        return chat.RespondAsync(approval, allow, ct);
    });

    private Task ChatActionAsync(string action)
    {
        if (action == "AI Settings…") { App.OpenSettings(SettingsSections.ProvidersAndKeys); return Task.CompletedTask; }
        if (action == "Stop") { agentChat?.Session?.Stop(); return Task.CompletedTask; }
        return RunChatAsync((chat, ct) =>
        {
            UpdateChatContext(chat);
            return action == "Continue" ? chat.ContinueAsync(ct) : chat.RetryAsync(ct);
        });
    }

    private void UpdateChatContext(AgentChatViewModel chat)
    {
        if (chat.Session is { } session)
            session.LiveContext = new(ViewModel.Project.Edits.ActiveClipId, ViewModel.SourceTime, CapLeft: ChatCap()?.Left);
    }

    private async Task RunChatAsync(Func<AgentChatViewModel, CancellationToken, Task> action)
    {
        if (disposed || sendingChat || agentChat is not { } chat) return;
        using var lease = ViewModel.LlmRuns.TryAcquire();
        if (lease is null) { chat.SetNotice("Another AI request on this project is still running. Try again when it finishes."); return; }
        sendingChat = true;
        try { await action(chat, lifetime.Token); }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception) { if (!disposed) chat.SetNotice("Couldn't finish the chat step. Your project and paid output are intact."); }
        finally { sendingChat = false; }
    }

    private (decimal Left, decimal Cap)? ChatCap() => ViewModel.ClaudeMode.Budget is { } budget ? (budget.Remaining, budget.Cap) : null;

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
        AgentOfferKind.Illustration when ViewModel.AskClaudeServices?.Assets?.Price is null => "Illustration pricing isn't available.",
        AgentOfferKind.MakeItPostable when offer.Target is not { } clip || !ViewModel.CanMakeItPostable(clip) => "Choose an editable clip first.",
        _ => null,
    };

    private async Task OpenChatOfferAsync(AgentOffer offer, CancellationToken ct)
    {
        if (offer.Target is not { } clip) return;
        SelectScope(clip);
        switch (offer.Kind)
        {
            case AgentOfferKind.GenerateMusic when timelineMusicSection is { } music:
                ShowChatMusic();
                await music.ReviewChatOfferAsync(offer.Brief ?? offer.Label);
                break;
            case AgentOfferKind.Revoice:
            case AgentOfferKind.LipSync:
                await OpenRewriteAsync(false, wholeClipIntent: offer.Kind == AgentOfferKind.Revoice ? WholeClipIntent.Revoice : WholeClipIntent.RedoLipSync);
                break;
            case AgentOfferKind.MakeItPostable:
                MakeItPostable(clip);
                break;
            case AgentOfferKind.Illustration:
                await ApplyChatIllustrationAsync(offer, clip, ct);
                break;
        }
    }

    private async Task ApplyChatIllustrationAsync(AgentOffer offer, string clipId, CancellationToken ct)
    {
        var snapshot = ViewModel.Project;
        if (ViewModel.AskClaudeServices?.Assets is not { Price: { } amount } assets ||
            !decimal.TryParse(offer.QuoteUSD, NumberStyles.Number, CultureInfo.InvariantCulture, out var quote) || amount > quote)
        {
            agentChat?.SetNotice("The price changed. Nothing was bought.");
            return;
        }
        if (await assets.Key(ct) is not { Length: > 0 }) { agentChat?.SetNotice("Add a fal.ai key in Settings to generate an illustration."); return; }
        var clip = snapshot.Edits.Clips.First(item => item.Id == clipId);
        var first = ViewModel.Index(offer.Words?.FirstOrDefault() ?? clip.StartWordId);
        var last = ViewModel.Index(offer.Words?.LastOrDefault() ?? clip.EndWordId);
        if (first < 0 || last < first || !ReferenceEquals(snapshot, ViewModel.Project))
        {
            agentChat?.SetNotice("The words changed. Ask for the illustration again. Nothing was bought.");
            return;
        }
        var request = new ClipAutopilotAction.Asset(offer.Id, "illustration", clipId, ViewModel.Words[first].Start, ViewModel.Words[last].End, offer.Brief ?? offer.Label);
        if (!await ViewModel.ApplyHarnessAssetAsync(request, snapshot, amount, ct))
            agentChat?.SetNotice("No illustration was placed. Your project and paid output are intact.");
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
