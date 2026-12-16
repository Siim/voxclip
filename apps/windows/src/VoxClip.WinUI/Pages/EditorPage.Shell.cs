using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using VoxClip.App.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.VoiceLab;
using Windows.System;

namespace VoxClip.App.Pages;

public sealed partial class EditorPage
{
    internal EditorTabStrip Tabs { get; } = new();
    internal bool CorrectionOpen => Transcript.CorrectionOpen;
    private readonly ShellInputSession askInput = new();
    private readonly Dictionary<string, string> scopeInstructions = new(StringComparer.Ordinal);
    private ShellJobBindings? shellJobs;
    private Action<bool>? timelineShowCuts;
    private bool askCompositionJustEnded;
    private bool timelineVisible = true;
    private WorkspaceVariant workspaceVariant;
    private WorkspaceCanvasTab canvasTab;
    private bool canvasViewerVisible = true;
    private bool canvasTimelineVisible = true;
    private bool viewerBeforeCanvas;

    private RadioButton SelectedCanvasButton => canvasTab switch
    {
        WorkspaceCanvasTab.Transcript => CanvasTranscript,
        _ => CanvasViewer
    };

    private bool CanToggleShellTimeline => ViewModel.NotesMode is null;
    private bool TimelineShown => CanToggleShellTimeline &&
        (workspaceVariant.TimelineInCanvas() ? canvasTab == WorkspaceCanvasTab.Viewer && canvasTimelineVisible : timelineVisible);

    internal void ApplyWorkspaceLayout(WorkspaceVariant variant)
    {
        if (!ready || workspaceVariant == variant) return;
        var focused = XamlRoot is null ? null : FocusManager.GetFocusedElement(XamlRoot) as Control;
        var previous = workspaceVariant;
        var leavingCanvasFocus = previous.TimelineInCanvas() && !variant.TimelineInCanvas() && InputState.DescendsFrom(focused, CanvasTabs);
        workspaceVariant = variant;
        if (previous.StageBeforeChat() != variant.StageBeforeChat())
        {
            WorkArea.ColumnDefinitions.Remove(ChatColumn);
            WorkArea.ColumnDefinitions.Remove(RightColumn);
            WorkArea.ColumnDefinitions.Insert(0, variant.StageBeforeChat() ? RightColumn : ChatColumn);
            WorkArea.ColumnDefinitions.Add(variant.StageBeforeChat() ? ChatColumn : RightColumn);
            WorkArea.Children.Remove(StageRegion);
            WorkArea.Children.Insert(variant.StageBeforeChat() ? 0 : 2, StageRegion);
            Grid.SetColumn(StageRegion, variant.StageBeforeChat() ? 0 : 2);
            Grid.SetColumn(ChatRegion, variant.StageBeforeChat() ? 2 : 0);
        }
        if (previous.TimelineInCanvas() != variant.TimelineInCanvas())
        {
            if (variant.TimelineInCanvas())
            {
                viewerBeforeCanvas = Viewer.IsChecked == true;
                var timelineHasFocus = InputState.DescendsFrom(focused, TimelineHost);
                var viewerHasFocus = InputState.DescendsFrom(focused, PreviewPane) || InputState.DescendsFrom(focused, FrameRow);
                if (timelineHasFocus) canvasTimelineVisible = true;
                if (viewerHasFocus) canvasViewerVisible = true;
                var focusIsMedia = timelineHasFocus || viewerHasFocus;
                canvasTab = !focusIsMedia && rightContent?.IsTranscript == true ? WorkspaceCanvasTab.Transcript
                    : WorkspaceCanvasTab.Viewer;
                WorkArea.Children.Remove(TimelineHost);
                Grid.SetRow(TimelineHost, 2);
                Grid.SetColumnSpan(TimelineHost, 1);
                StageRegion.Children.Add(TimelineHost);
            }
            else
            {
                Viewer.IsChecked = viewerBeforeCanvas;
                StageRegion.Children.Remove(TimelineHost);
                Grid.SetRow(TimelineHost, 2);
                Grid.SetColumnSpan(TimelineHost, 3);
                WorkArea.Children.Add(TimelineHost);
            }
        }
        RightColumn.MaxWidth = variant == WorkspaceVariant.ChatCentre ? Token("VcSizeRightColumnMax") : double.PositiveInfinity;
        UpdateCanvasPresentation();
        if (leavingCanvasFocus)
        {
            if (canvasTab == WorkspaceCanvasTab.Transcript) FocusTranscript();
            else if (!PreviewPlay.Focus(FocusState.Programmatic) && !Timeline.FocusTarget.Focus(FocusState.Programmatic))
                rightContent?.FocusTarget.Focus(FocusState.Programmatic);
        }
        else if (focused is not null && !focused.Focus(FocusState.Programmatic) && variant.TimelineInCanvas())
            SelectedCanvasButton.Focus(FocusState.Programmatic);
    }

    private void CanvasTabClicked(object sender, RoutedEventArgs args) => SelectCanvasTab(
        ReferenceEquals(sender, CanvasTranscript) ? WorkspaceCanvasTab.Transcript : WorkspaceCanvasTab.Viewer);

    private void SelectCanvasTab(WorkspaceCanvasTab tab)
    {
        canvasTab = tab;
        if (tab == WorkspaceCanvasTab.Transcript && rightContent?.IsTranscript == false)
            rightContent.Select(RightColumnTabs.Transcript);
        UpdateCanvasPresentation();
    }

    private void UpdateCanvasPresentation()
    {
        var canvas = workspaceVariant.TimelineInCanvas();
        CanvasTabs.Visibility = canvas ? Visibility.Visible : Visibility.Collapsed;
        if (canvas)
        {
            SelectedCanvasButton.IsChecked = true;
            Viewer.IsChecked = canvasTab == WorkspaceCanvasTab.Viewer && canvasViewerVisible;
        }
        TimelineHost.Visibility = TimelineShown ? Visibility.Visible : Visibility.Collapsed;
        rightContent?.AllowTranscriptBody(!canvas || canvasTab == WorkspaceCanvasTab.Transcript);
        PreviewPane.Visibility = FrameRow.Visibility = Viewer.IsChecked == true
            ? Visibility.Visible : Visibility.Collapsed;
        FitViewer(ActualWidth);
        SizeStageLayout();
        viewerHost?.SetPlayback(ViewModel.SourceTime, preview?.Position.IsPlaying == true, TimelineShown);
    }
    private string? askScope;
    private bool shellInitialized;
    private bool ShellReady => ready && !disposed && !ViewModel.IsLeaving;
    private bool ShellEditable => ShellReady && !ViewModel.IsReadOnly && !ViewModel.Busy;
    internal string ShellStatus => ViewModel.Notice.Length > 0 ? ViewModel.Notice
        : shellJobs?.Status?.Invoke() is { Length: > 0 } activity ? activity
        : FindClips.Running is { } finding ? $"Finding clips · {finding}"
        : ViewModel.LlmRuns.IsBusy ? "AI request running"
        : ViewModel.Busy ? "Working…"
        : $"{ViewModel.SummaryLine} · {ViewModel.TimeLabel}" + (aiStatus.Length > 0 ? " · " + aiStatus : "") + (ViewModel.IsReadOnly ? " · Read-only" : "");
    /// <summary>The chosen AI, its model and the effort AI decisions send: "Claude Code · Opus (latest) · extra high"; empty with
    /// no AI chosen.</summary>
    private string aiStatus = "";
    private async Task RefreshAiStatusAsync()
    {
        var selected = App.Services.Get("llm.connector", "");
        var entry = selected.Length == 0 ? null : (await ProviderCatalog.ReadAsync(lifetime.Token)).FirstOrDefault(item => item.WireId == selected);
        aiStatus = entry is null ? "" : AiEffortLabel.Status(entry.ShortName, entry.Metadata, App.Services.Get("llm.model." + entry.WireId, entry.DefaultModel));
    }

    public void ConfigureShellJobs(ShellJobBindings? bindings)
    {
        if (disposed) return;
        shellJobs = bindings;
        if (ready) UpdateShellChrome();
    }

    public void ConfigureTimelineShell(Action<bool>? setShowCuts)
    {
        if (disposed) return;
        timelineShowCuts = setShowCuts;
        timelineShowCuts?.Invoke(ShowCuts.IsChecked == true);
    }

    public void RefreshShellPresentation() { if (ready && !disposed) owner.RefreshShellChrome(); }

    internal void RevealOutline(int wordIndex)
    {
        if (!ShellReady || wordIndex < 0 || wordIndex >= ViewModel.Words.Count) return;
        RevealTranscript();
        ViewModel.Select(wordIndex);
        Transcript.RevealWord(wordIndex);
        _ = RunAsync(() => SeekSourceAsync(ViewModel.SourceTime), "Preview");
    }

    private void InitializeShell()
    {
        Tabs.ScopeRequested += (_, clipId) => owner.ShowScope(clipId, keepSelection: true);
        ShellAsk.TextCompositionStarted += (_, _) => askInput.CompositionStarted();
        ShellAsk.TextCompositionEnded += (_, _) => { askInput.CompositionEnded(); askCompositionJustEnded = true; };
        ShellAsk.AddHandler(UIElement.KeyUpEvent, new KeyEventHandler((_, _) => askCompositionJustEnded = false), true);
        shellInitialized = true;
        UpdateShellChrome();
        DisplayChanged(this, new());
    }

    internal void UpdateShellChrome()
    {
        if (!shellInitialized || disposed) return;
        var active = ViewModel.State?.ActiveClipId;
        Tabs.Sync(ViewModel.Clips, active);
        if (askScope != active)
        {
            scopeInstructions[askScope ?? ""] = ShellAsk.Text;
            askScope = active;
            ShellAsk.Text = scopeInstructions.GetValueOrDefault(active ?? "", "");
        }
        var clip = ViewModel.Clips.FirstOrDefault(clip => clip.Id == active);
        AutomationProperties.SetHelpText(Commands, clip is null ? "Full take" : $"Clip {clip.Number}: {clip.Title}");
        MakeClipCommand.IsEnabled = ShellEditable && ViewModel.TimelineMakeClipReason is null;
        AskButton.IsEnabled = ShellJobAvailable(ShellJob.Rewrite);
        AutomationProperties.SetHelpText(AskButton, ViewModel.RecordingVoiceReason() ?? (ViewModel.IsStoryClip ? EditorViewModel.StoryRewriteReason : ""));
        HookCommand.IsEnabled = ShellJobAvailable(ShellJob.Hook);
        UpdateMakeItCommand();
        UpdateToneButton();
        ToolTipService.SetToolTip(HookCommand, "Find hooks in the full take");
        ShellAsk.IsEnabled = ShellEditable && ViewModel.HasTranscript;
        UpdateFindClips();
        UpdateExport();
    }

    private ShellJobRequest ShellRequest(ShellJob job, string instruction = "")
    {
        var active = job is ShellJob.Hook or ShellJob.FindClips ? null : ViewModel.State?.ActiveClipId;
        var clip = ViewModel.Clips.FirstOrDefault(clip => clip.Id == active);
        var selection = job == ShellJob.Rewrite && ViewModel.HasSelection;
        var first = selection ? ViewModel.SelectionStart : clip is null ? 0 : ViewModel.Index(clip.Clip.StartWordId);
        var last = selection ? ViewModel.SelectionEnd : clip is null ? ViewModel.Words.Count - 1 : ViewModel.Index(clip.Clip.EndWordId);
        return new(job, ViewModel.Project, active, ViewModel.Words.Skip(Math.Max(0, first)).Take(Math.Max(0, last - first + 1)).Select(word => word.Id).ToArray(), instruction);
    }

    private bool ShellJobAvailable(ShellJob job, bool wholeScope = false)
    {
        if (job == ShellJob.Rewrite && (ViewModel.IsStoryClip || ViewModel.RecordingVoiceReason(wholeScope: wholeScope) is not null)) return false;
        if (!ShellReady || ViewModel.Busy) return false;
        if (job == ShellJob.Export && !CanOpenExport(ViewModel.State?.ActiveClipId)) return false;
        if (job != ShellJob.Export && !ShellEditable) return false;
        if (job is ShellJob.FindClips or ShellJob.Hook && !ViewModel.CanFindClips) return false;
        var request = ShellRequest(job, ShellAsk.Text);
        if (shellJobs is { } bindings) return bindings.Available(request);
        return job switch
        {
            ShellJob.Rewrite => ShellEditable && ViewModel.HasTranscript,
            ShellJob.FindClips => ViewModel.CanFindClips,
            ShellJob.Export => CanOpenExport(request.ClipId),
            _ => false
        };
    }

    private async Task OpenShellJobAsync(ShellJob job, string instruction = "", FrameworkElement? anchor = null)
    {
        if (job == ShellJob.Export) { await OpenExportTargetAsync(ViewModel.State?.ActiveClipId); return; }
        if (!ShellJobAvailable(job)) return;
        var request = ShellRequest(job, instruction);
        if (shellJobs is { } bindings)
        {
            if (bindings.Available(request)) await bindings.OpenAsync(request);
            return;
        }
        switch (job)
        {
            case ShellJob.Rewrite:
                if (!ViewModel.HasSelection && request.WordIds.Count > 0)
                {
                    ViewModel.Select(ViewModel.Index(request.WordIds[0]));
                    ViewModel.Select(ViewModel.Index(request.WordIds[^1]), true);
                }
                await OpenRewriteAsync(false, instruction);
                break;
            case ShellJob.FindClips: await FindClips.ShowAsync(anchor ?? Commands); break;
        }
    }

    private bool CanOpenExport(string? clipId) => ViewModel.PendingExportLine is not null
        ? !demo && !ViewModel.Busy && !ViewModel.IsLeaving && ViewModel.PendingExportPublishReason is null &&
            ViewModel.Clips.FirstOrDefault(clip => clip.Id == clipId)?.IsSuggested != true
        : ViewModel.ExportBlocked(demo, MediaPath is null || media is null, clipId) is null;

    private string ExportEntryLabel(string? clipId) => ViewModel.PendingExportTitle(ExportDialogRouting.PendingAspects) ??
        (clipId is null ? "Export video…" : "Export clip…");

    private Task OpenExportTargetAsync(string? clipId, bool startPending = false) => RunAsync(async () =>
    {
        if (!ShellReady) return;
        if (!CanOpenExport(clipId))
        {
            var reason = ViewModel.PendingExportPublishReason ?? ViewModel.ExportBlocked(demo, MediaPath is null || media is null, clipId) ?? "Finish the current task first.";
            if (ViewModel.Notice.Length == 0) ViewModel.Notice = reason;
            Transcript.Announce(reason);
            return;
        }
        if (shellJobs is { } bindings)
        {
            var target = ViewModel.Clips.FirstOrDefault(clip => clip.Id == clipId);
            var first = target is null ? 0 : ViewModel.Index(target.Clip.StartWordId);
            var last = target is null ? ViewModel.Words.Count - 1 : ViewModel.Index(target.Clip.EndWordId);
            var request = ShellRequest(ShellJob.Export) with { ClipId = clipId, StartPendingExport = startPending,
                WordIds = ViewModel.Words.Skip(Math.Max(0, first)).Take(Math.Max(0, last - first + 1)).Select(word => word.Id).ToArray() };
            if (bindings.Available(request)) await bindings.OpenAsync(request);
        }
        else await ExportAsync(clipId, startPending);
    }, "Export");

    /// <summary>A row's "Captions": the right column shows, and focus goes to the open scope's Captions panel.</summary>
    internal void ShowCaptions()
    {
        if (Viewer.IsChecked != true) SetViewerVisible(true);
        rightContent?.ShowCaptions();
        captions?.FocusTarget.Focus(FocusState.Programmatic);
    }

    internal IReadOnlyList<ShellCommand> ShellCommands()
    {
        var blocked = ViewModel.IsReadOnly ? "Locate the original video first. Your edits are safe."
            : ViewModel.IsLeaving ? "The project is closing." : "Finish the current task first.";
        var wholeVoiceReason = ViewModel.RecordingVoiceReason(wholeScope: true) ?? ViewModel.StoryVoice()?.LipSyncReason;
        ShellCommand Command(string id, string title, string shortcut, Func<bool> available, Action action, string? reason = null) =>
            new(id, title, shortcut, () => ShellReady && available(), action, reason ?? blocked);
        return [
            Command("scope.full", "Open Full take", "Ctrl+2", () => true, () => owner.ShowScope(null)),
            Command("clip.make", "Make clip from selection", "Ctrl+Alt+K", () => ShellEditable && ViewModel.TimelineMakeClipReason is null, MakeClipAndReveal,
                ShellEditable && ViewModel.ExactRange is not null ? ViewModel.TimelineMakeClipReason : "Select transcript words in an editable project first."),
            Command("edit.undo", "Undo", "Ctrl+Z", () => ShellEditable && ViewModel.CanUndo, ViewModel.Undo, ViewModel.UndoReason),
            Command("edit.redo", "Redo", "Ctrl+Y", () => ShellEditable && CanRedoWithChat, RedoWithChat, ViewModel.RedoReason),
            Command("edit.tighten", "Tighten scope (local)", ShortcutPolicy.TightenScopeGesture, () => ShellEditable && ViewModel.WorkspaceEditReason(AgentSuggestions.TightenScope) is null, TightenScope),
            Command("edit.fillers", "Cut fillers", "Ctrl+Shift+U", () => ShellEditable && ViewModel.Summary.CanCutFillers, () => FillersClicked(this, new())),
            Command("edit.pauses", "Tighten pauses", "Ctrl+Shift+P", () => ShellEditable && ViewModel.Summary.CanTighten, () => PausesClicked(this, new())),
            Command("edit.restore", "Restore cuts", "Ctrl+Shift+R", () => ShellEditable && ViewModel.Summary.HasEdits, () => RestoreClicked(this, new())),
            Command("job.rewrite", "Rewrite…", "Ctrl+R", () => ShellJobAvailable(ShellJob.Rewrite),
                () => _ = RunAsync(() => OpenShellJobAsync(ShellJob.Rewrite, ShellAsk.Text), "Rewrite"),
                ViewModel.RecordingVoiceReason() ?? ViewModel.StoryVoice()?.RewriteReason ?? "Rewrite needs an editable transcript and the current right-panel capability."),
            Command("voice.wholeTake", "Revoice Whole Take, with Lip Sync", "", () => ShellJobAvailable(ShellJob.Rewrite, wholeScope: true),
                () => OpenWholeTakeVoice(), wholeVoiceReason ?? "Open an editable transcript to revoice this take."),
            Command("voice.redoWholeTake", "Redo Voice and Lip Sync", "", () => ShellJobAvailable(ShellJob.Rewrite, wholeScope: true) &&
                WholeClipRevoice.IsRevoiced(ViewModel.Project.Edits.ActiveClipId ?? WholeClipRevoice.FullTakeId, ViewModel.Project),
                () => OpenWholeTakeVoice(redo: true), wholeVoiceReason ?? "Use a whole-take revoice first."),
            Command("clip.makeIt", ViewModel.State?.ActiveClipId is { } makeItClip ? ViewModel.MakeItTitle(makeItClip) : "✦ Make it postable", "",
                () => ViewModel.State?.ActiveClipId is { } clip && ViewModel.CanMakeItPostable(clip), () => MakeItPostable(ViewModel.State!.ActiveClipId!),
                (ViewModel.State?.ActiveClipId is { } target ? ViewModel.MakeItRecordingReason(target) : null) ??
                "Open a clip with words to keep, and finish the current task first."),
            Command("clips.makeTop", $"✦ Make top {Math.Min(3, ViewModel.SuggestedClips.Count)} postable", "", () => ViewModel.CanMakeTopPostable, () => MakeTopPostable(),
                ViewModel.MakeTopRecordingReason ?? "Find clips first, and finish the current task first."),
            Command("job.hook", "Find hooks", "", () => ShellJobAvailable(ShellJob.Hook), () => _ = RunAsync(() => OpenShellJobAsync(ShellJob.Hook), "Hook"), "Transcribe the video and finish the current task first."),
            Command("job.find", "Find clips…", "Ctrl+Shift+K", () => ShellJobAvailable(ShellJob.FindClips), () => _ = RunAsync(() => OpenShellJobAsync(ShellJob.FindClips), "Find clips"), "Transcribe the video and finish the current task first."),
            Command("recording.versions", "Show Other Versions of This Line", ShortcutPolicy.RecordingVersionsGesture,
                () => Transcript.OtherRecordingVersionsAvailable(TimelineHasFocus), () => Transcript.ShowOtherRecordingVersions(TimelineHasFocus), "Choose a line with other versions in the clip."),
            Command("job.export", ExportEntryLabel(ViewModel.State?.ActiveClipId), "Ctrl+E", () => ShellJobAvailable(ShellJob.Export),
                () => _ = OpenExportTargetAsync(ViewModel.State?.ActiveClipId, startPending: true),
                ViewModel.PendingExportPublishReason ?? ViewModel.ExportBlocked(demo, MediaPath is null || media is null, ViewModel.State?.ActiveClipId)),
            Command("view.cuts", ShowCuts.IsChecked == true ? "Hide cuts" : "Show cuts", "Ctrl+Alt+C", () => ViewModel.HasTranscript, ToggleShellCuts),
            Command("view.timeline", TimelineShown ? "Hide timeline" : "Show timeline", "Ctrl+J",
                () => CanToggleShellTimeline, ToggleShellTimeline, "Notes mode shows the recording's own timeline"),
            Command("view.notes", "Take notes on this recording", "", () => !demo && ViewModel.NotesEntryReason is null, () => OpenRecordingNotes(), ViewModel.NotesEntryReason),
            Command("view.viewer", Viewer.IsChecked == true ? "Hide viewer" : "Show viewer", "Ctrl+Shift+I", () => true, () => SetViewerVisible(Viewer.IsChecked != true)),
            Command("view.find", "Find transcript words", "Ctrl+F", () => ViewModel.HasTranscript, () => FindClicked(this, new())),
            // Picture (looks spec §3.9): the tab, and Compare as a toggle (the backslash key holds it).
            Command("picture.open", "Open Picture", "", () => ViewModel.Picture.IsAvailable, () => ShowPicture(), "This recording has no picture to color."),
            Command("picture.compare", ViewModel.Picture.Comparing ? "Stop Comparing with As Filmed" : "Compare with As Filmed", "\\",
                () => ViewModel.Picture.Comparing || ViewModel.Picture.CompareReason is null, TogglePictureCompare, ViewModel.Picture.CompareReason),
            Command("tab.pin", "Keep preview tab open", "", () => Tabs.Model.ActiveClipId is not null && Tabs.Model.Items.Any(tab => !tab.Pinned), Tabs.PinActive),
            Command("project.saveAs", "Save project as…", "", () => !demo && !ViewModel.IsLeaving && !ViewModel.Busy, () => SaveAsClicked(this, new())),
            Command("project.reveal", "Show project file", "", () => owner.ProjectPath is not null, () => ShowProjectClicked(this, new())),
            Command("project.locate", "Locate original video…", "", () => ViewModel.IsReadOnly && !demo && !ViewModel.Busy, () => _ = LocateAsync())
        ];
    }

    internal void OpenWholeTakeVoice(bool redo = false) => _ = RunAsync(() =>
        OpenRewriteAsync(false, wholeClipIntent: redo ? WholeClipIntent.RedoVoice : WholeClipIntent.Revoice), "Whole-take voice");

    private void TightenScope()
    {
        if (!ShellEditable) return;
        if (ViewModel.RunWorkspaceEdit(AgentSuggestions.TightenScope))
            Transcript.Announce("Tightened this scope. Undo restores the cuts.");
    }
    private void HandleShellAskKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (args.Key != VirtualKey.Enter || !askInput.MaySubmit(askCompositionJustEnded)) return;
        args.Handled = true;
        ShellAskClicked(sender, new());
    }
    internal void ToggleShellCuts() { ShowCuts.IsChecked = ShowCuts.IsChecked != true; DisplayChanged(this, new()); }
    internal void ToggleShellTimeline()
    {
        if (!CanToggleShellTimeline) return;
        var inside = InputState.DescendsFrom(FocusManager.GetFocusedElement(XamlRoot) as DependencyObject, TimelineHost);
        if (workspaceVariant.TimelineInCanvas())
        {
            if (canvasTab == WorkspaceCanvasTab.Viewer)
            {
                canvasTimelineVisible = !canvasTimelineVisible;
                UpdateCanvasPresentation();
            }
            else
            {
                canvasTimelineVisible = true;
                SelectCanvasTab(WorkspaceCanvasTab.Viewer);
            }
            if (inside) SelectedCanvasButton.Focus(FocusState.Programmatic);
            owner.RefreshShellChrome();
            return;
        }
        timelineVisible = !timelineVisible;
        TimelineHost.Visibility = TimelineShown ? Visibility.Visible : Visibility.Collapsed;
        SizeStageLayout();
        viewerHost?.SetPlayback(ViewModel.SourceTime, preview?.Position.IsPlaying == true, TimelineShown);
        if (!TimelineShown && inside) FocusTranscript();
        owner.RefreshShellChrome();
    }
}
