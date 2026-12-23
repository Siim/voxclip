using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using VoxClip.App.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Speech;
using VoxClip.Core.Services.VoiceLab;
using VoxClip.Core.Services.Media;
using VoxClip.Media.Pipeline;
using VoxClip.Media.Captions;
using VoxClip.Media.VoiceLab;
using Windows.System;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Xaml.Media.Imaging;

namespace VoxClip.App.Pages;

public sealed partial class EditorPage : Page
{
    public EditorViewModel ViewModel { get; private set; } = null!;
    private readonly CancellationTokenSource lifetime = new();
    private MainWindow owner = null!;
    private IPreviewEngine? preview;
    private PreviewPresenter? presenter;
    private CaptionsPanel? captions;
    private Controls.RightColumn? rightContent;
    private MusicSection? timelineMusicSection;
    private RewriteSession? rewrite;
    private ElevenLabsRegion? rewriteGenerationRegion;
    private long rewriteOpenRevision;
    private MediaInfo? media;
    private EditorMediaState mediaState;
    private long standInGeneration;
    private Task pendingStandIn = Task.CompletedTask;
    private bool demo;
    private bool ready;
    private readonly TaskCompletionSource aspectLoaded = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private bool disposed;
    private CancellationTokenSource? autosave;
    private Task pendingSave = Task.CompletedTask;
    private PendingProjectSave projectWrites = null!;
    private Task pendingWaveform = Task.CompletedTask;
    private CancellationTokenSource? waveformRequest;
    private ProjectMedia? waveformMedia;
    private ProjectLeaveBoundary leave = null!;
    /// <summary>This editor's lease on its project's cache entry, from opening to closing (architecture §8.2).</summary>
    private OpenProjectCacheLease? cacheLease;
    private readonly SemaphoreSlim previewChanges = new(1, 1);
    private readonly SemaphoreSlim saves = new(1, 1);
    private string pauseBreath = "natural";
    private double previewDuration;
    /// <summary>The previewed clip's speed: the transport shows rendered time, positions stay edited (design §6.9).</summary>
    private Core.Domain.Clips.ClipSpeedTiming previewSpeed = new(1);
    private Project? previewProject;
    private (double Time, bool OnEditedAxis)? previewStop;
    private double? previewStoryEnd;
    /// <summary>Play/Pause reads the playing state from before an open correction is saved (design §4.2).</summary>
    private readonly PlaybackToggle playback = new();
    private string? previewClipId;
    // Home keeps this page alive and re-inserts it, so Loaded moves no focus: a chosen sidebar row keeps it (design C15).
    // Opening a project focuses the transcript once, at the end of OpenAsync.
    public EditorPage()
    {
        InitializeComponent();
        Aspect.Loaded += AspectLoaded;
        SearchText.GotFocus += (_, _) => Transcript.HideSelectionFlyout();
        PreviewStandIn.SizeChanged += (_, _) => PositionStageMessage();
        FrameRow.SizeChanged += (_, _) => SizeStageLayout();
        WorkArea.SizeChanged += (_, _) => SizeStageLayout();
        ClipStripHost.SizeChanged += (_, _) => SizeStageLayout();
    }
    public static bool HasText(string? text) => !string.IsNullOrEmpty(text);
    private void AspectLoaded(object sender, RoutedEventArgs args)
    {
        Aspect.Loaded -= AspectLoaded;
        aspectLoaded.TrySetResult();
    }
    /// <summary>The project file, set before the page opens and moved by Save As.</summary>
    internal string? ProjectPath { get; set; }
    /// <summary>The take's resolved video, or null when it can't be found or the project is a demo fixture.</summary>
    internal string? MediaPath { get; private set; }
    internal bool IsDemo => demo;
    /// <summary>Find clips in this take: its flyout, and the "Finding clips…" row and callout it puts in the pane.</summary>
    internal FindClipsJob FindClips { get; private set; } = null!;

    internal async Task OpenAsync(MainWindow window, Project project, string? mediaPath, bool demoMode, bool newVideoImport,
        (string OriginalContentKey, MediaInfo Media)? importPreview, CancellationToken ct)
    {
        owner = window;
        owner.BindClipStrip(ClipStripHost);
        demo = demoMode;
        mediaState = demo ? EditorMediaState.Demo : mediaPath is null ? EditorMediaState.Missing : project.Media.Source.Video is null ? EditorMediaState.AudioOnly : EditorMediaState.Ready;
        MediaPath = demoMode ? null : mediaPath;
#if DEBUG
        ViewModel = demo ? new(project, DemoProject.Reduce, DemoProject.Summarize) : new(project, newVideoImport: newVideoImport);
        preview = demo ? new DemoPreviewEngine() : new PreviewEngine();
#else
        ViewModel = new(project, newVideoImport: newVideoImport);
        preview = new PreviewEngine();
#endif
        if (importPreview is { } binding) ViewModel.SetImportPreview(binding.OriginalContentKey, binding.Media);
        ViewModel.SetOtherRecordingLinesExpanded(!demo && App.Services.Get(OtherRecordingLinesSetting, false));
        ViewModel.SetMediaUnavailable(!demo && mediaPath is null);
        // Eviction never strips or removes the entry of a project open in any window, and opening it marks it used.
        if (!demo) { cacheLease = new(App.Services.Cache); cacheLease.Hold(project.Media.Source.ContentKey); }
        projectWrites = new(project, ViewModel.MarkSaved);
        // The journal settles at the open too, so the takes a project used go even when it never closed cleanly (a crash).
        SettleTakeJournal();
        ViewModel.SetVoiceLabLabelPosition(VoiceLabSettingsState.LabelPosition(App.Services.Settings.GetString("voiceLab.labelPosition")));
        ViewModel.SetExportRecords(App.Services.ExportLedger.Records);
        App.Services.ExportLedger.Changed += LedgerChanged;
        LocateMedia.Visibility = ViewModel.IsReadOnly ? Visibility.Visible : Visibility.Collapsed;
        // A leave never starts over the open Rewrite's paid takes (Mac WorkspaceShell.leave): the notice says how to go on.
        leave = new(ViewModel);
        ViewModel.SaveProjectWork = SaveProjectWorkAsync;
        FindClips = new(ViewModel, lifetime.Token);
        FindClips.Announcement += (_, text) => Transcript.Announce(text);
        previewStage = new((level, category, message) => App.Services.Log.Write(level, category, message), text => Transcript.Announce(text));
        previewStage.Changed += (_, _) => ShowPreviewStage();
        Hook(preview);
        ViewModel.Changed += ModelChanged;
        ViewModel.RewriteRestoredByUndo += ShowRewriteRestoredByUndo;
        ViewModel.SelectionChanged += SelectionChanged;
        ViewModel.SaveRequested += SaveRequested;
        AttachCutEdges();
        pauseBreath = App.Services.Get("editing.pauseBreath", "natural");
        App.Services.SettingsChanged += EditorSettingsChanged;
        Transcript.Attach(ViewModel);
        Transcript.RecordingAuditionRequested = PlayRecordingAudition;
        Transcript.StopRecordingAuditionRequested = StopRecordingAudition;
        Transcript.LocateRecordingRequested = LocateRecording;
        Transcript.TranscribingRecordingLabel = () => TranscribingRecordingLabel;
        Transcript.RewriteRequested += (_, _) => _ = RunAsync(() => OpenShellJobAsync(ShellJob.Rewrite, ShellAsk.Text), "Rewrite");
        Transcript.RetryTranscriptionSpotRequested += (ids, choice) => _ = RetryTranscriptionSpotsAsync(ids, choice);
        Timeline.Attach(ViewModel);
        CaptionDrag.Attach(ViewModel);
        Transcript.SeekRequested += (_, _) => _ = RunAsync(() => SeekSourceAsync(ViewModel.SourceTime), "Preview");
        Transcript.MakeClipRequested += (_, _) => MakeClipAndReveal();
        Transcript.PlayRequested += (_, _) => _ = RunAsync(PlayFromHereAsync, "Preview");
        Transcript.PreviewCutRequested += (_, _) => _ = RunAsync(PreviewCutAsync, "Preview");
        Timeline.SeekRequested += (_, seek) =>
        {
            RevealRecordingAt(seek.Source);
            _ = RunAsync(() => SeekSourceAsync(seek), "Preview");
        };
        Timeline.PlayRequested += (_, _) => _ = RunAsync(TogglePlaybackAsync, "Preview");
        Timeline.MakeClipRequested += (_, _) => MakeClipAndReveal();
        ViewModel.TimelineRangePlayRequested += (_, range) => _ = RunAsync(() => PlayTimelineRangeAsync(range), "Preview");
        Timeline.OpenMusicRequested += (_, _) =>
        {
            ShowChatMusic();
            timelineMusicSection?.FocusSearch();
        };
        ViewModel.PropertyChanged += (_, args) =>
        {
            if (args.PropertyName is nameof(EditorViewModel.UnappliedRewrites) or nameof(EditorViewModel.Project) or
                nameof(EditorViewModel.Busy) or nameof(EditorViewModel.IsLeaving) or nameof(EditorViewModel.IsReadOnly)) RefreshUnappliedRewrites();
            if (args.PropertyName is nameof(EditorViewModel.CanExport) or nameof(EditorViewModel.PendingExportPublishReason)) UpdateExport();
            if (args.PropertyName is nameof(EditorViewModel.CanUndo) or nameof(EditorViewModel.CanRedo) or
                nameof(EditorViewModel.UndoReason) or nameof(EditorViewModel.RedoReason)) UpdateUndoRedo();
            if (args.PropertyName == nameof(EditorViewModel.IsReadOnly)) { UpdateAiTag(); SizeStage(); }
            if (args.PropertyName == nameof(EditorViewModel.Project))
            {
                if (noteStage is not null) RefreshRecordingNoteRows();
                if (!demo && recordingMediaInput != ViewModel.Project.Media) RefreshRecordingMedia();
                if (waveformMedia is not null && waveformMedia != ViewModel.Project.Media) RequestWaveform();
            }
            if (args.PropertyName is nameof(EditorViewModel.Busy) or nameof(EditorViewModel.CanFindClips)) UpdateFindClips();
            if (args.PropertyName is nameof(EditorViewModel.TranscriptRecordingView) or nameof(EditorViewModel.Busy)) RefreshSelectorBar();
            if (args.PropertyName == nameof(EditorViewModel.RecordingMediaRevision))
            {
                RefreshSelectorBar();
                Transcript.RefreshRecordingAvailability();
                RefreshRecordingPlayback();
                if (ready)
                {
                    UpdateRewriteCommand();
                    if (shellInitialized) UpdateShellChrome();
                    else { UpdateExport(); UpdateMakeItCommand(); }
                }
                if (waveformMedia is not null && ViewModel.HasSeveralRecordings) RequestWaveform();
            }
        };
        if (!demo) await RefreshRecordingMediaAsync(ct);
        RefreshSelectorBar();
        Untranscribed.Visibility = ViewModel.HasTranscript ? Visibility.Collapsed : Visibility.Visible;
        UpdateFindClips();
        Bindings.Update();
#if DEBUG
        App.Services.Log.Write(VoxClip.Core.Services.Logging.LogLevel.Info, "startup", "open stage=aspect-wait");
#endif
        await EditorInitialSelection.ApplyAsync(project.Export.Aspect, aspectLoaded.Task, index => Aspect.SelectedIndex = index, ct);
#if DEBUG
        App.Services.Log.Write(VoxClip.Core.Services.Logging.LogLevel.Info, "startup", "open stage=aspect-ready");
#endif
        captions = new(ViewModel, () => MediaPath, lifetime.Token);
        if (!demo)
        {
            timelineMusicSection = new(ViewModel, () => WinRT.Interop.WindowNative.GetWindowHandle(owner));
        }
        captions.FitChanged += (_, _) => SizeStage();
        CaptionsHost.Children.Remove(TranscriptPane);
        rightContent = new(captions, timelineMusicSection, TranscriptPane, () => OpenRewriteAsync(insertion: false));
        rightContent.ChromeSizeChanged += (_, _) => SizeStageLayout();
        rightContent.TabRequested += (_, _) =>
        {
            if (workspaceVariant.TimelineInCanvas()) SelectCanvasTab(rightContent.IsTranscript ? WorkspaceCanvasTab.Transcript : WorkspaceCanvasTab.Viewer);
        };
        EditorNotices.SizeChanged += (_, _) => SizeStageLayout();
        InitializeAgentChat();
        Grid.SetRow(rightContent, 1);
        CaptionsHost.Children.Add(rightContent);
        InitializeIntegratedEditor();
        InitializeMakeIt();
        InitializePicture();
        SelectionChanged(this, EventArgs.Empty);
        await captions.InitializeAsync();
#if DEBUG
        App.Services.Log.Write(VoxClip.Core.Services.Logging.LogLevel.Info, "startup", "open stage=captions-ready");
#endif
        await RefreshAiStatusAsync();
#if DEBUG
        App.Services.Log.Write(VoxClip.Core.Services.Logging.LogLevel.Info, "startup", "open stage=ai-status-ready");
#endif
        InstallAccelerators();
        if (demo) media = MediaFromProject(project);
        else if (mediaPath is not null)
        {
            try { media = await App.Services.Probe.ProbeAsync(mediaPath, ct); }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
            catch (Exception exception) { PreviewFailed(exception); }
        }
        if (mediaPath is null || demo) ViewModel.Notice = EditorMediaPresentation.Notice(mediaState, EditorMediaPresentation.FileName(project.Media.Source.AbsolutePath));
        ready = true;
        ApplyWorkspaceLayout(owner.Shell.WorkspaceVariant);
        StartHarnessReview();
        InitializeShell();
        projectWrites.Mark(ViewModel.Project);
        ViewModel.KeepSpokenRetakesInClaudeMode();
        UpdateAiTag();
        UpdateExport();
        ShowViewer(true);
        FitViewer(ActualWidth);
        await RunAsync(async () =>
        {
            if (media is null || preview is null) return;
            try
            {
                var capturedProject = ViewModel.Project;
                var snapshot = await SnapshotAsync(ct);
                if (!ReferenceEquals(capturedProject, ViewModel.Project)) return;
                previewDuration = snapshot.Timeline.Duration;
                RememberStoryEnd(snapshot.Timeline);
                previewSpeed = snapshot.Speed;
                previewStage.Cleared();
                await preview.LoadAsync(snapshot, null, ct);
                previewProject = capturedProject;
                loadedSnapshot = snapshot;
                previewStage.ClearRecordingRetry();
                CaptionDrag.Update(snapshot.Captions, 0);
                Timeline.SetCaptionTrack(snapshot.Captions, snapshot.Timeline, capturedProject);
            }
            catch (Exception exception)
            {
                Unhook(preview);
                await preview.DisposeAsync();
                preview = null;
                PreviewImage.Source = null;
                PreviewFailed(exception);
                return;
            }
            presenter = new(PreviewImage, preview, PositionChanged, PreviewFailed, demo ? frame => captions?.UpdateStill(frame) : null) { Display = PreviewDisplay() };
            presenter.Attach(loadedSnapshot);
            presenter.Start(); PreviewStandIn.Visibility = Visibility.Collapsed;
        }, "Preview");
        RequestWaveform();
        if (ViewModel.IsReadOnly) pendingStandIn = RenderUnavailableCaptionsAsync();
        Transcript.Focus(FocusState.Programmatic);
    }

    private void RequestWaveform()
    {
        waveformRequest?.Cancel();
        // Cut edges seat on the levels this load reads (editing §5.10); until it does, a new cut keeps today's padding.
        ViewModel.ClearCutEdgeLevels();
        waveformMedia = ViewModel.Project.Media;
        Timeline.SetRecordingMedia(null);
        Timeline.SetWaveform([]);
        if (disposed || demo || ViewModel.IsReadOnly || media is not { Audio: not null } source) return;
        var request = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        waveformRequest = request;
        pendingWaveform = LoadWaveformAsync(source, ViewModel.Project, request, pendingWaveform);
    }
    private async Task LoadWaveformAsync(MediaInfo source, Project project, CancellationTokenSource request, Task previous)
    {
        try
        {
            await previous;
            IReadOnlyList<float> levels;
            if (project.Media.SpokenSources is not { Count: > 0 })
            {
                levels = await App.Services.Waveform.GetAsync(source, project.Media.Source.ContentKey, request.Token);
                await LoadCutEdgeLevelsAsync(source, project.Media.Source.ContentKey, request);
            }
            else
            {
                var clock = ProjectClock.Build(project);
                var paths = await RecordingRendering.AvailableAsync(project, App.Services.Projects,
                    ProjectPath ?? source.Path, request.Token, source.Path);
                if (!disposed && !request.IsCancellationRequested && ReferenceEquals(waveformRequest, request)) Timeline.SetRecordingMedia(paths);
                const double bucketSeconds = .05;
                var samples = new float[checked((int)Math.Ceiling(clock.TotalSamples / (clock.SampleRate * bucketSeconds)))];
                // One recording that can't be probed or decoded is marked unreadable on its own; the others still load.
                await RecordingLoads.EachAsync(clock.Regions, async region =>
                {
                    if (!paths.TryGetValue(region.Key, out var reference) || reference.Audio is null) { CutEdgeLevelsUnreadable(region.Key, request); return; }
                    var recording = reference.AbsolutePath == source.Path ? source : await new FfmpegMediaProbe().ProbeAsync(reference.AbsolutePath, request.Token);
                    var localLevels = await App.Services.Waveform.GetAsync(recording, region.Key, request.Token);
                    var offset = (int)Math.Round(region.OffsetSamples / (clock.SampleRate * bucketSeconds));
                    var localCount = (int)Math.Ceiling(region.DurationSamples / (clock.SampleRate * bucketSeconds));
                    var gain = (float)Math.Pow(10, region.GainDb / 20);
                    for (var index = 0; index < Math.Min(Math.Min(localCount, localLevels.Count), samples.Length - offset); index++)
                        samples[offset + index] = localLevels[index] * gain;
                    await LoadCutEdgeLevelsAsync(recording, region.Key, request);
                }, (region, exception) =>
                {
                    UiError.WriteFailure(exception, "Waveform");
                    CutEdgeLevelsUnreadable(region.Key, request);
                }, request.Token);
                levels = samples;
            }
            if (!disposed && !request.IsCancellationRequested && ReferenceEquals(waveformRequest, request)) Timeline.SetWaveform(levels);
        }
        catch (OperationCanceledException) when (request.IsCancellationRequested) { }
        catch (Exception exception)
        {
            UiError.WriteFailure(exception, "Waveform");
            CutEdgeLevelsUnreadable(project.Media.Source.ContentKey, request);
        }
        finally
        {
            if (ReferenceEquals(waveformRequest, request)) waveformRequest = null;
            request.Dispose();
        }
    }

    private static MediaInfo MediaFromProject(Project project)
        => ExportRenderInput.Media(project);
    private async Task<ComposeSnapshot> SnapshotAsync(CancellationToken ct, EditState? stateOverride = null, Project? projectOverride = null)
    {
        if (projectOverride is null && stateOverride is null && agentChat is { UsesTemporaryPreview: true } chat)
        {
            projectOverride = chat.PreviewProject();
            stateOverride = EditingEngine.FromProject(projectOverride);
        }
        var source = media ?? MediaFromProject(projectOverride ?? ViewModel.Project);
        var state = projectOverride is null ? stateOverride ?? ViewModel.State : stateOverride;
        var project = projectOverride ?? ViewModel.ScopedProject(state);
        var scope = project.Edits.ActiveClipId is { } id ? VoiceLabOutputScope.Clip(id) : VoiceLabOutputScope.Full;
        VoiceLabRenderInput? voice = null;
        if (project.SchemaVersion >= 3)
        {
            var prepared = VoiceLabRenderContract.Prepare(project, scope, VoiceLabSettingsState.LabelPosition(App.Services.Settings.GetString("voiceLab.labelPosition")));
            if (prepared.OutputPlan.RequiresSyntheticRendering)
                voice = VoiceLabRenderInput.Capture(project, prepared, Path.Combine(App.Services.Data.Root, "VoiceLab"));
        }
        else VoiceLabProject.RequireLegacyRendering(project, scope);
        var plan = ExportRenderInput.Plan(source, state);
        // A clip's controls and the scope's effects render in preview and export alike (design §6.9, ai.md §18.5).
        var clip = ClipRenderInput.Resolve(project, project.Edits.ActiveClipId, App.Services.Data.Root, Core.Services.Project.SharedResources.ResolveRoot());
        // Windows "Animation effects" off: the preview holds still, as the Mac's Reduce Motion (export always zooms).
        if (clip is { Motion.Count: > 0 } && !Ui.AnimationsEnabled) clip = clip with { ReduceMotionInPreview = true };
        var output = ExportRenderInput.Output(source, project.Export, clip?.Controls);
        var outputSize = output.Size;
        CaptionTrack? captions = null;
        // Each clip renders in its own caption style: its pick, else the project default (design §6.6), with its translated
        // captions after the × masking (ai.md §18.2).
        var captionSettings = ClipCaptionStyles.Settings(project, project.Edits.ActiveClipId);
        if (!demo && state is not null && captionSettings.StyleId != "off" && this.captions?.Styles.FirstOrDefault(style => style.Id == captionSettings.StyleId) is { } style)
            captions = await CaptionEngine.BuildAsync(new(style, captionSettings, outputSize,
                ExportRenderInput.CaptionWords(project, state, plan, voice?.Prepared.OutputPlan, clip?.Effects?.Effects),
                state.Transcript.Language, voice?.Prepared.OutputPlan.Duration ?? plan.Duration), new HarfBuzzGlyphShaper(), null, ct);
        var snapshot = new ComposeSnapshot(source, plan, captions, output)
            { VoiceLab = voice, Clip = clip, LutDataRoot = Core.Services.Project.DataLocations.Resolve().Root };
        snapshot = voice?.CaptureSnapshot(snapshot) ?? snapshot;
        var projectPath = ProjectPath ?? source.Path;
        var recordingMedia = !demo && project.Media.SpokenSources is { Count: > 0 }
            ? await ViewModel.RefreshRecordingMediaAsync(App.Services.Projects, projectPath, source.Path, ct, project) : null;
        snapshot = await Task.Run(() => RecordingRendering.BindAsync(project, snapshot, App.Services.Projects,
            projectPath, ct, recordingMedia), ct);
        // Screen recordings placed over this scope replace the picture there, upright (doc/spec/context-demo.md, design §6.9).
        return snapshot with
        {
            ContextDemo = VoxClip.Core.Domain.ContextDemo.ContextDemoRendering.Resolve(project, project.Edits.ActiveClipId, snapshot.Timeline, App.Services.Data.Root),
            Footage = await FootageRendering.ResolveAsync(project, snapshot, App.Services.Projects, ProjectPath ?? source.Path, ct),
        };
    }
    private void PositionChanged(PreviewPosition position)
    {
        if (disposed) return;
        var sourceTime = position.SourceTime;
        if (position.EditedTime >= previewDuration && previewStoryEnd is { } storyEnd)
            sourceTime = storyEnd;
        else if (agentChat?.UsesTemporaryPreview != true && ViewModel.State?.ActiveClipId is { } clipId && position.EditedTime >= previewDuration &&
            ViewModel.Clips.FirstOrDefault(clip => clip.Id == clipId) is { } active &&
            ViewModel.Words.FirstOrDefault(word => word.Id == active.Clip.EndWordId) is { } endWord)
            sourceTime = endWord.End;
        var changed = Math.Abs(ViewModel.SourceTime - sourceTime) > 0.02;
        if (!ViewModel.TrySetPreviewPosition(sourceTime, position.EditedTime)) return;
        if (chatWasPlaying && !position.IsPlaying)
            agentChat?.PointAtPause(ViewModel.Project.Edits.ActiveClipId, position.EditedTime);
        chatWasPlaying = position.IsPlaying;
        UpdateViewerChat(position.IsPlaying);
        PicturePositionChanged(position, changed);
        var (elapsed, total) = PreviewClockLabel.Parts(previewSpeed.Rendered(position.EditedTime), previewSpeed.Rendered(previewDuration));
        TransportElapsed.Text = elapsed;
        TransportTotal.Text = " / " + total;
        PlayGlyph.Symbol = position.IsPlaying ? Symbol.Pause : Symbol.Play;
        AutomationProperties.SetName(PreviewPlay, PlaybackPresentation.Name(position.IsPlaying));
        if (PreviewPlay.IsEnabled) ToolTipService.SetToolTip(PreviewPlay, PlaybackPresentation.Hint(position.IsPlaying));
        Timeline.SetTransport(elapsed, total, position.IsPlaying);
        Timeline.SetStagedDucking(previewProject, (preview as PreviewEngine)?.MusicDuckingGainsDb, previewSpeed);
        Timeline.Position(sourceTime);
        viewerHost?.SetPlayback(position.EditedTime, position.IsPlaying, timelineVisible);
        CaptionDrag.Position(position.EditedTime);
        captions?.UpdatePosition(position.EditedTime, sourceTime);
        if (previewStop is { } stop && (stop.OnEditedAxis ? position.EditedTime : sourceTime) >= stop.Time && preview is not null)
        {
            previewStop = null;
            _ = RunAsync(auditioningRecording ? StopRecordingAuditionAsync : () => SourceTransportAsync(token => preview.PauseAsync(token)), "Preview");
        }
        if (changed) Transcript.RefreshVisuals();
    }
    private void PlaybackFaulted(object? sender, Exception exception)
    {
        DispatcherQueue.TryEnqueue(() => PreviewFailed(exception));
    }
    private void PreviewFailed(Exception exception)
    {
        if (disposed) return;
        if (previewStage.TryReportMissingRecording(ViewModel, exception))
        {
            PreviewImage.Source = null;
            _ = RunAsync(() => previewStage.RecheckMissingRecordingAsync(ViewModel,
                () => RefreshRecordingMediaAsync(lifetime.Token), RefreshRecordingPlayback), "Check recordings");
            return;
        }
        // A compositor failure is the preview's, not the video's: the stage says so, with Reload Preview (design §5.4.4 g).
        if (previewStage.TryReportLoadFailure(exception, ViewModel.Project.Media.Source.ContentKey)) return;
        // The video itself can't be read (§5.4.4 f): the stand-in and the transcript's notice say so, not the preview-failed line.
        previewStage.Cleared();
        ViewModel.SetMediaUnavailable(true);
        mediaState = EditorMediaState.Corrupt;
        PreviewImage.Source = null;
        LocateMedia.Visibility = Visibility.Visible;
        captions?.MediaUnavailable();
        ViewModel.Notice = EditorMediaPresentation.Notice(mediaState, EditorMediaPresentation.FileName(ViewModel.Project.Media.Source.AbsolutePath));
        UiError.WriteFailure(exception, "Preview");
        SizeStage();
        pendingStandIn = RenderUnavailableCaptionsAsync();
        UpdateExport();
    }
    private void AudioStatusChanged(object? sender, PreviewAudioStatus status)
    {
        const string noDevice = "No audio output device. Playing without sound.", inUse = "Another app is using the audio output. Playing without sound.";
        DispatcherQueue.TryEnqueue(() =>
        {
            if (disposed) return;
            if (status != PreviewAudioStatus.Available) ViewModel.Notice = status == PreviewAudioStatus.OutputInUse ? inUse : noDevice;
            else if (ViewModel.Notice is noDevice or inUse) ViewModel.Notice = "";
        });
    }
    /// <summary>Make clip needs words selected, or an exact range that reaches a word (design §6.2, issue #41).</summary>
    private void SelectionChanged(object? sender, EventArgs args)
    {
        if (ViewModel.ExactRange is not null) AimAtTimelineSelection();
        else if (ViewModel.AskClaudeWordSelection is { } selection) agentChat?.PointAt(selection);
        RefreshRecordingSelection();
        MakeClipCommand.IsEnabled = ViewModel.TimelineMakeClipReason is null;
        PreviewCutCommand.IsEnabled = RecordingPlaybackHold is null && ViewModel.CanPreviewCut;
        UpdateRewriteCommand();
        UpdateShellChrome();
        if (ready && ViewModel.IsReadOnly) pendingStandIn = RenderUnavailableCaptionsAsync();
    }
    private void UpdateRewriteCommand()
    {
        var recordingReason = ViewModel.RecordingVoiceReason();
        AutomationProperties.SetHelpText(RewriteCommand, recordingReason ?? (ViewModel.IsStoryClip ? EditorViewModel.StoryRewriteReason : ""));
        ToolTipService.SetToolTip(RewriteCommand, recordingReason ?? "Rewrite… (Ctrl+R)");
        if (shellInitialized && shellJobs is not null)
        {
            RewriteCommand.Visibility = Visibility.Visible;
            RewriteCommand.IsEnabled = ShellJobAvailable(ShellJob.Rewrite);
            return;
        }
        RewriteCommand.Visibility = Visibility.Visible;
        RewriteCommand.IsEnabled = ShellEditable && ViewModel.HasTranscript && !ViewModel.IsStoryClip && recordingReason is null;
    }
    private async Task RenderUnavailableCaptionsAsync()
    {
        var previous = pendingStandIn;
        var generation = ++standInGeneration;
        try
        {
            await previous;
            if (disposed || !ViewModel.IsReadOnly || generation != standInGeneration) return;
            var snapshot = await SnapshotAsync(lifetime.Token);
            var track = snapshot.Captions;
            var editedTime = snapshot.Timeline.MapTime(ViewModel.SourceTime);
            PixelBuffer? pixels = null;
            if (track is not null)
            {
                var scale = (PreviewStage.ActualWidth > 0 ? PreviewStage.ActualWidth : 320) / track.Frame.Width;
                pixels = await Task.Run(() => new SkiaCaptionRasterizer().RenderAsync(new(track, editedTime, ReduceMotion: true, Scale: scale), lifetime.Token), lifetime.Token);
            }
            if (disposed || !ViewModel.IsReadOnly || generation != standInGeneration) return;
            CaptionDrag.Update(track, editedTime);
            if (pixels is not { } frame) { PreviewImage.Source = null; return; }
            var image = new WriteableBitmap(frame.Width, frame.Height);
            using (var stream = image.PixelBuffer.AsStream()) stream.Write(frame.Pixels.Span);
            image.Invalidate(); PreviewImage.Source = image;
        }
        catch (OperationCanceledException) { }
        catch (Exception exception) { UiError.WriteFailure(exception, "Preview card"); }
    }
    private void ModelChanged(object? sender, EventArgs args)
    {
        if (!ready || disposed) return;
        agentChat?.UpdateProject();
        RefreshSelectorBar();
        UpdateRecordingPlayback();
        UpdateExport();
        SizeStage();
        UpdateAiTag();
        Untranscribed.Visibility = ViewModel.HasTranscript ? Visibility.Collapsed : Visibility.Visible;
        UpdateFindClips();
        UpdateShellChrome();
        if (ViewModel.PreviewUpdateNeeded)
            playback.Refreshing(RunAsync(UpdatePreviewAsync, "Preview"));
        if (ViewModel.IsReadOnly) pendingStandIn = RenderUnavailableCaptionsAsync();
        if (!ViewModel.IsRelinking && !ViewModel.IsScopeChange) SaveRequested(sender, args);
    }
    private void SaveRequested(object? sender, EventArgs args)
    {
        if (ready && !disposed && !demo && !ViewModel.IsRelinking)
        {
            projectWrites.Mark(ViewModel.Project);
            autosave?.Cancel(); autosave?.Dispose();
            autosave = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            pendingSave = SaveAfterDelayAsync(autosave.Token);
        }
    }
    private void EditorSettingsChanged(object? sender, EventArgs args)
    {
        if (disposed || ViewModel.IsLeaving) return;
        ViewModel.KeepSpokenRetakesInClaudeMode();
        agentChat?.Refresh();
        _ = RefreshChatAgentsAsync();
        if (ViewModel.SetVoiceLabLabelPosition(VoiceLabSettingsState.LabelPosition(App.Services.Settings.GetString("voiceLab.labelPosition"))))
            _ = RunAsync(UpdatePreviewAsync, "Preview label position");
        rewriteOpenRevision++;
        if (App.Services.VoiceLabEnabled && rewrite is { IsOpen: true, Generation: not null } session &&
            rewriteGenerationRegion != ElevenLabsRegions.FromSettings(App.Services.Settings, App.Services.Log))
        {
            var rediscover = session.GenerationWindows.Any(window => window.HasStartedDiscovery);
            ConfigureRewriteGeneration(session);
            if (rediscover) _ = RediscoverRewriteAsync(session, session.GenerationWindows.ToArray());
        }
        rewrite?.SettingsChanged(App.Services.VoiceLabEnabled);
        _ = RunAsync(RefreshAiStatusAsync, "AI status");
        if (App.Services.VoiceLabEnabled && rewrite is { IsOpen: true, Generation: null } enabled) ConfigureRewriteGeneration(enabled);
        Transcript.ApplySettings();
        SelectionChanged(this, EventArgs.Empty);
        captions?.RefreshSamples();
        if (ViewModel.Music.Services is not null) ViewModel.Music.LoadFolder();
        var next = App.Services.Get("editing.pauseBreath", "natural");
        if (next == pauseBreath) return;
        pauseBreath = next;
        ViewModel.Apply(new EditOperation.SetPauseKeep(next switch { "tight" => 0.05, "relaxed" => 0.30, _ => 0.15 }));
    }
    private async Task SaveAfterDelayAsync(CancellationToken ct)
    {
        try { await Task.Delay(500, ct); await SaveAsync(ct); }
        catch (OperationCanceledException) { }
        catch (Exception exception) { ViewModel.Notice = UiError.Message(exception, "Save project"); }
    }
    private async Task SaveProjectWorkAsync()
    {
        try { await SaveAsync(CancellationToken.None); }
        catch (Exception exception) { ViewModel.Notice = UiError.Message(exception, "Save project"); }
    }
    private async Task SaveAsync(CancellationToken ct)
    {
        if (demo) return;
        await saves.WaitAsync(ct);
        try
        {
            var path = ProjectPath;
            if (projectWrites.HasChanges && !ViewModel.IsReadOnly) projectWrites.Mark(ViewModel.Project);
            if (path is not null)
            {
                await projectWrites.FlushAsync((project, token) => App.Services.Projects.SaveAsync(project, path, token), ct);
                owner.RecordSummary(ViewModel);
            }
        }
        finally { saves.Release(); }
    }
    private void LedgerChanged(object? sender, EventArgs args) => DispatcherQueue.TryEnqueue(() =>
    {
        if (!disposed) ViewModel.SetExportRecords(App.Services.ExportLedger.Records);
    });
    private async void LocateClicked(object sender, RoutedEventArgs args) => await LocateAsync();
    internal async Task LocateAsync() => await RunAsync(async () =>
    {
        if (ProjectPath is not { } projectPath || demo) return;
        autosave?.Cancel();
        await pendingSave;
        if (ViewModel.HasSpokenCompanions) await SaveAsync(lifetime.Token);
        MediaInfo? selectedMedia = null;
        var relinked = await ViewModel.RelinkAsync(App.Services.Projects, projectPath, async () =>
        {
            var picker = new Windows.Storage.Pickers.FileOpenPicker();
            WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(owner));
            foreach (var extension in new[] { ".mp4", ".mov", ".m4v", ".mkv", ".webm", ".avi" }) picker.FileTypeFilter.Add(extension);
            return (await picker.PickSingleFileAsync())?.Path;
        }, async selected => selectedMedia = await App.Services.Probe.ProbeAsync(selected, lifetime.Token), async () =>
        {
            var snapshot = ViewModel.Project;
            return await relinkBanner.ConfirmAsync(snapshot,
                () => !disposed && !ViewModel.IsLeaving && ViewModel.IsRelinking && ReferenceEquals(snapshot, ViewModel.Project),
                $"Original: {Path.GetFileName(snapshot.Media.Source.AbsolutePath)} · {EditorViewModel.Duration(snapshot.Media.Source.DurationSeconds)}\nSelected: {Path.GetFileName(selectedMedia?.Path)} · {EditorViewModel.Duration(selectedMedia?.DurationSeconds ?? 0)}",
                lifetime.Token);
        }, lifetime.Token);
        // Whatever the relink did, a change made while it waited is saved now (r24 D1).
        projectWrites = ViewModel.WritesAfterRelink(projectWrites, relinked);
        if (projectWrites.HasChanges) SaveRequested(this, EventArgs.Empty);
        if (!relinked) return;
        // Another file may have another content key: the lease moves with the project.
        cacheLease?.Hold(ViewModel.Project.Media.Source.ContentKey);
        MediaPath = ViewModel.Project.Media.Source.AbsolutePath;
        media = selectedMedia;
        mediaState = media?.Video is null ? EditorMediaState.AudioOnly : EditorMediaState.Ready;
        LocateMedia.Visibility = Visibility.Collapsed;
        if (preview is not null)
        {
            Unhook(preview);
            if (presenter is not null) await presenter.DisposeAsync();
            else await preview.DisposeAsync();
        }
        presenter = null;
        preview = null;
        await UpdatePreviewAsync();
        RequestWaveform();
        UpdateExport();
    }, "Locate video");
    private async Task UpdatePreviewAsync()
    {
        if (media is null || ViewModel.IsReadOnly || ViewModel.IsRelinking) return;
        var rebuild = false;
        await previewChanges.WaitAsync(lifetime.Token);
        try
        {
            rebuild = EditorViewModel.PreviewInstall.InstalledStale == await ViewModel.RunPreviewInstallLoopAsync(
                () => disposed || ViewModel.IsRelinking || lifetime.IsCancellationRequested,
                async capturedProject =>
                {
                    // The Before preview and a version's preview are temporary: built from the chat's preview project, not
                    // the editor's state (#114).
                    var temporary = agentChat?.UsesTemporaryPreview == true;
                    var comparing = agentChat?.ComparingBefore == true;
                    var previewAlternate = agentChat?.PreviewAlternateId;
                    Project render;
                    try { render = agentChat?.PreviewProject() ?? capturedProject; }
                    catch (Exception) when (temporary)
                    {
                        agentChat!.ClearTemporaryPreview();
                        agentChat.SetNotice(comparing ? "The earlier preview is no longer available." : "That version preview is no longer available.");
                        temporary = comparing = false; previewAlternate = null; render = capturedProject;
                    }
                    var state = temporary ? EditingEngine.FromProject(render) : ViewModel.State;
                    var snapshot = await SnapshotAsync(lifetime.Token, state, temporary ? render : ViewModel.ScopedProject(state));
                    return (temporary, comparing, previewAlternate, render, snapshot);
                },
                async (capturedProject, prepared) =>
                {
                    var (temporary, comparing, previewAlternate, render, snapshot) = prepared;
                    if (comparing != (agentChat?.ComparingBefore == true) || previewAlternate != agentChat?.PreviewAlternateId) return;
                    var clipChanged = previewClipId != render.Edits.ActiveClipId;
                    previewClipId = render.Edits.ActiveClipId;
                    previewDuration = snapshot.Timeline.Duration;
                    RefreshProposalBar();
                    previewStoryEnd = render.Edits.Clips.FirstOrDefault(clip => clip.Id == previewClipId)?.Parts is null ? null : new TimelinePieces(snapshot.Timeline).Pieces.LastOrDefault().Source.End;
                    if (clipChanged) previewStop = null;
                    previewProject = null;
                    previewSpeed = snapshot.Speed;
                    previewStage.Cleared();
                    if (preview is null)
                    {
                        preview = new PreviewEngine();
                        Hook(preview);
                        await preview.LoadAsync(snapshot, null, lifetime.Token);
                        presenter = new(PreviewImage, preview, PositionChanged,
                            PreviewFailed) { Display = PreviewDisplay() };
                        presenter.Attach(snapshot);
                        presenter.Start(); PreviewStandIn.Visibility = Visibility.Collapsed;
                    }
                    else { await preview.UpdateSnapshotAsync(snapshot, lifetime.Token); presenter?.Attach(snapshot); }
                    previewProject = render;
                    loadedSnapshot = snapshot;
                    CaptionDrag.IsHitTestVisible = !temporary;
                    CaptionDrag.Update(snapshot.Captions, preview.Position.EditedTime);
                    if (!temporary) Timeline.SetCaptionTrack(snapshot.Captions, snapshot.Timeline, capturedProject);
                    if (clipChanged && previewClipId is not null) await SourceTransportAsync(token => preview.SeekAsync(0, true, token));
                    previewStage.ClearRecordingRetry();
                },
                anyChangeIsStale: () => agentChat?.UsesTemporaryPreview == true);
        }
        catch (Exception exception)
        {
            if (preview is not null) Unhook(preview);
            if (presenter is not null) { await presenter.DisposeAsync(); presenter = null; }
            else if (preview is not null) await preview.DisposeAsync();
            preview = null;
            loadedSnapshot = null;
            if (!disposed) PreviewImage.Source = null;
            PreviewFailed(exception);
        }
        finally { UpdateRecordingPlayback(); previewChanges.Release(); }
        if (rebuild) SchedulePreviewRebuild();
    }
    // The bounded run installed a build that was already stale: build once more as its own operation, after preview work
    // such as Reload Preview that queued behind the lock this run just released.
    private void SchedulePreviewRebuild() =>
        DispatcherQueue.TryEnqueue(() => { if (!disposed) _ = RunAsync(UpdatePreviewAsync, "Preview"); });
    private Task SeekSourceAsync(double source)
    {
        ViewModel.CancelShowCutsSeek();
        return SeekSourceAsync(new TimelineSeek(source, null));
    }
    private async Task PrepareSeekAsync()
    {
        await StopRecordingAuditionAsync();
        // Every seek is a transport action, which ends an open correction first (design §4.2).
        await playback.EndCorrectionAsync(ViewModel);
    }
    private Task SeekSourceAsync(TimelineSeek seek) => ViewModel.RunTimelineSeekAsync(seek, PrepareSeekAsync, async () =>
    {
        previewStop = null;
        if (preview is null || ViewModel.IsReadOnly)
        {
            if (ViewModel.IsReadOnly) pendingStandIn = RenderUnavailableCaptionsAsync();
            return null;
        }
        double? completed = null;
        await SourceTransportAsync(async token => { completed = await SeekSourceCoreAsync(seek, token); });
        return completed;
    });
    private Task SeekSourceCoreAsync(double source, CancellationToken token, Func<IPreviewEngine, Task>? afterSeek = null) =>
        ViewModel.SeekPreviewAsync(source, null, () => preview, ct => SnapshotAsync(ct), () => RecordingPlaybackHold, token, afterSeek);

    private async Task<double?> SeekSourceCoreAsync(TimelineSeek seek, CancellationToken token)
    {
        var (source, edited, showCutsPosition) = seek;
        if (showCutsPosition is not null)
            return await ViewModel.SeekPreviewAsync(() => preview, _ =>
            {
                if (loadedSnapshot is not { } installed) return Task.FromResult<double?>(null);
                var story = new TimelineStory(ViewModel, installed.Plan, installed.Timeline);
                return Task.FromResult(ViewModel.ResolveShowCutsSeek(seek, story, previewProject));
            }, () => RecordingPlaybackHold, token);

        await ViewModel.SeekPreviewAsync(source, edited, () => preview, ct => SnapshotAsync(ct), () => RecordingPlaybackHold, token);
        return null;
    }
    private async Task RunAsync(Func<Task> action, string label)
    {
        try { await action(); }
        catch (OperationCanceledException) { }
        // A preview frame the compositor couldn't finish: the stage already carries its line (design §5.4.4 g).
        catch (Exception exception) when (PreviewFailureReasons.Of(exception) is not null) { }
        catch (Exception exception) { if (!disposed) ViewModel.Notice = UiError.Message(exception, label); }
    }
    private void FillersClicked(object sender, RoutedEventArgs args) => ViewModel.Apply(new EditOperation.CutFillers());
    private void TimelineClicked(object sender, RoutedEventArgs args)
    {
        if (CanToggleShellTimeline) ToggleShellTimeline();
        else noteScrubber?.Focus(FocusState.Programmatic);
    }
    private void HookClicked(object sender, RoutedEventArgs args) => _ = RunAsync(() => OpenShellJobAsync(ShellJob.Hook), "Hook");
    private void ShellAskClicked(object sender, RoutedEventArgs args) => _ = RunAsync(() => OpenShellJobAsync(ShellJob.Rewrite, ShellAsk.Text), "Rewrite");
    private void ShellAskKeyDown(object sender, KeyRoutedEventArgs args) => HandleShellAskKeyDown(sender, args);
    private void PausesClicked(object sender, RoutedEventArgs args) => ViewModel.Apply(new EditOperation.TightenPauses());
    private void RestoreClicked(object sender, RoutedEventArgs args) => ViewModel.Apply(new EditOperation.RestoreCuts());
    private void FixCutEdgesClicked(object sender, RoutedEventArgs args)
    {
        if (!ViewModel.Busy && !ViewModel.IsLeaving) ViewModel.FixCutEdges();
    }
    private void UndoClicked(object sender, RoutedEventArgs args) => ViewModel.Undo();
    private void ReloadPreviewClicked(object sender, RoutedEventArgs args) => _ = RunAsync(ReloadPreviewAsync, "Preview");
    private bool CanRedoWithChat => ViewModel.RedoReason is null && (agentChat?.CanRedoEffectUndo == true || ViewModel.CanRedo);
    private void RedoWithChat()
    {
        if (ViewModel.RedoReason is not null) return;
        if (agentChat?.CanRedoEffectUndo == true) agentChat.RedoEffectUndo();
        else ViewModel.Redo();
    }
    private void UpdateUndoRedo()
    {
        if (UndoCommand is not null)
        {
            var undoReason = ViewModel.UndoReason;
            UndoCommand.IsEnabled = ViewModel.CanUndo;
            ToolTipService.SetToolTip(UndoCommand, undoReason ?? "Undo (Ctrl+Z)");
            AutomationProperties.SetHelpText(UndoCommand, undoReason ?? "");
        }
        if (RedoCommand is not null)
        {
            var redoReason = ViewModel.RedoReason;
            RedoCommand.IsEnabled = CanRedoWithChat;
            ToolTipService.SetToolTip(RedoCommand, redoReason ?? "Redo (Ctrl+Y)");
            AutomationProperties.SetHelpText(RedoCommand, redoReason ?? "");
        }
    }
    private void RedoClicked(object sender, RoutedEventArgs args) => RedoWithChat();
    /// <summary>Make a clip, then select its pane row; the transcript keeps its selection (design §6.2).</summary>
    private void MakeClipAndReveal()
    {
        if (!ready || ViewModel.IsReadOnly || ViewModel.Busy || ViewModel.IsLeaving) return;
        if (ViewModel.MakeClip() is { } id) owner.RevealClip(id);
    }
    private void MakeClipClicked(object sender, RoutedEventArgs args) => MakeClipAndReveal();
    private void MakeItCommandClicked(object sender, RoutedEventArgs args) => OpenMakeItFromClipBar();
    private void ToneMenuOpening(object sender, object args) => FillToneMenu();
    private void SaveToneClicked(object sender, RoutedEventArgs args) => _ = SaveFieldAsToneAsync();
    private void SaveToneKeyDown(object sender, KeyRoutedEventArgs args) => SaveToneKey(args);
    private async void RewriteClicked(object sender, RoutedEventArgs args)
    {
        await RunAsync(() => OpenShellJobAsync(ShellJob.Rewrite, ShellAsk.Text), "Rewrite");
    }
    private void ShowRewriteRestoredByUndo(RewriteSession session)
    {
        rewriteOpenRevision++;
        if (App.Services.VoiceLabEnabled && session.Generation is null) ConfigureRewriteGeneration(session);
        ShowRewriteSession(session, session.Instruction);
    }

    private async Task OpenRewriteAsync(bool insertion, string? instruction = null, WholeClipIntent? wholeClipIntent = null, UnappliedRewriteNotice? savedNotice = null)
    {
        var restoreOnly = savedNotice is not null;
        if (insertion || ViewModel.IsStoryClip || ViewModel.RecordingVoiceReason(wholeScope: wholeClipIntent is not null) is not null ||
            ViewModel.IsReadOnly || ViewModel.Busy || ViewModel.IsLeaving || rightContent is null ||
!ViewModel.HasTranscript) return;
        if (wholeClipIntent is { } existingIntent && rewrite is { IsOpen: true } existing && rewritePanel is { } existingPanel &&
            existing.Scope.ClipId == ViewModel.Project.Edits.ActiveClipId && existing.GenerationIsCurrent && rightContent.RevealRewrite(existingPanel))
        { SetViewerVisible(true); existingPanel.FocusWholeClip(existingIntent); return; }
        if (AskBeforeReplacingRewrite(() => OpenRewriteAsync(insertion, instruction, wholeClipIntent, savedNotice))) return;
        RetireRewrite();
        if (savedNotice is not null && ViewModel.TryReopenDeferredWholeClip(savedNotice)) return;
        var opening = ++rewriteOpenRevision;
        ViewModel.CaptionDrag.Cancel();
        var project = ViewModel.Project;
        var after = insertion ? Transcript.InsertionAfterIndex : (int?)null;
        var passage = new RewriteOpening(ViewModel, after);
        var envelope = !demo && media is not null ? await App.Services.Waveform.GetEnvelopeAsync(media, project.Media.Source.ContentKey, lifetime.Token) : null;
#if DEBUG
        if (envelope is null && Environment.GetEnvironmentVariable("VOXCLIP_DEBUG_REWRITE_TAKES")?.StartsWith("fixtures:", StringComparison.Ordinal) == true)
            envelope = new(project.Media.Source.Audio?.SampleRate ?? 48_000, 0.01,
                Enumerable.Repeat(0.01f, checked((int)Math.Floor(project.Media.Source.DurationSeconds / 0.01))).ToArray());
#endif
        bool CurrentOpening() => opening == rewriteOpenRevision && passage.IsCurrent && !disposed &&
            !ViewModel.IsLeaving && !ViewModel.IsReadOnly && !ViewModel.Busy;
        if (!CurrentOpening()) return;
        var entry = (await ProviderCatalog.ReadAsync(lifetime.Token)).FirstOrDefault(item => item.WireId == App.Services.Get("llm.connector", ""));
        if (!CurrentOpening()) return;
        var selectedConnector = entry is null ? null : App.Services.Connector(entry.Id);
        var connector = entry is null ? null : new RewriteConnector(selectedConnector!,
            App.Services.Get("llm.model." + entry.WireId, entry.DefaultModel), entry.ShortName,
            entry.Cloud ? "apiKey" : entry.Cli ? "cli" : "local", entry.Id == VoxClip.Core.Services.LLM.ConnectorId.ClaudeCode ? "Claude plan" : "ChatGPT plan");
        var connectorWireId = App.Services.Get("llm.connector", "");
        if (!CurrentOpening()) return;
        var session = new RewriteSession(ViewModel, passage.First, passage.Last, envelope, connector, passage.InsertionAfter,
            prices: VoiceLabPrices.Load(),
            connectorIsCurrent: () => App.Services.Get("llm.connector", "") == connectorWireId &&
                (entry is null || App.Services.Get("llm.model." + entry.WireId, entry.DefaultModel) == connector?.Model),
            scope: ViewModel.HasSelection && wholeClipIntent is null ? null : project.Edits.ActiveClipId is { } scopeClip ? RewriteScope.Clip(scopeClip) : RewriteScope.FullTake);
        var restored = !demo && session.ConfigureSavedProposal(Path.Combine(App.Services.Data.Root, "VoiceLab"));
        if (restoreOnly && !restored)
        {
            session.Dispose();
            Transcript.Announce("Couldn't bring back the saved rewrite.");
            return;
        }
        if (entry is not null && (!restored || entry.Cli)) await ProviderCatalog.ProbeAsync(entry, selectedConnector!, lifetime.Token);
        if (!CurrentOpening() || !session.IsOpen) { session.Dispose(); return; }
        rewrite = session;
        if (App.Services.VoiceLabEnabled) ConfigureRewriteGeneration(session);
        var prompt = restored && (string.IsNullOrWhiteSpace(instruction) || instruction == ViewModel.RewriteStripItems.FirstOrDefault()?.Instruction)
            ? session.Instruction : instruction ?? "";
        ShowRewriteSession(session, prompt);
        if (!restoreOnly) await session.SetInstructionAsync(prompt);
        if (wholeClipIntent is { } intent && ReferenceEquals(rewrite, session)) rewritePanel?.FocusWholeClip(intent);
    }
    /// <summary>Another Rewrite would replace the open one while it holds paid takes not used or discarded yet (Mac
    /// <c>askBeforeReplacing</c>, design.md R2 "Closing Rewrite"): nothing is retired unasked. The open one's panel comes forward and
    /// asks "Start a new Rewrite and discard 3 paid takes?" with Keep Working, the default, and Discard and Rewrite, which disposes the
    /// takes and runs <paramref name="replay"/> (the press again). When the panel can't come forward, the editor's notice says how to
    /// go on. True when it asked or refused, so nothing opens now.</summary>
    private bool AskBeforeReplacingRewrite(Func<Task> replay)
    {
        if (rewrite is not { IsOpen: true, HoldsPaidWork: true } open) return false;
        if (rightContent is not null && rewritePanel is { } panel && ReferenceEquals(panel.Session, open))
        {
            SetViewerVisible(true);
            if (rightContent.RevealRewrite(panel))
            {
                SizeStage();
                panel.AskBeforeReplacing(() => RunAsync(replay, "Rewrite"));
                return true;
            }
        }
        EditorNotice.Severity = InfoBarSeverity.Warning;
        // The job that keeps the column is named, so the way to Rewrite is clear: finish or close it first.
        ViewModel.Notice = RewriteSession.ReplaceHeldNotice(rightContent?.HeldJobLabel);
        return true;
    }
    /// <summary>Shows <paramref name="rewrite"/> in the Rewrite panel: a new one, or Make it postable's with paid takes.</summary>
    private void ShowRewriteSession(RewriteSession rewrite, string? instruction)
    {
        if (rightContent is null) return;
        if (!ReferenceEquals(this.rewrite, rewrite)) { RetireRewrite(); this.rewrite = rewrite; }
        // Why a step failed goes to the App's log by type and case only (Mac logFailure, `stage=use`).
        rewrite.Log ??= App.Services.Log;
        AttachRewriteProposal(rewrite);
        var panel = new RewritePanel(rewrite, () => Transcript.CorrectionOpen, owner);
        rewritePanel = panel;
        if (instruction is not null && panel.FocusTarget is TextBox field) field.Text = instruction;
        panel.Closed += (_, _) =>
        {
            var insidePanel = InputState.DescendsFrom(FocusManager.GetFocusedElement(XamlRoot) as DependencyObject, panel);
            if (FocusCycle.RestoreRewriteFocus(insidePanel, panel.ReturnFocusOnClose, disposed)) FocusTranscript();
            rightContent.CloseRewrite();
            SizeStage();
        };
        SetViewerVisible(true);
        rightContent.ShowRewrite(panel);
        SizeStage();
    }
    private static async Task RediscoverRewriteAsync(RewriteSession session, IReadOnlyList<RewriteGeneration> windows)
    {
        await session.GenerationCleanup;
        if (session.IsOpen && session.GenerationWindows.SequenceEqual(windows)) await session.DiscoverWindowsAsync();
    }
    private void ConfigureRewriteGeneration(RewriteSession session)
    {
        session.ConfigureRateCalibrations(App.Services.RateCalibrations);
        // A matching voice per video (§6.13): inert behind the closed parity gate, where Voice Lab offers none.
        if (!demo)
        {
            session.ConfigureVideoVoice(App.Services.VoiceLab, () => media?.Path);
            App.Services.VoiceLab.PendingTakeVoices = () => rewrite?.PendingTakeVoices ?? new HashSet<string>(StringComparer.Ordinal);
        }
        session.ConfigureGenerationFactory(index => CreateRewriteGeneration(session, index));
        ConfigureRewriteMicrophone(session);
        if (!session.HasChatOffer) ConfigureWholeClip(session);
    }
    /// <summary>Say it myself (design.md §6.3.8): the WASAPI microphone, a lead-in through headphones or a count-in, and on-device
    /// recognition from the installed Whisper models. Its takes are written to the project's Voice Lab folders; nothing is sent.</summary>
    private void ConfigureRewriteMicrophone(RewriteSession session)
    {
        Task OnUi(Action action)
        {
            if (DispatcherQueue.HasThreadAccess) { action(); return Task.CompletedTask; }
            return DispatcherQueue.TryEnqueue(() => action()) ? Task.CompletedTask : Task.FromCanceled(new CancellationToken(true));
        }
        var data = App.Services.Data;
        var transcriber = App.Services.TakeTranscriber;
        var microphone = new RewritePhraseMicrophone(new RecorderMicrophone(new VoxClip.Media.Audio.VoiceMicrophoneRecorder(App.Services.Log)),
            new CueSpeaker(), transcriber,
            () => VoxClip.Media.Audio.PhraseCueOutput.HasMicrophone() ? PhraseMicrophoneAccess.Allowed : PhraseMicrophoneAccess.NoMicrophone,
            VoxClip.Media.Audio.PhraseCueOutput.DefaultOutputIsHeadphones, OnUi);
        session.ConfigureMicrophone(microphone, new(session.Project.Id, Path.Combine(data.Root, "VoiceLab"), Path.Combine(data.Root, "VoiceLabScratch")));
    }
    private Task OnUi(Action action)
    {
        if (DispatcherQueue.HasThreadAccess) { action(); return Task.CompletedTask; }
        var completion = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!DispatcherQueue.TryEnqueue(() =>
        {
            try { action(); completion.SetResult(); }
            catch (Exception error) { completion.SetException(error); }
        })) completion.SetException(new OperationCanceledException());
        return completion.Task;
    }
    private sealed class CueSpeaker : IPhraseCuePlayer
    {
        public Task PlayAsync(float[] samples, int sampleRate, CancellationToken ct) => VoxClip.Media.Audio.PhraseCueOutput.PlayAsync(samples, sampleRate, ct);
    }
    private RewriteGeneration CreateRewriteGeneration(RewriteSession session, int windowIndex)
    {
        var region = ElevenLabsRegions.FromSettings(App.Services.Settings, App.Services.Log);
        rewriteGenerationRegion = region;
        var consenting = false;
        bool Current() => session.GenerationIsCurrent && App.Services.VoiceLabEnabled &&
            ElevenLabsRegions.FromSettings(App.Services.Settings, App.Services.Log) == region;
        var backend = VoiceTakeService.OpenBackend(App.Services.Data, App.Services.Keys, App.Services.Log,
            VoiceLabPrices.Load(), region, session.Project.Id, Current, OnUi, App.Services.LocalTiming);
        backend.Runner.PaidAudioSaved = (request, record, usd) => OnUi(() => session.PaidTakeSaved(request, record, usd));
        if (session.HasChatOffer)
        {
            backend.Runner.CanStartPaidRun = () => session.ChatOfferApproved;
            backend.Runner.PurchaseAccepted = (request, amount) => OnUi(() => session.RecordChatVoiceCharge(request, amount));
            backend.Runner.PurchaseAssetSaved = asset => OnUi(() => session.RecordChatVoiceAsset(asset));
        }
        else if (session.PostablePurchaseSaved is not null)
        {
            backend.Runner.PurchaseAccepted = (_, amount) => OnUi(() => session.PostablePurchaseSaved?.Invoke(null, amount));
            backend.Runner.PurchaseAssetSaved = asset => OnUi(() => session.PostablePurchaseSaved?.Invoke(asset, 0));
        }
        IVoiceLabTakeRunner runner = backend.Runner;
        Func<CancellationToken, Task<RewriteGenerationChoices>> discover = ct => backend.DiscoverAsync(session.Project.Transcript?.Language ?? "en", ct);
        var readSource = RewriteSourceRequest.Reader(() => media?.Path ?? "", VoiceLabSourceAudio.RewriteSourceAsync);
        Func<Guid, VoiceLabTakeScratch?> scratch = backend.Runner.Scratch;
        Func<Guid, Task> reject = backend.Runner.RejectAsync;
        async Task<(VoiceLabPublishedTake Take, VoiceConsentRecord Consent)> Publish(Guid id, DateTimeOffset date, CancellationToken ct)
        {
            var (published, record) = await backend.Runner.PublishForAcceptanceAsync(id, date, ct);
            return (new(published.Assets, published.Audio, published.OutDuration, published.Words, published.Chunks), record);
        }
        Func<Guid, DateTimeOffset, CancellationToken, Task<(VoiceLabPublishedTake Take, VoiceConsentRecord Consent)>> publish = Publish;
        Action releaseRunner = backend.Dispose;
        var watchKeys = true;
#if DEBUG
        var fixtures = Environment.GetEnvironmentVariable("VOXCLIP_DEBUG_REWRITE_TAKES");
        var fake = fixtures?.StartsWith("fixtures:", StringComparison.Ordinal) == true
            ? new DebugRewriteTakeRunner(fixtures[9..], storage: new(session.Project.Id, Path.Combine(App.Services.Data.Root, "VoiceLab"),
                Path.Combine(App.Services.Data.Root, "VoiceLabScratch"))) : null;
        if (fake is not null) fake.State = Environment.GetEnvironmentVariable("VOXCLIP_DEBUG_REWRITE_STATE") ?? "ready";
        if (fake is not null)
        {
            runner = fake; discover = fake.DiscoverAsync;
            readSource = (request, _) => Task.FromResult(RewriteSourceFixture.Silent(request));
            scratch = fake.Scratch; reject = fake.RejectAsync; publish = fake.PublishAsync;
            releaseRunner = () => { backend.Dispose(); fake.Dispose(); };
            watchKeys = false;
        }
#endif
        async Task<bool> Consent(CancellationToken ct)
        {
            if (App.Services.Get("voiceLab.providerConsent.elevenlabs", false)) return true;
            consenting = true;
            try
            {
                if (session.VoiceConsent is not { } authorize || !await authorize(ct) || !Current()) return false;
                await App.Services.SetAsync("voiceLab.providerConsent.elevenlabs", true, ct);
                return Current();
            }
            finally { consenting = false; }
        }
        RewriteGeneration? generation = null;
        FileSystemWatcher? keyChanges = null;
        void ConsentRecordsChanged(object? sender, EventArgs args)
        {
            if (generation is { IsRequestingConsent: false } && session.IsOpen) _ = generation.DiscoveryInputsChangedAsync();
        }
        void KeyChanged(object? sender, FileSystemEventArgs args)
        {
            _ = OnUi(() =>
            {
                if (session.IsOpen && session.GenerationWindows.Contains(generation!)) _ = generation!.DiscoveryInputsChangedAsync();
            });
        }
        void OutputChanged(object sender, Windows.Media.Devices.DefaultAudioRenderDeviceChangedEventArgs args)
        {
            _ = OnUi(() =>
            {
                if (session.IsOpen && session.GenerationWindows.Contains(generation!)) _ = generation!.RefreshOutputAsync();
            });
        }
        generation = new RewriteGeneration(runner,
            discover,
            (voice, model, seed, ct) => session.GenerationInputAsync(voice, model, seed,
                App.Services.Get("voiceLab.providerConsent.elevenlabs", false), readSource, ct, windowIndex),
            Consent, async ct =>
            {
                decimal? cap = null;
                await OnUi(() => { ct.ThrowIfCancellationRequested(); cap = App.Services.Settings.GetVoiceLabMonthlyCap("elevenlabs"); });
                return cap;
            }, () => Current() && !consenting, OnUi, () =>
            {
                App.Services.VoiceLab.Changed -= ConsentRecordsChanged;
                Windows.Media.Devices.MediaDevice.DefaultAudioRenderDeviceChanged -= OutputChanged;
                keyChanges?.Dispose();
                releaseRunner();
            });
        App.Services.VoiceLab.Changed += ConsentRecordsChanged;
        generation.ConfigureTransport(transportCoordinator);
        generation.PhraseNumber = windowIndex + 1;
        generation.PreferredVoice = () => App.Services.Settings.GetString(VoxClip.Core.Domain.VoiceLab.VoiceRebuild.RewriteVoiceKey);
        generation.ConfigureSpendObserver(() => WorkflowSpendCache.RefreshAsync(App.Services.Data));
        var audition = new VoxClip.Media.Audio.VoiceLabAudition(ct => RewriteGeneration.PausePreviewAsync(preview, ct));
        _ = generation.ConfigureTakesAsync(new(audition, scratch, reject, publish, backend.PaidAudioAsync));
        Windows.Media.Devices.MediaDevice.DefaultAudioRenderDeviceChanged += OutputChanged;
        if (watchKeys && Directory.Exists(App.Services.Data.Root))
        {
            keyChanges = new(App.Services.Data.Root, "elevenlabs-api-key.bin")
            {
                IncludeSubdirectories = true,
                NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite | NotifyFilters.CreationTime
            };
            keyChanges.Changed += KeyChanged; keyChanges.Created += KeyChanged;
            keyChanges.Deleted += KeyChanged; keyChanges.Renamed += KeyChanged;
            keyChanges.EnableRaisingEvents = true;
        }
        return generation;
    }
    private void CutSelectionClicked(object sender, RoutedEventArgs args) => ViewModel.CutSelection();
    private void RestoreSelectionClicked(object sender, RoutedEventArgs args) => ViewModel.CutSelection(true);
    private void CorrectClicked(object sender, RoutedEventArgs args)
    {
        RevealTranscript();
        Transcript.BeginCorrection();
    }
    private async void PreviewCutClicked(object sender, RoutedEventArgs args) => await RunAsync(PreviewCutAsync, "Preview");
    private async void PlayFromHereClicked(object sender, RoutedEventArgs args) => await RunAsync(PlayFromHereAsync, "Preview");
    private async Task PlayFromHereAsync()
    {
        await playback.EndCorrectionAsync(ViewModel);
        if (preview is null || ViewModel.IsReadOnly || ViewModel.Busy || RecordingPlaybackHold is not null) return;
        previewStop = null;
        if (ViewModel.HasSelection) ViewModel.SourceTime = ViewModel.Words[ViewModel.SelectionStart].Start;
        await SourceTransportAsync(token => SeekSourceCoreAsync(ViewModel.SourceTime, token, afterSeek: engine => engine.PlayAsync(token)));
    }
    /// <summary>The sidebar's "New clip from selection" action.</summary>
    internal void MakeClipFromPane() => MakeClipAndReveal();
    /// <summary>Open Find clips from the pane action, its callout or the menu.</summary>
    internal void ShowFindClips(FrameworkElement? anchor) =>
        _ = RunAsync(() => OpenShellJobAsync(ShellJob.FindClips, anchor: anchor), "Find clips");
    internal FrameworkElement ClipStripRegion => ClipStripHost;
    /// <summary>The F6 regions after Projects: command bar, Chat, viewer, active Stage panel, clip strip and timeline.</summary>
    internal IEnumerable<(FrameworkElement[] Areas, Func<Control?> Target)> FocusRegions()
    {
        foreach (var region in FocusCycle.Regions(PreviewPane.Visibility == Visibility.Visible, workspaceVariant).Skip(1))
        {
            switch (region)
            {
                case EditorFocusRegion.Tabs: yield return ([Tabs], () => Tabs.SelectedItem as Control); break;
                case EditorFocusRegion.CommandBar: yield return ([ClipBarHost], () => FocusManager.FindFirstFocusableElement(Commands) as Control ?? ExportButton); break;
                case EditorFocusRegion.Chat: yield return ([ChatHost], () => chatView?.WorkspaceFocusTarget); break;
                case EditorFocusRegion.Canvas: yield return ([CanvasTabs], () => SelectedCanvasButton); break;
                case EditorFocusRegion.Viewer: yield return ([ViewerSplitter, PreviewPane, FrameRow], () => PreviewPlay); break;
                case EditorFocusRegion.Stage: yield return ([TranscriptPane, CaptionsHost], () => TranscriptPane.Visibility == Visibility.Visible ? Transcript : rightContent?.FocusTarget); break;
                case EditorFocusRegion.ClipStrip: yield return ([ClipStripHost], () => owner?.ClipStripFocusTarget); break;
                case EditorFocusRegion.Timeline: yield return ([Timeline], () => Timeline.FocusTarget); break;
            }
        }
    }
    private void RevealTranscript()
    {
        if (workspaceVariant.TimelineInCanvas()) SelectCanvasTab(WorkspaceCanvasTab.Transcript);
        else rightContent?.Select(RightColumnTabs.Transcript);
    }
    internal void FocusTranscript() { RevealTranscript(); Transcript.Focus(FocusState.Programmatic); }
    /// <summary>Say the editor's notice again, for a refused leave seen from Home.</summary>
    internal void AnnounceNotice() { if (ViewModel.Notice.Length > 0) Transcript.Announce(ViewModel.Notice); }
    /// <summary>Find clips needs a transcript; the pane actions carry the same reason (design §7.1).</summary>
    private void UpdateFindClips()
    {
        UpdateRewriteCommand();
        agentChat?.Refresh();
    }
    /// <summary>Home pauses playback and keeps this page alive; design §2.</summary>
    internal void PausePlayback() => _ = RunAsync(async () =>
    {
        await playback.EndCorrectionAsync(ViewModel);
        await SourceTransportAsync(async token => { if (preview?.Position.IsPlaying == true) await preview.PauseAsync(token); });
    }, "Preview");
    /// <summary>A sidebar row sets the scope through the existing setActiveClip step; a clip also selects its first word unless
    /// the transcript keeps its selection, as after making a clip.</summary>
    internal void SelectScope(string? clipId, bool keepSelection = false)
    {
        ViewModel.SetScope(clipId);
        if (!keepSelection && clipId is not null && ViewModel.State?.ActiveClipId == clipId && ViewModel.Clips.FirstOrDefault(clip => clip.Id == clipId) is { } row)
        {
            ViewModel.Select(ViewModel.Index(row.Clip.PlayParts[0].StartWordId));
            Transcript.RevealWord(ViewModel.SelectionStart);
        }
    }
    private async void PlayClicked(object sender, RoutedEventArgs args) => await RunAsync(TogglePlaybackAsync, "Preview");
    private async void BackClicked(object sender, RoutedEventArgs args) => await RunAsync(() => SeekSourceAsync(Math.Max(0, ViewModel.SourceTime - 3)), "Preview");
    private async void ForwardClicked(object sender, RoutedEventArgs args) =>
        await RunAsync(() => SeekSourceAsync(ViewModel.SourceTime + 3), "Preview");
    private async Task TogglePlaybackAsync()
    {
        previewStop = null;
        if (auditioningRecording) { await StopRecordingAuditionAsync(); return; }
        var pause = await playback.PausesAsync(ViewModel, () => preview?.Position.IsPlaying == true);
        await SourceTransportAsync(async token =>
        {
            if (preview is null || ViewModel.IsReadOnly || RecordingPlaybackHold is not null) return;
            if (pause) await preview.PauseAsync(token); else await preview.PlayAsync(token);
        });
    }
    private async Task PreviewCutAsync()
    {
        if (RecordingPlaybackHold is not null) return;
        await playback.EndCorrectionAsync(ViewModel);
        if (preview is null || RecordingPlaybackHold is not null || ViewModel.PreviewCutRange() is not { } range) return;
        await SourceTransportAsync(token => SeekSourceCoreAsync(range.Start, token, afterSeek: engine =>
        {
            previewStop = (range.End, false);
            return engine.PlayAsync(token);
        }));
    }
    /// <summary>The timeline edit bar's Play range: from In, stopping at Out (issue #41), both on the edited clock of the one render
    /// timeline it seeks on, so reordered story parts never run past Out. Space playback is unchanged.</summary>
    private async Task PlayTimelineRangeAsync(TimeRange range)
    {
        await playback.EndCorrectionAsync(ViewModel);
        if (preview is null || ViewModel.IsReadOnly || RecordingPlaybackHold is not null) return;
        await SourceTransportAsync(async token =>
        {
            (double Start, double Stop)? playbackRange = null;
            await ViewModel.SeekPreviewAsync(() => preview, async ct =>
            {
                var snapshot = await SnapshotAsync(ct);
                playbackRange = EditorViewModel.TimelineRangePlayback(snapshot.Timeline, range);
                return playbackRange?.Start;
            }, () => RecordingPlaybackHold, token, engine =>
            {
                if (playbackRange is not { } play) return Task.CompletedTask;
                previewStop = (play.Stop, true);
                return engine.PlayAsync(token);
            });
        });
    }
    private void DisplayChanged(object sender, RoutedEventArgs args)
    {
        Transcript.SetDisplay(ShowCuts.IsChecked == true, ShowPauses.IsChecked == true);
        timelineShowCuts?.Invoke(ShowCuts.IsChecked == true);
    }
    private void FindClicked(object sender, RoutedEventArgs args) { RevealTranscript(); FindBar.Visibility = Visibility.Visible; SearchText.Focus(FocusState.Programmatic); }
    private void CloseFindClicked(object sender, RoutedEventArgs args) { FindBar.Visibility = Visibility.Collapsed; Transcript.Focus(FocusState.Programmatic); }
    private IReadOnlyList<string> Matches() => string.IsNullOrWhiteSpace(SearchText.Text) ? [] : ViewModel.Words.Where(word => ViewModel.DisplayText(word).Contains(SearchText.Text, StringComparison.OrdinalIgnoreCase)).Select(word => word.Id).ToArray();
    private void SearchChanged(object sender, TextChangedEventArgs args) { if (ready) CutMatches.Content = $"Cut all {Matches().Count}"; }
    private void CutMatchesClicked(object sender, RoutedEventArgs args) => ViewModel.Apply(new EditOperation.SetWordCuts(Matches(), true));
    private async void SaveAsClicked(object sender, RoutedEventArgs args) => await SaveAsAsync();

    private Task SaveAsAsync() => RunAsync(async () =>
    {
        if (demo) { ViewModel.Notice = "Demo fixtures are read-only. Open a real project to save changes."; return; }
        var picker = new Windows.Storage.Pickers.FileSavePicker { SuggestedFileName = ViewModel.Title };
        picker.FileTypeChoices.Add("VoxClip project", [".voxclip"]);
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(owner));
        var file = await picker.PickSaveFileAsync();
        if (file is not null && !ViewModel.IsLeaving)
        {
            ViewModel.CaptionDrag.Cancel();
            autosave?.Cancel(); await pendingSave;
            await saves.WaitAsync(lifetime.Token);
            try
            {
                if (ViewModel.IsLeaving) return;
                var previous = ProjectPath;
                var snapshot = ViewModel.Project;
                await App.Services.Projects.SaveAsync(snapshot, file.Path, lifetime.Token);
                ViewModel.MarkSaved(snapshot);
                owner.SetProjectPath(file.Path);
                if (previous is not null && !previous.Equals(file.Path, StringComparison.OrdinalIgnoreCase) && Path.GetDirectoryName(previous)?.TrimEnd(Path.DirectorySeparatorChar).Equals(App.Services.Data.Autosave.TrimEnd(Path.DirectorySeparatorChar), StringComparison.OrdinalIgnoreCase) == true) File.Delete(previous);
            }
            finally { saves.Release(); }
        }
    }, "Save project");
    private void ShowProjectClicked(object sender, RoutedEventArgs args) { if (ProjectPath is { } path) ShareHelpers.Reveal(path); }
    /// <summary>Export video… for Full take; Export clip… opens Export with only the active clip chosen (design §2 step 7).</summary>
    private async void ExportClicked(object sender, RoutedEventArgs args) => await OpenExportTargetAsync(ViewModel.State?.ActiveClipId, startPending: true);
    /// <summary>A kept clip row's "Export clip…": Export opens with only that clip chosen (design §6.2).</summary>
    internal Task ExportClipAsync(string clipId) => OpenExportTargetAsync(clipId);
    internal Task RetryExportAsync(string? clipId) => OpenExportTargetAsync(clipId);
    private Task ExportAsync(string? clipId, bool startPending = false) => RunAsync(async () =>
    {
        // Ctrl+E and the row's Export clip… stop where the button is disabled, and say why. A row's clip need not be the
        // active one, so the reason is also shown unless a notice (the missing file's name, say) is already showing.
        if (!CanOpenExport(clipId))
        {
            var reason = ViewModel.PendingExportPublishReason ?? ViewModel.ExportBlocked(demo, MediaPath is null || media is null, clipId) ?? "Finish the current task first.";
            if (ViewModel.Notice.Length == 0) ViewModel.Notice = reason;
            Transcript.Announce(reason);
            return;
        }
        await new ExportDialog(owner, ViewModel, demo, (project, state, ct) => SnapshotAsync(ct, state, project), clipId, startPending,
            () => MediaPath is null && ViewModel.IsReadOnly, LocateExportMedia, () => media?.Path) { XamlRoot = XamlRoot }.ShowAsync();
    }, "Export");
    internal async Task PromptTranscriptionAsync() => await RunAsync(async () =>
    {
        if (ViewModel.IsLeaving) return;
        var preview = ViewModel.HasTranscript ? null : ViewModel.ImportPreviewFor(ViewModel.Project);
        await new TranscriptionDialog(owner, ViewModel, importPreview: preview) { XamlRoot = XamlRoot }.ShowAsync();
    }, "Transcription");
    private async void TranscribeClicked(object sender, RoutedEventArgs args) => await PromptTranscriptionAsync();
    private void KeepSpokenRetakesClicked(object sender, RoutedEventArgs args) => ViewModel.KeepSpokenRetakes();
    private void UndoSpokenRetakesClicked(object sender, RoutedEventArgs args) => ViewModel.UndoSpokenRetakes();
    private async void TranscribeAgainClicked(object sender, RoutedEventArgs args)
    {
        await PromptTranscriptionAsync();
    }
    private async void ShortcutsClicked(object sender, RoutedEventArgs args) => await owner.ShowKeyboardHelpAsync();
    private void AspectChanged(object sender, SelectionChangedEventArgs args)
    {
        if (!ready || Aspect.SelectedIndex < 0) return;
        ViewModel.SetExport(ViewModel.Project.Export with { Aspect = EditorLayout.Frames[Aspect.SelectedIndex] });
        SizeStage();
    }
    /// <summary>The editor's accelerator actions by gesture, so the window can hand it the ones that act from the pane.</summary>
    private readonly Dictionary<string, Action> shortcuts = new(StringComparer.Ordinal);
    /// <summary>A shortcut pressed while focus is in the sidebar pane (design §11.1). MainWindow forwards only
    /// ShortcutPolicy.PaneGestures, and runs the same action as the editor's own accelerator.</summary>
    internal bool InvokeFromPane(string gesture)
    {
        if (!ready || !IsEnabled || !ShortcutPolicy.PaneForwards(gesture) || !shortcuts.TryGetValue(gesture, out var action)) return false;
        if (ShortcutPolicy.ProposalGesture(gesture) && agentChat?.ReviewChanges.Length is not > 0) return false;
        action();
        return true;
    }
    private bool TimelineHasFocus => InputState.DescendsFrom(FocusManager.GetFocusedElement(XamlRoot) as DependencyObject, TimelineHost);

    private void InstallAccelerators()
    {
        var leaveNotes = new KeyboardAccelerator { Key = VirtualKey.Escape, ScopeOwner = EditorRoot };
        leaveNotes.Invoked += (_, args) =>
        {
            if (ViewModel.NotesMode is null) return;
            CloseRecordingNotes(); args.Handled = true;
        };
        EditorRoot.KeyboardAccelerators.Add(leaveNotes);
        shortcuts[ShortcutPolicy.ChatFocusGesture] = FocusChatFromShortcut;
        shortcuts[ShortcutPolicy.ChatModeGesture] = () => RevealChat(mode: true);
        shortcuts[ShortcutPolicy.ChatToggleGesture] = () => ShowChatColumn(!ChatOn);
        void Add(VirtualKey key, VirtualKeyModifiers modifiers, Action action)
        {
            var accelerator = new KeyboardAccelerator { Key = key, Modifiers = modifiers, ScopeOwner = EditorRoot };
            var gesture = ShortcutPolicy.Gesture(key.ToString(), modifiers.HasFlag(VirtualKeyModifiers.Control),
                modifiers.HasFlag(VirtualKeyModifiers.Shift), modifiers.HasFlag(VirtualKeyModifiers.Menu));
            accelerator.Invoked += (_, args) =>
            {
                if (ViewModel.NotesMode is not null) return;
                var textFocus = InputState.IsTextFocus(FocusManager.GetFocusedElement(XamlRoot));
                if (gesture == ShortcutPolicy.RecordingVersionsGesture)
                {
                    if (ShortcutPolicy.OpensRecordingVersions(key.ToString(), InputState.Down(VirtualKey.Control),
                            InputState.Down(VirtualKey.Shift), InputState.Down(VirtualKey.Menu), textFocus, Transcript.CorrectionOpen))
                        args.Handled = Transcript.ShowOtherRecordingVersions(TimelineHasFocus);
                    return;
                }
                if (ShortcutPolicy.ProposalGesture(gesture) && agentChat?.ReviewChanges.Length is not > 0) return;
                var unboundAlt = InputState.Down(VirtualKey.Menu) && !ShortcutPolicy.RecordingGestures.Contains(gesture) && !ShortcutPolicy.ProposalGesture(gesture);
                if (!ShortcutPolicy.EditorMayHandle(textFocus, Transcript.CorrectionOpen, InputState.Down(VirtualKey.Control), unboundAlt, true)) return;
                action(); args.Handled = true;
            };
            EditorRoot.KeyboardAccelerators.Add(accelerator);
            shortcuts[gesture] = action;
        }
        Add(VirtualKey.J, VirtualKeyModifiers.Menu, () => agentChat?.StepReview(-1));
        Add(VirtualKey.K, VirtualKeyModifiers.Menu, () => agentChat?.StepReview(1));
        Add(VirtualKey.Z, VirtualKeyModifiers.Control, ViewModel.Undo);
        Add(VirtualKey.Y, VirtualKeyModifiers.Control, RedoWithChat);
        Add(VirtualKey.Y, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, () => Transcript.ShowOtherRecordingVersions(TimelineHasFocus));
        Add(VirtualKey.Z, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, RedoWithChat);
        // Ctrl+R on a word selection with an empty field rewrites it in the default tone at once (design §6.3.1).
        Add(VirtualKey.R, VirtualKeyModifiers.Control, () =>
        {
            if (ViewModel.RewriteShortcutItem(ShellAsk.Text) is { } tone) ViewModel.RewriteSelectionAs(tone);
            else _ = RunAsync(() => OpenShellJobAsync(ShellJob.Rewrite, ShellAsk.Text), "Rewrite");
        });
        Add(VirtualKey.U, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, () => ViewModel.Apply(new EditOperation.CutFillers()));
        Add(VirtualKey.P, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, () => ViewModel.Apply(new EditOperation.TightenPauses()));
        Add(VirtualKey.T, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, TightenScope);
        Add(VirtualKey.R, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, () => ViewModel.Apply(new EditOperation.RestoreCuts()));
        Add(VirtualKey.E, VirtualKeyModifiers.Control, () => ExportClicked(this, new()));
        Add(VirtualKey.F, VirtualKeyModifiers.Control, () => FindClicked(this, new()));
        Add(VirtualKey.A, VirtualKeyModifiers.Control, () => { ViewModel.Select(0); ViewModel.Select(ViewModel.Words.Count - 1, true); Transcript.SelectionMovedByKeyboard(reveal: false); });
        Add(VirtualKey.C, VirtualKeyModifiers.Control, () => ShareHelpers.Copy(ViewModel.SelectionText));
        Add(VirtualKey.H, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, () => { ShowCuts.IsChecked = ShowCuts.IsChecked != true; DisplayChanged(this, new()); });
        Add((VirtualKey)187, VirtualKeyModifiers.Control, () => ZoomFocusedEditor(1));
        Add((VirtualKey)189, VirtualKeyModifiers.Control, () => ZoomFocusedEditor(-1));
        Add(VirtualKey.Number0, VirtualKeyModifiers.Control, () => Transcript.Zoom(0, true));
        for (var number = 0; number <= 6; number++)
        {
            var recording = number;
            Add((VirtualKey)((int)VirtualKey.Number0 + number), VirtualKeyModifiers.Control | VirtualKeyModifiers.Menu,
                () => { if (ViewModel.ChooseRecordingShortcut(recording)) RevealRecordingStart(); });
        }
        Add(VirtualKey.Left, VirtualKeyModifiers.Control, () => { ViewModel.MoveSentence(-1); Transcript.SelectionMovedByKeyboard(); _ = RunAsync(() => SeekSourceAsync(ViewModel.SourceTime), "Preview"); });
        Add(VirtualKey.Right, VirtualKeyModifiers.Control, () => { ViewModel.MoveSentence(1); Transcript.SelectionMovedByKeyboard(); _ = RunAsync(() => SeekSourceAsync(ViewModel.SourceTime), "Preview"); });
        Add(VirtualKey.Home, VirtualKeyModifiers.Control, () => { ViewModel.Select(0); Transcript.SelectionMovedByKeyboard(); });
        Add(VirtualKey.End, VirtualKeyModifiers.Control, () => { ViewModel.Select(ViewModel.Words.Count - 1); Transcript.SelectionMovedByKeyboard(); });
        Add(VirtualKey.K, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, () => ShowFindClips(null));
        Add(VirtualKey.I, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, () => { Viewer.IsChecked = Viewer.IsChecked != true; ViewerClicked(this, new()); });
        Add(VirtualKey.F1, VirtualKeyModifiers.None, () => ShortcutsClicked(this, new()));
    }
    private void ZoomFocusedEditor(int direction)
    {
        if (InputState.DescendsFrom(FocusManager.GetFocusedElement(XamlRoot) as DependencyObject, Timeline))
            Timeline.ZoomItems(direction > 0 ? TimelineShortcut.ZoomIn : TimelineShortcut.ZoomOut);
        else Transcript.Zoom(direction);
    }
    /// <summary>Releasing the backslash key ends Picture's Compare.</summary>
    private void EditorKeyUp(object sender, KeyRoutedEventArgs args)
    {
        if (args.Key == Backslash && agentChat?.OpenChange is not null) return;
        PictureCompareKey(args, false);
    }
    private async void EditorKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (!ready || args.Handled || ViewModel.NotesMode is not null || args.Key == VirtualKey.F6 || Timeline.ItemBarHasFocus()) return;
        if (ChangeCardKey(args)) { args.Handled = true; return; }
        if (PictureCompareKey(args, true)) return;
        if (ViewModel.PartPickRecording is not null && !InputState.IsTextFocus(FocusManager.GetFocusedElement(XamlRoot)))
        {
            if (args.Key == VirtualKey.Escape && !CaptionDrag.IsDragging && ViewModel.FinishPartPick()) { args.Handled = true; return; }
            if (args.Key == VirtualKey.Enter && ViewModel.AddSelectionAsPart()) { args.Handled = true; return; }
        }
        if (args.Key == VirtualKey.Escape && CaptionDrag.IsDragging) { CaptionDrag.Cancel(); args.Handled = true; return; }
        var focused = FocusManager.GetFocusedElement(XamlRoot);
        var editorFocus = InputState.DescendsFrom(focused as DependencyObject, Transcript) || InputState.DescendsFrom(focused as DependencyObject, PreviewPane) || InputState.DescendsFrom(focused as DependencyObject, Timeline);
        var control = InputState.Down(VirtualKey.Control);
        if (!ShortcutPolicy.EditorMayHandle(InputState.IsTextFocus(focused), Transcript.CorrectionOpen, control, InputState.Down(VirtualKey.Menu), editorFocus) || control) return;
        var handled = true;
        switch (args.Key)
        {
            case VirtualKey.Space: await RunAsync(InputState.Down(VirtualKey.Shift) ? PlayFromHereAsync : TogglePlaybackAsync, "Preview"); break;
            case VirtualKey.K: await playback.EndCorrectionAsync(ViewModel); previewStop = null; await RunAsync(() => SourceTransportAsync(token => preview?.PauseAsync(token) ?? Task.CompletedTask), "Preview"); break;
            case VirtualKey.L: await playback.EndCorrectionAsync(ViewModel); previewStop = null; if (!ViewModel.IsReadOnly) await RunAsync(() => SourceTransportAsync(token => RecordingPlaybackHold is null ? preview?.PlayAsync(token) ?? Task.CompletedTask : Task.CompletedTask), "Preview"); break;
            case VirtualKey.J: await RunAsync(() => SeekSourceAsync(Math.Max(0, ViewModel.SourceTime - 3)), "Preview"); break;
            case VirtualKey.P: await RunAsync(PreviewCutAsync, "Preview"); break;
            case VirtualKey.Back: case VirtualKey.Delete: ViewModel.CutSelection(InputState.Down(VirtualKey.Shift)); break;
            case VirtualKey.Left: case VirtualKey.Right: ViewModel.Step(args.Key == VirtualKey.Right ? 1 : -1, InputState.Down(VirtualKey.Shift)); Transcript.SelectionMovedByKeyboard(); await RunAsync(() => SeekSourceAsync(ViewModel.SourceTime), "Preview"); break;
            case VirtualKey.Home: ViewModel.Select(0); Transcript.SelectionMovedByKeyboard(); break;
            case VirtualKey.End: ViewModel.Select(ViewModel.Words.Count - 1); Transcript.SelectionMovedByKeyboard(); break;
            case VirtualKey.Enter: case VirtualKey.C: Transcript.BeginCorrection(); break;
            case VirtualKey.Escape: if (InputState.DescendsFrom(focused as DependencyObject, Transcript) && ViewModel.State?.ActiveClipId is not null) owner.ShowScope(null, keepSelection: true); else handled = false; break;
            case VirtualKey.I: ViewModel.SetClipEdgeAtCaret(true); break;
            case VirtualKey.O: ViewModel.SetClipEdgeAtCaret(false); break;
            case (VirtualKey)219: if (!InputState.Down(VirtualKey.Shift)) ViewModel.CycleClip(-1); else handled = false; break;
            case (VirtualKey)221: if (!InputState.Down(VirtualKey.Shift)) ViewModel.CycleClip(1); else handled = false; break;
            default: handled = false; break;
        }
        args.Handled = handled;
    }
    /// <summary>Export video… or Export clip… for the scope, disabled with its reason as tooltip and description (delta §3.5,
    /// placeholder spec §5.4.4). The name says when the scope contains AI-modified speech.</summary>
    private void UpdateExport()
    {
        PreviewCutCommand.IsEnabled = RecordingPlaybackHold is null && ViewModel.CanPreviewCut;
        UpdateFixCutEdgesCommand();
        var active = ViewModel.Clips.FirstOrDefault(clip => clip.Id == ViewModel.State?.ActiveClipId);
        var label = ExportEntryLabel(active?.Id);
        if (ViewModel.PendingExportLine is not null) label += " · Pending turns";
        var reason = ViewModel.PendingExportPublishReason ?? ViewModel.ExportBlocked(demo, MediaPath is null || media is null, active?.Id);
        if (reason is null && shellInitialized && !ShellJobAvailable(ShellJob.Export)) reason = "Finish the current task first.";
        ExportButton.Content = label;
        ExportButton.IsEnabled = ViewModel.PendingExportLine is not null ? CanOpenExport(active?.Id) && ShellReady : reason is null;
        ToolTipService.SetToolTip(ExportHost, reason ?? ViewModel.PendingExportLine ?? $"{label} (Ctrl+E)");
        AutomationProperties.SetName(ExportButton, VoiceLabDisclosure.AccessibleName(label, ViewModel.ContainsAiSpeech(ViewModel.State?.ActiveClipId)));
        AutomationProperties.SetHelpText(ExportButton, reason ?? ViewModel.PendingExportLine ?? "");
        UpdateUndoRedo();
    }
    private void ViewerClicked(object sender, RoutedEventArgs args) => SetViewerVisible(Viewer.IsChecked == true);
    private void SetViewerVisible(bool visible)
    {
        ShowViewer(visible);
    }
    /// <summary>The right column and its splitter, or the compact transport in the timeline while it is collapsed.</summary>
    private void ShowViewer(bool visible)
    {
        if (workspaceVariant.TimelineInCanvas())
        {
            canvasViewerVisible = visible;
            if (visible) SelectCanvasTab(WorkspaceCanvasTab.Viewer);
            else UpdateCanvasPresentation();
            return;
        }
        Viewer.IsChecked = visible;
        PreviewPane.Visibility = FrameRow.Visibility = visible ? Visibility.Visible : Visibility.Collapsed;
        SizeStageLayout();
        FitViewer(ActualWidth);
        SyncChatLayout(EditorLayout.ChatLayout(XamlRoot?.Size.Width ?? 1280).Compact);
        Timeline.ShowsTransport = true;
        if (previewStage is not null) ShowPreviewStage();
    }
    private static double Token(string key) => (double)Application.Current.Resources[key];
    private double DefaultRightWidth() => EditorLayout.RightColumnWidth(XamlRoot?.Size.Width ?? 1280, Token("VcSizeRightColumnMin"), Token("VcSizeRightColumnMax"));
    private double? StoredRightWidth() => owner.RightColumnWidth(Token("VcSizeRightColumnMin"), Token("VcSizeRightColumnMax"));
    private void EditorSizeChanged(object sender, SizeChangedEventArgs args) { if (ready) FitViewer(args.NewSize.Width); }
    private void SyncChatLayout(bool compact)
    {
        var viewerVisible = RightPane.Visibility == Visibility.Visible && PreviewPane.Visibility == Visibility.Visible;
        if (agentChat?.SetLayout(ChatOn, compact, viewerVisible) == true) RefreshComparisonPreview(stopEarlier: true);
    }
    private void FitViewer(double pageWidth)
    {
        if (owner is null) return;
        var windowWidth = XamlRoot?.Size.Width ?? 1280;
        SyncChatLayout(EditorLayout.ChatLayout(windowWidth).Compact);
        rightContent?.SetCompactTabs(EditorLayout.WorkspaceLayout(windowWidth, workspaceVariant).PanelMenu);
        if (pageWidth <= 0) return;
        RightColumn.MinWidth = Math.Min(Token("VcSizeRightColumnMin"), Math.Max(0, pageWidth - ChatColumn.MinWidth - ViewerSplitter.Width));
        RightColumn.Width = new(EditorLayout.WorkspaceStageWidth(pageWidth, ChatColumn.MinWidth,
            ViewerSplitter.Width, RightColumn.MinWidth, StoredRightWidth() ?? DefaultRightWidth(), workspaceVariant, windowWidth));
    }
    /// <summary>Enter collapses the viewer; the splitter's arrow keys step 16 (delta §3.3).</summary>
    private void SplitterKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (args.Key != VirtualKey.Enter) return;
        args.Handled = true;
        ShowViewer(Viewer.IsChecked != true);
        Transcript.Focus(FocusState.Keyboard);
    }
    private void SplitterKeyUp(object sender, KeyRoutedEventArgs args) { if (args.Key is VirtualKey.Left or VirtualKey.Right) RememberRightWidth(); }
    private void SplitterDragged(object sender, ManipulationCompletedRoutedEventArgs args) => RememberRightWidth();
    /// <summary>Only moving the splitter, by drag or arrow keys, stores a width (ui.rightColumnWidth).</summary>
    private void RememberRightWidth()
    {
        if (workspaceVariant == WorkspaceVariant.ChatCentre)
            owner.RememberRightColumnWidth(RightColumn.ActualWidth, Token("VcSizeRightColumnMin"), Token("VcSizeRightColumnMax"));
    }
    private void RightPaneSizeChanged(object sender, SizeChangedEventArgs args)
    {
        AutomationProperties.SetItemStatus(ViewerSplitter, $"{Math.Round(args.NewSize.Width)} px");
        SizeStage();
    }
    /// <summary>Size the stage for the frame and the column (delta §5.1) and name it for the scope.</summary>
    private void SizeStage()
    {
        SizeStageLayout();
        rightContent?.ConstrainActivePanel();
        var clip = ViewModel.Clips.FirstOrDefault(clip => clip.Id == ViewModel.State?.ActiveClipId);
        var name = EditorMediaPresentation.Accessible(mediaState, clip?.Number, ViewModel.ContainsAiSpeech(ViewModel.State?.ActiveClipId));
        AutomationProperties.SetName(PreviewStage, name); AutomationProperties.SetName(PreviewImage, name);
        PreviewEmpty.Text = EditorMediaPresentation.Title(mediaState);
        PreviewFile.Text = mediaState is EditorMediaState.Missing or EditorMediaState.Corrupt ? EditorMediaPresentation.FileName(ViewModel.Project.Media.Source.AbsolutePath) : "";
        PreviewStateGlyph.Glyph = ((char)(mediaState == EditorMediaState.Corrupt ? 0xE7BA : 0xE714)).ToString();
        PreviewStateGlyphHost.Visibility = mediaState is EditorMediaState.Missing or EditorMediaState.Corrupt ? Visibility.Visible : Visibility.Collapsed;
        PreviewMissingStrike.Visibility = mediaState == EditorMediaState.Missing ? Visibility.Visible : Visibility.Collapsed;
        PreviewStandIn.Visibility = mediaState is EditorMediaState.Missing or EditorMediaState.Corrupt ? Visibility.Visible : Visibility.Collapsed;
        if (PreviewPlay.Parent is Grid playback)
            foreach (var button in playback.Children.OfType<Button>()) button.IsEnabled = !ViewModel.IsReadOnly;
        if (previewStage is not null) ShowPreviewStage();
        PositionStageMessage();
    }
    private void PositionStageMessage()
    {
        if (ViewModel is null) return;
        var fraction = EditorMediaPresentation.MessageFraction(PreviewStage.Width * 10 < PreviewStage.Height * 9);
        PreviewStandIn.Margin = new(20, Math.Max(0, PreviewStage.Height * fraction - PreviewStandIn.ActualHeight / 2), 20, 0);
        PreviewFailurePlate.Margin = new(12, Math.Max(0, PreviewStage.Height * fraction - PreviewFailurePlate.ActualHeight / 2), 12, 0);
    }
    private void UpdateAiTag()
    {
        AiModified.Visibility = ViewModel.ContainsAiSpeech(ViewModel.State?.ActiveClipId) ? Visibility.Visible : Visibility.Collapsed;
    }
    /// <summary>The open Rewrite holds paid takes not used or discarded yet, so a leave (a close, another project, a restart) never
    /// starts: <see cref="TrySaveBeforeLeavingAsync"/> says so in the editor and returns false without saving.</summary>
    internal bool LeaveHeldByPaidWork => leave.IsHeldByPaidTakes;
    internal bool HasBusyWorkToLeave => leave?.HasBusyWork == true;
    internal async Task<bool> TrySaveBeforeLeavingAsync()
    {
        try
        {
            await leave.BeginAsync(async () =>
            {
                IsEnabled = false;
                autosave?.Cancel();
                await pendingSave;
                await SaveAsync(CancellationToken.None);
            });
            return true;
        }
        catch (ProjectLeaveHeldException held)
        {
            EditorNotice.Severity = InfoBarSeverity.Warning;
            ViewModel.Notice = held.Message;
            if ((ViewModel.HasRewriteWorkInFlight || LeaveHeldByPaidWork) && rewritePanel is { IsSessionOpen: true } panel)
                panel.FocusTarget.Focus(FocusState.Programmatic);
            return false;
        }
        catch (Exception)
        {
            IsEnabled = true;
            EditorSettingsChanged(this, EventArgs.Empty);
            EditorNotice.Severity = InfoBarSeverity.Error;
            ViewModel.Notice = "Couldn't save this project. Your edits are still open. Check the folder or use Save project as…, then try again.";
            App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "project", "save before navigation failed");
            return false;
        }
    }
    internal void ResumeAfterFailedLeave()
    {
        leave.Resume();
        IsEnabled = true;
        EditorSettingsChanged(this, EventArgs.Empty);
        ViewModel.Notice = "This project is still open. You can keep editing.";
    }
    /// <summary>At the project's open and close, the take journal lets go of the paid takes this project used (after Use) and of entries
    /// 60 days unused or whose asset is gone (Mac <c>VoiceLabAssetRetention</c>; the launch sweep, <c>AppServices.InitializeAsync</c>,
    /// covers projects never reopened). Their assets stay; a failure leaves the journal as it was.</summary>
    private void SettleTakeJournal()
    {
        if (demo || ViewModel?.Project is not { } project) return;
        var used = (project.VoiceLab.Assets ?? []).Select(asset => asset.File).ToArray();
        var paidRoot = Path.Combine(App.Services.Data.Root, "VoiceLab");
        retiredRewriteWork.Add(Task.Run(() =>
        {
            try { VoiceLabTakeJournalSettlement.Settle(project.Id, paidRoot, used); }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }));
    }
    internal async Task CloseAsync()
    {
        if (disposed) return;
        disposed = true; autosave?.Cancel(); agentChat?.DetachLearnings();
        CloseRecordingNotes();
        harnessTimer?.Stop();
        // Work still reading the entry, such as a waveform load, holds its own lease.
        cacheLease?.Dispose();
        // The chat closes before the lifetime ends (r17 R12): its requests are bound to the lifetime's token, and a cancelled
        // queued request is removed and quoted, while closing keeps its saved row for the next open.
        agentChat?.EndEffectAdjustment();
        agentChat?.CloseSession();
        await lifetime.CancelAsync();
        await pendingSave;
        await pendingWaveform;
        await pendingStandIn;
        if (ViewModel is not null)
        {
            ViewModel.Changed -= ModelChanged;
            ViewModel.ExportStatesChanged -= ChatExportStatesChanged;
            ViewModel.RewriteRestoredByUndo -= ShowRewriteRestoredByUndo;
            ViewModel.SelectionChanged -= SelectionChanged;
            ViewModel.SaveRequested -= SaveRequested;
            ViewModel.ReleaseFinishedTakeReviews();
            DetachCutEdges();
        }
        AskClaudeBox.Detach();
        Transcript.Detach(); Timeline.Detach(); captions?.Detach();
        FindClips.Close();
        ViewModel?.CancelFramePass();
        frameText?.Dispose();
        CaptionDrag.Cancel();
        RetireRewrite();
        SettleTakeJournal();
        TranscriptionSpendState.Shared.Changed -= WorkflowStatusChanged;
        WorkflowSpendCache.Changed -= WorkflowStatusChanged;
        if (rightContent is not null) rightContent.SourcePlaybackRequested -= SourcePlaybackRequested;
        if (transportCoordinator is not null) await transportCoordinator.DisposeAsync();
        await Task.WhenAll(retiredRewriteWork);
        App.Services.SettingsChanged -= EditorSettingsChanged;
        App.Services.ExportLedger.Changed -= LedgerChanged;
        await previewChanges.WaitAsync();
        try
        {
            if (preview is not null) Unhook(preview);
            if (presenter is not null) await presenter.DisposeAsync(); else if (preview is not null) await preview.DisposeAsync();
            presenter = null; preview = null;
        }
        finally { previewChanges.Release(); }
        lifetime.Dispose(); autosave?.Dispose();
    }
}
