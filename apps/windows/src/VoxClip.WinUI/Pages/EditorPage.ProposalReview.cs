using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.App.Pages;

public sealed partial class EditorPage
{
    private bool syncingComparison;
    private long reviewRequest;
    private bool ChatOn => ChatToggle.IsChecked == true;

    private void RefreshProposalBar()
    {
        if (agentChat is not { } chat || disposed) return;
        RefreshChangeCard(chat);
        var newest = chat.Turns.LastOrDefault(row => row.Turn.IsPending);
        var chatLabel = !ChatOn && newest is not null ? $"Chat ({chat.PendingCount})" : "Chat";
        ChatToggle.Label = chat.CapRemainingLabel is { } cap ? $"{chatLabel} · {cap}" : chatLabel;
        AutomationProperties.SetHelpText(ChatToggle, chat.CapLine ?? "");
        var playback = chat.ChangePlaybackLabel;
        ChangePlayback.Text = playback ?? "";
        ChangePlayback.Visibility = playback is null ? Visibility.Collapsed : Visibility.Visible;
        ProposalCompare.Visibility = newest is null || playback is not null ? Visibility.Collapsed : Visibility.Visible;
        ProposalBar.Visibility = chat.ReviewChanges.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        if (newest is null) return;
        var turns = chat.PendingCount == 1 ? "1 turn" : $"{chat.PendingCount} turns";
        var label = newest.Turn.Summary.Length > 0 ? newest.Turn.Summary : newest.Turn.Changes.FirstOrDefault()?.Label;
        var duration = ViewModel.Clips.FirstOrDefault(clip => clip.Id == ViewModel.State?.ActiveClipId)?.DurationSeconds ?? ViewModel.FullTakeDuration;
        ProposalTitle.Text = chat.Compact ? $"{turns} · {EditorViewModel.Clock(duration)}" : $"✦ Pending · {(chat.PendingCount > 1 ? turns + " · " : "")}{label}";
        var index = chat.ReviewIndex;
        ProposalPosition.Text = $"{index + 1} / {chat.ReviewChanges.Length}";
        ProposalPosition.Visibility = chat.Compact ? Visibility.Collapsed : Visibility.Visible;
        static void Set(Control control, string? reason)
        {
            control.IsEnabled = reason is null;
            AutomationProperties.SetHelpText(control, reason ?? "");
            ToolTipService.SetToolTip(control, reason);
        }
        Set(PreviousChange, index > 0 ? null : "This is the first change.");
        Set(NextChange, index + 1 < chat.ReviewChanges.Length ? null : "This is the last change.");
        ProposalKeep.Content = chat.PendingCount > 1 ? "Keep all turns" : "Keep turn";
        Set(ProposalKeep, chat.EditReason);
        Set(ProposalUndo, chat.UndoAction(newest.Turn.Id).Reason);
        Set(ProposalCompare, !chat.ComparingBefore && (media is null || ViewModel.IsReadOnly || RecordingPlaybackHold is not null) ? "Locate the recording to compare the preview." : null);
        syncingComparison = true;
        try { ProposalCompare.SelectedIndex = chat.ComparingBefore ? 0 : 1; }
        finally { syncingComparison = false; }
    }

    private void PreviousChangeClicked(object sender, RoutedEventArgs args) => agentChat?.StepReview(-1);
    private void NextChangeClicked(object sender, RoutedEventArgs args) => agentChat?.StepReview(1);
    private void ProposalKeepClicked(object sender, RoutedEventArgs args) => agentChat?.KeepPending();
    private async void ProposalUndoClicked(object sender, RoutedEventArgs args)
    {
        if (agentChat is not { EditReason: null } chat || chat.Turns.LastOrDefault(row => row.Turn.IsPending) is not { } newest) return;
        var action = chat.UndoAction(newest.Turn.Id);
        if (action.Plan is not { } plan) return;
        if (action.Confirmed)
        {
            var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = $"Undo {newest.Agent}'s turn and overlapping changes?",
                Content = action.Explanation, PrimaryButtonText = "Undo Both", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close };
            if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        }
        chat.UndoReviewed(plan);
    }

    private async Task PlayChatClipAsync(string id)
    {
        if (agentChat is not { } chat || media is null) return;
        var request = ++reviewRequest;
        await chat.PlayClipAsync(id, () => SetViewerVisible(true), clip => SelectScope(clip),
            () => ReviewPreviewIsLoaded() ? Task.CompletedTask : UpdatePreviewAsync(),
            () => request == reviewRequest && ReviewPreviewIsLoaded(),
            play => SourceTransportAsync(async token =>
            {
                if (request != reviewRequest || preview is not { } engine || !ReviewPreviewIsLoaded() || RecordingPlaybackHold is not null) return;
                previewStop = null;
                await play(engine, token);
            }));
    }

    private async Task PlayChatEffectAsync(AgentEffectCard card)
    {
        if (agentChat is not { } chat || media is null || AgentEffectCard.Actionable(ViewModel.Project, card) is not { } live) return;
        var request = ++reviewRequest;
        SetViewerVisible(true);
        if (ViewModel.State?.ActiveClipId != live.ClipId) SelectScope(live.ClipId);
        var captured = ViewModel.Project;
        if (!ReviewPreviewIsLoaded()) await UpdatePreviewAsync();
        bool IsCurrent() => request == reviewRequest && ReferenceEquals(captured, ViewModel.Project) &&
            ReviewPreviewIsLoaded() && chat.EffectPlayReason(live) is null && !chat.ComparingBefore;
        await SourceTransportAsync(async token =>
        {
            if (!IsCurrent() || preview is not { } engine) return;
            var snapshot = await SnapshotAsync(token);
            if (!IsCurrent() || EditorViewModel.TimelineRangePlayback(snapshot.Timeline, new(live.Start, live.End)) is not { } range) return;
            await engine.SeekAsync(Math.Max(0, range.Start - 0.75), true, token);
            if (!IsCurrent()) return;
            previewStop = (Math.Min(snapshot.Timeline.Duration, range.Stop + 0.75), true);
            await engine.PlayAsync(token);
        });
    }

    private async Task RevealChatEffectAsync(AgentEffectCard card)
    {
        if (media is null || AgentEffectCard.Actionable(ViewModel.Project, card) is not { } live) return;
        SetViewerVisible(true);
        SelectScope(live.ClipId);
        await SeekSourceAsync(live.Start);
    }

    private async Task RevealProposalAsync(AgentProposalChange entry, bool play)
    {
        var request = ++reviewRequest;
        var (scope, ghost) = entry.Focus(ViewModel.Project);
        if (scope != ViewModel.State?.ActiveClipId) SelectScope(scope);
        var source = ghost?.Source ?? entry.FirstSpeechSource(ViewModel.State) ?? (ViewModel.ActiveClip?.PlayParts.FirstOrDefault() is { } part && ViewModel.Index(part.StartWordId) is >= 0 and var first
            ? ViewModel.Words[first].Start : ViewModel.SourceTime);
        Timeline.FocusProposal(ghost);
        if (ViewModel.Words.Count > 0)
        {
            var index = TimelineLayout.WordAt(ViewModel.Words, source);
            ViewModel.Select(index); RevealRecordingAt(source); Transcript.RevealWord(index);
        }
        Transcript.Announce(entry.Hint);
        if (media is null || RecordingPlaybackHold is not null) return;
        if (!ReviewPreviewIsLoaded()) await UpdatePreviewAsync();
        await SourceTransportAsync(async token =>
        {
            if (request != reviewRequest || preview is null || loadedSnapshot is null || !ReviewPreviewIsLoaded() || RecordingPlaybackHold is not null) return;
            previewStop = null;
            await preview.SeekAsync(ProposalGhost.SeekTime(ghost, source, loadedSnapshot.Timeline, play), true, token);
            if (play && request == reviewRequest) await preview.PlayAsync(token);
        });
    }

    private bool ReviewPreviewIsLoaded() => agentChat?.IsSelectedPreview(previewProject) ?? ReferenceEquals(previewProject, ViewModel.Project);

    private void ProposalComparisonChanged(object sender, SelectionChangedEventArgs args)
    {
        if (syncingComparison || agentChat is not { } chat || ProposalCompare.SelectedIndex < 0) return;
        chat.SetBefore(ProposalCompare.SelectedIndex == 0);
        if (chat.ComparingBefore) HidePicturePreview();
        RefreshComparisonPreview();
    }

    private void RefreshComparisonPreview(bool stopEarlier = false)
    {
        ++reviewRequest;
        previewStop = null;
        playback.Refreshing(RunAsync(async () =>
        {
            if (stopEarlier && preview is not null) await SourceTransportAsync(token => preview?.PauseAsync(token) ?? Task.CompletedTask);
            await UpdatePreviewAsync();
        }, "Preview"));
    }

    private void ToggleChatClicked(object sender, RoutedEventArgs args) => ShowChatColumn(ChatOn);
    private void ShowChatColumn(bool show)
    {
        if (!show) agentChat?.EndEffectAdjustment();
        ChatToggle.IsChecked = show;
        ChatHost.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
        ViewModel.ChatShown = show;
        FitViewer(ActualWidth);
        RefreshProposalBar();
    }
}
