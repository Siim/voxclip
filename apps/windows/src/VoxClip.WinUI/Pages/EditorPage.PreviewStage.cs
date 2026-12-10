using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Media;

namespace VoxClip.App.Pages;

/// <summary>The stage's preview-failed state (design.md §5.4.4 g): the engine's compositor reason is logged and shown over the player with
/// Reload Preview, and the display watch re-attaches a stage that holds a ready preview without showing it.</summary>
public sealed partial class EditorPage
{
    private PreviewStageState previewStage = null!;
    /// <summary>The snapshot the open preview loaded: the display watch's item.</summary>
    private ComposeSnapshot? loadedSnapshot;
    private string? lastRecordingPlaybackReason;
    private string? transcriptPreviewNotice;

    private bool BoundRecordingChanged => loadedSnapshot is { } snapshot && ViewModel.RecordingBindingChanged(snapshot.SpanSources);

    internal string? RecordingPlaybackHold => previewStage.RecordingPlaybackHold(ViewModel.PlaybackRecordingReason, BoundRecordingChanged);

    private void RefreshRecordingPlayback()
    {
        if (disposed) return;
        var reason = ViewModel.PlaybackRecordingReason;
        var needsRefresh = ready && previewStage.TryBeginRecordingPlaybackRefresh(
            ViewModel.RecordingMediaRevision, lastRecordingPlaybackReason, reason, BoundRecordingChanged);
        if (reason is null && lastRecordingPlaybackReason is not null && ViewModel.Notice == lastRecordingPlaybackReason)
            ViewModel.Notice = "";
        lastRecordingPlaybackReason = reason;
        if (needsRefresh)
        {
            previewStop = null;
            playback.Refreshing(RunAsync(async () =>
            {
                await SourceTransportAsync(token => preview?.PauseAsync(token) ?? Task.CompletedTask);
                await UpdatePreviewAsync();
            }, "Preview"));
        }
        UpdateRecordingPlayback();
    }

    private void UpdateRecordingPlayback()
    {
        if (disposed) return;
        var reason = RecordingPlaybackHold;
        ViewModel.SetRecordingTransportHold(reason);
        Transcript.RecordingPlaybackHold = reason;
        PreviewPlay.IsEnabled = PlayFromHereCommand.IsEnabled = !ViewModel.IsReadOnly && reason is null;
        ToolTipService.SetToolTip(PreviewPlay, reason ?? PlaybackPresentation.Hint(preview?.Position.IsPlaying == true));
        UpdateViewerChat(preview?.Position.IsPlaying);
        foreach (var button in new FrameworkElement[] { PreviewPlay, PlayFromHereCommand, PreviewCutCommand })
            AutomationProperties.SetHelpText(button, reason ?? "");
        ToolTipService.SetToolTip(PlayFromHereCommand, reason ?? "Play from here (Shift+Space)");
        ToolTipService.SetToolTip(PreviewCutCommand, reason);
        PreviewCutCommand.IsEnabled = reason is null && ViewModel.CanPreviewCut;
        Timeline.SetRecordingPlaybackReason(reason);
    }

    private void Hook(IPreviewEngine engine)
    {
        engine.PlaybackFaulted += PlaybackFaulted;
        engine.AudioStatusChanged += AudioStatusChanged;
        engine.CompositorFailed += CompositorFailed;
    }

    private void Unhook(IPreviewEngine engine)
    {
        engine.PlaybackFaulted -= PlaybackFaulted;
        engine.AudioStatusChanged -= AudioStatusChanged;
        engine.CompositorFailed -= CompositorFailed;
        previewProject = null;
        if (!disposed) Timeline.SetStagedDucking(null, null, previewSpeed);
    }

    /// <summary>Raised on the engine owner thread, once per loaded preview.</summary>
    private void CompositorFailed(object? sender, PreviewFailureReason reason)
        => DispatcherQueue.TryEnqueue(() => { if (!disposed) previewStage.CompositorFailed(reason); });

    /// <summary>Shows or hides the plate; with a stand-in on the stage, the transcript's notice carries the line instead.</summary>
    private void ShowPreviewStage()
    {
        if (disposed || ViewModel is null) return;
        previewStage.ShowsPlayer = !demo && mediaState == EditorMediaState.Ready && !ViewModel.IsReadOnly;
        var line = previewStage.StagePreviewError;
        PreviewFailureLine.Text = line ?? "";
        PreviewFailurePlate.Visibility = line is null ? Visibility.Collapsed : Visibility.Visible;
        var retry = RightPane.Visibility != Visibility.Visible || !previewStage.ShowsPlayer ? previewStage.RecordingRetryReason : null;
        TranscriptReloadPreview.Visibility = retry is null ? Visibility.Collapsed : Visibility.Visible;
        AutomationProperties.SetHelpText(TranscriptReloadPreview, retry ?? "");
        ToolTipService.SetToolTip(TranscriptReloadPreview, retry);
        var notice = retry ?? previewStage.TranscriptPreviewError;
        if (notice is not null) ViewModel.Notice = notice;
        else if (transcriptPreviewNotice is not null && ViewModel.Notice == transcriptPreviewNotice) ViewModel.Notice = "";
        transcriptPreviewNotice = notice;
        UpdateRecordingPlayback();
        PositionStageMessage();
    }

    /// <summary>Reload Preview: the preview is built and loaded again; a load that works clears the line.</summary>
    private async Task ReloadPreviewAsync()
    {
        await previewChanges.WaitAsync(lifetime.Token);
        try
        {
            if (preview is not null) Unhook(preview);
            if (presenter is not null) await presenter.DisposeAsync(); else if (preview is not null) await preview.DisposeAsync();
            presenter = null; preview = null; loadedSnapshot = null;
            PreviewImage.Source = null;
        }
        finally { previewChanges.Release(); }
        await UpdatePreviewAsync();
    }

    /// <summary>The display watch's view of the stage: on screen only while the stage shows the player with no plate over it.</summary>
    private PreviewDisplayHooks PreviewDisplay() => new(
        () => !disposed && previewStage.StagePreviewError is null && PreviewStandIn.Visibility == Visibility.Collapsed,
        () => previewStage.DisplayStalled());
}
