using System.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Share;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Share;
using VoxClip.Core.Services.Settings;
using VoxClip.Core.Domain.VoiceLab;

namespace VoxClip.App.Controls;

internal sealed class ExportDialog : InlineEditorJob
{
    private readonly MainWindow owner;
    private readonly EditorViewModel model;
    private readonly bool demo;
    private readonly Func<Project, EditState?, CancellationToken, Task<ComposeSnapshot>> snapshot;
    private readonly RadioButtons aspect;
    private readonly RadioButtons quality;
    private readonly RadioButtons target;
    private readonly ComboBox styles;
    private readonly CheckBox srt = new() { Content = "Also save .srt" };
    private readonly TextBox folder = new() { Header = "Save to" };
    private readonly InfoBar notice = Ui.Notice();
    private readonly ProgressBar progress = new() { Visibility = Visibility.Collapsed };
    private readonly StackPanel form = Ui.Stack(16);
    private readonly StackPanel preflight = Ui.Stack();
    private readonly Func<bool> primaryMissing;
    private readonly Func<string?> primaryPath;
    private readonly Action<string>? locate;
    private CaptionStyleLibrary? captionStyles;
    private readonly TextBlock disclosure = Ui.Text("This video contains AI-modified speech. It will show AI MODIFIED.", "HelperText");
    /// <summary>A clip's scene (schema v11) is drawn and its generated sounds are made only by the Mac app: the export goes on
    /// without them and says so first.</summary>
    private readonly TextBlock sceneNote = Ui.Text("", "HelperText");
    private readonly TextBox caption = new() { Header = "Share caption", AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MinHeight = 90 };
    private readonly StackPanel share = Ui.Stack();
    private readonly StackPanel exportedFiles = Ui.Stack(4);
    private string captionTarget = "full";
    /// <summary>The selected export's AI disclosure line for its post text and the share action its removal warning holds.</summary>
    private readonly ShareDisclosureFlow shareFlow = new();
    private readonly CancellationTokenSource lifetime = new();
    private CancellationTokenSource? exporting;
    private EditorWorkflowSnapshot? activeSnapshot;
    /// <summary>Export clip… chooses only this clip (design §2 step 7); null offers the kept clips, where manual clips always
    /// count (ADR-R29).</summary>
    private readonly string? onlyClip;
    private bool running;
    private bool checkingFootage;
    private bool composing;
    private bool closed;
    private string? exported;

    internal ExportDialog(MainWindow owner, EditorViewModel model, bool demo, Func<Project, EditState?, CancellationToken, Task<ComposeSnapshot>> snapshot,
        string? clipId = null, bool startPending = false, Func<bool>? primaryMissing = null, Action<string>? locate = null, Func<string?>? primaryPath = null) : base(model)
    {
        JobLabel = "Export";
        this.owner = owner; this.model = model; this.demo = demo; this.snapshot = snapshot;
        this.primaryMissing = primaryMissing ?? (() => false);
        this.primaryPath = primaryPath ?? (() => null);
        this.locate = locate;
        var selected = clipId ?? model.State?.ActiveClipId;
        onlyClip = model.KeptClips.Any(clip => clip.Id == selected) ? selected : null;
        Title = "Export"; PrimaryButtonText = "Export"; CloseButtonText = "Cancel";
        var body = Ui.Stack(16);
        form.Children.Add(Ui.Text("Your source stays untouched. Captions are burned into the exported video.", "HelperText"));
        aspect = model.PendingExportLine is null
            ? Ui.Radios("Aspect", ["9:16", "1:1", "16:9", "Original"], EditorLayout.Frames.ToList().IndexOf(model.Project.Export.Aspect))
            : Ui.Radios("Aspect", ["9:16", "1:1", "16:9", "Original", "16:9 + 9:16"], EditorLayout.Frames.Count);
        quality = Ui.Radios("Quality", ["Standard", "High"], (int)model.Project.Export.Quality);
        target = new RadioButtons { Header = "What", MaxColumns = 1 };
        if (onlyClip is not null)
        {
            var clip = model.KeptClips.Single(clip => clip.Id == onlyClip);
            var currentClip = new RadioButton { Content = $"This clip\nClip {clip.Number} · {clip.Title} · {clip.Duration}" };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(currentClip, $"This clip, Clip {clip.Number} · {clip.Title} · {clip.Duration}");
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetAutomationId(currentClip, "Export.ThisClip");
            target.Items.Add(currentClip);
        }
        target.Items.Add(new RadioButton { Content = $"All {model.KeptClips.Count} clips", IsEnabled = model.KeptClips.Count > 0 });
        target.Items.Add(new RadioButton { Content = $"Full video · {EditorViewModel.Duration(model.FullTakeDuration)}" });
        target.SelectedIndex = onlyClip is null ? 1 : 0;
        srt.IsChecked = model.Project.Export.Srt;
        folder.Text = model.Project.Export.Folder ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyVideos), "VoxClip");
        styles = Ui.Choice("Captions", []);
        styles.SelectionChanged += (_, _) => { if (styles.SelectedItem is ComboBoxItem item && item.Tag is string id) model.SetCaptionStyle(id); };
        Opened += async (_, _) => await Ui.RunAsync(notice, async () =>
        {
            if (model.PendingExportLine is not null && App.Services.SharedRoot is { } shared) captionStyles = CaptionStyleLibrary.Load(shared);
            var entries = captionStyles?.Styles ?? await App.Services.ReadStylesAsync(lifetime.Token);
            if (closed) return;
            styles.Items.Add(new ComboBoxItem { Content = "Off", Tag = "off" });
            foreach (var entry in entries) styles.Items.Add(new ComboBoxItem { Content = entry.Name, Tag = entry.Id });
            styles.SelectedItem = styles.Items.OfType<ComboBoxItem>().FirstOrDefault(item => (string)item.Tag == model.CaptionStyleId);
            await RefreshFootageAsync();
            if (closed) return;
            UpdateTargetAvailability();
            if (startPending && model.PendingExportLine is not null && IsPrimaryButtonEnabled) await StartAsync();
        }, "Caption styles");
        form.Children.Add(target); form.Children.Add(aspect); form.Children.Add(quality); form.Children.Add(styles); form.Children.Add(srt); form.Children.Add(folder);
        form.Children.Add(Ui.Button("Choose folder…", () => _ = Ui.RunAsync(notice, ChooseFolderAsync, "Export folder")));
        form.Children.Add(disclosure); form.Children.Add(sceneNote); body.Children.Add(form);
        form.Children.Add(preflight);
        aspect.SelectionChanged += (_, _) => UpdateTargetAvailability();
        target.SelectionChanged += (_, _) => { UpdateDisclosure(); UpdateTargetAvailability(); };
        UpdateDisclosure();
        UpdateTargetAvailability();
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(progress, "Export progress");
        body.Children.Add(progress); body.Children.Add(notice);
        // share.captions holds 3,000 Unicode scalars (voice-lab §11.3), but MaxLength counts UTF-16 units, so it is only a loose
        // bound: TextChanging cuts typed, pasted and loaded text with SharePostText.CapCaption, as the Mac field does, and keeps
        // the caret where it was.
        caption.MaxLength = 6000;
        caption.TextChanging += (_, _) =>
        {
            var capped = SharePostText.CapCaption(caption.Text);
            if (capped.Length == caption.Text.Length) return;
            var caret = Math.Min(caption.SelectionStart, capped.Length);
            caption.Text = capped;
            caption.Select(caret, 0);
        };
        var counts = Ui.Text("", "HelperText");
        caption.TextChanged += (_, _) =>
        {
            if (!running) model.SetShareCaption(captionTarget, caption.Text);
            try
            {
                var weight = SharePostText.XWeight(caption.Text);
                counts.Text = $"X {weight}/280 · LinkedIn {SharePostText.LinkedInLength(caption.Text):N0}/3,000";
                if (weight > 280) counts.Foreground = Ui.ThemeBrush(counts, "VcStatusWarningBrush"); else counts.ClearValue(TextBlock.ForegroundProperty);
            }
            catch (Exception exception) { Ui.Show(notice, UiError.Message(exception, "Share"), InfoBarSeverity.Warning); }
        };
        share.Visibility = Visibility.Collapsed; share.Children.Add(Ui.Text("Ready to share", "SubtitleTextBlockStyle")); share.Children.Add(exportedFiles); share.Children.Add(caption); share.Children.Add(counts);
        share.Children.Add(Ui.Button("Copy caption", () => Share(ShareDisclosurePresentation.Copy)));
        share.Children.Add(Ui.Button("Show in Explorer", () => { if (exported is not null) ShareHelpers.Reveal(exported); }));
        share.Children.Add(Ui.Button("Open X composer", () => Share(ShareDisclosurePresentation.X)));
        share.Children.Add(Ui.Button("Open LinkedIn composer", () => Share(ShareDisclosurePresentation.LinkedIn)));
        share.Children.Add(Ui.Text("Attach the revealed video in your browser. VoxClip never posts for you.", "HelperText")); body.Children.Add(share);
        Content = new ScrollViewer { Content = body, MaxHeight = 620 };
        PrimaryButtonClick += Export;
        CloseButtonClick += (_, args) => { if (running) { exporting?.Cancel(); args.Cancel = true; } };
        Abandoned += (_, _) => { lifetime.Cancel(); exporting?.Cancel(); Hide(); };
        Closed += (_, _) =>
        {
            closed = true; lifetime.Cancel(); exporting?.Cancel();
            model.Changed -= ProjectChanged; model.PropertyChanged -= ProjectPropertyChanged;
            if (!running) lifetime.Dispose();
        };
        model.Changed += ProjectChanged; model.PropertyChanged += ProjectPropertyChanged;
        if (demo) { IsPrimaryButtonEnabled = false; Ui.Show(notice, "Demo fixtures use a synthetic preview and cannot be exported. Open a real project to export."); }
    }
    private void ProjectChanged(object? sender, EventArgs args)
    {
        if (model.IsLeaving || model.IsReadOnly || activeSnapshot is { IsCurrent: false }) exporting?.Cancel();
        if (model.PendingExportLine is not null || preflight.Children.Count > 0) UpdateTargetAvailability();
    }
    private void ProjectPropertyChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs args)
    {
        if (model.IsLeaving || model.IsReadOnly || activeSnapshot is { IsCurrent: false }) exporting?.Cancel();
        if (args.PropertyName == nameof(EditorViewModel.RecordingMediaRevision) ||
            (args.PropertyName is nameof(EditorViewModel.Busy) or nameof(EditorViewModel.PendingExportPublishReason) &&
             model.PendingExportLine is not null)) UpdateTargetAvailability();
    }
    private IReadOnlyList<ExportTarget> Targets() => target.SelectedIndex < 0 ? [] : ExportDialogRouting.SelectedTargets(model, onlyClip, target.SelectedIndex);
    private IReadOnlyList<ExportAspect> Shapes => aspect.SelectedIndex == EditorLayout.Frames.Count ? ExportDialogRouting.PendingAspects :
        [aspect.SelectedIndex < 0 ? model.Project.Export.Aspect : EditorLayout.Frames[aspect.SelectedIndex]];
    private void UpdateTargetAvailability()
    {
        var selectedAvailable = false;
        for (var index = 0; index < target.Items.Count; index++)
        {
            if (target.Items[index] is not RadioButton option) continue;
            var jobs = ExportDialogRouting.SelectedTargets(model, onlyClip, index);
            var reason = jobs.Select(job => model.RecordingRenderReason(job is ExportTarget.Clip clip ? clip.Id : null))
                .FirstOrDefault(reason => reason is not null);
            option.Tag ??= option.Content;
            option.Content = reason is null ? option.Tag : $"{option.Tag}\n{reason}";
            option.IsEnabled = jobs.Count > 0 && reason is null;
            if (index == target.SelectedIndex) selectedAvailable = option.IsEnabled;
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetHelpText(option, reason ?? "");
        }
        preflight.Children.Clear();
        var targets = Targets();
        var shapes = Shapes;
        var blockers = model.VideoExportBlockers(targets, shapes, captionStyles, primaryMissing());
        string? unavailable = null;
        if (model.PendingExportLine is { } line)
        {
            PrimaryButtonText = model.PendingExportTitle(shapes)!;
            preflight.Children.Add(Ui.Text(line, "HelperText"));
            if (blockers.Count == 0)
            {
                unavailable = targets.Count == 0 ? "Choose clips to export." : targets
                    .Select(job => model.ExportBlocked(demo, primaryMissing(), (job as ExportTarget.Clip)?.Id)).FirstOrDefault(reason => reason is not null);
                if (unavailable is not null) preflight.Children.Add(Ui.Text(unavailable, "HelperText"));
            }
            foreach (var blocker in blockers)
            {
                preflight.Children.Add(Ui.Text(blocker.Reason, "HelperText"));
                if (blocker.Fix is not { } fix) continue;
                preflight.Children.Add(Ui.Button(fix, () =>
                {
                    if (blocker.MediaKey is { } key) { locate?.Invoke(key); return; }
                    if (model.FixVideoExportBlocker(blocker)) return;
                    if (blocker.ClipId is { } clipId) model.Apply(new EditOperation.SetActiveClip(clipId));
                    Hide();
                }));
            }
        }
        else if (PrimaryButtonText.StartsWith("Keep All and Export", StringComparison.Ordinal)) PrimaryButtonText = "Export";
        IsPrimaryButtonEnabled = !demo && !running && !checkingFootage && !closed && share.Visibility != Visibility.Visible && selectedAvailable &&
            (model.PendingExportLine is null || (unavailable is null && blockers.Count == 0));
    }
    private void UpdateDisclosure()
    {
        var contains = Targets().Any(item => model.ContainsAiSpeech(item is ExportTarget.Clip clip ? clip.Id : null));
        disclosure.Visibility = contains ? Visibility.Visible : Visibility.Collapsed;
        var notes = VoxClip.Core.Domain.Scenes.ProjectScenes.MacOnlyNotes(model.Project,
            Targets().Select(item => item is ExportTarget.Clip clip ? clip.Id : null).ToArray());
        sceneNote.Text = string.Join(" ", notes);
        sceneNote.Visibility = notes.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(this, VoiceLabDisclosure.AccessibleName("Export video", contains));
    }
    /// <summary>Copy caption, Open X and Open LinkedIn. With AI-modified speech, a caption that lost its disclosure line first
    /// shows the removal warning with [Share anyway] and [Restore line]; Restore line puts the line back and then shares, as on
    /// the Mac (voice-lab §11.3).</summary>
    private void Share(string action)
    {
        notice.Content = null;
        if (shareFlow.Request(action, caption.Text) is { } now) { ShareNow(now); return; }
        Ui.Show(notice, ShareDisclosure.RemovedWarning, InfoBarSeverity.Warning);
        var choices = Ui.Stack(8);
        choices.Orientation = Orientation.Horizontal;
        choices.Children.Add(Ui.Button(ShareDisclosure.ShareAnyway, () =>
        {
            notice.Content = null;
            if (shareFlow.ShareAnyway() is { } held) ShareNow(held); else notice.IsOpen = false;
        }));
        choices.Children.Add(Ui.Button(ShareDisclosure.RestoreLine, () =>
        {
            notice.Content = null; notice.IsOpen = false;
            if (shareFlow.RestoreLine(caption.Text) is not { } restored) return;
            caption.Text = restored.Caption;
            ShareNow(restored.Action);
        }));
        notice.Content = choices;
    }
    private void ShareNow(string action)
    {
        if (action == ShareDisclosurePresentation.Copy) { ShareHelpers.Copy(caption.Text); Ui.Show(notice, "Caption copied."); }
        else _ = OpenComposerAsync(action);
    }
    /// <summary>One composer at a time: a click while the X text is still being cut does nothing. Open X then shows the "Made with
    /// AI" checklist tip while disclosure is required; voice-lab §11.4.</summary>
    private async Task OpenComposerAsync(string destination)
    {
        if (composing) return;
        composing = true;
        var line = shareFlow.Line;
        try
        {
            await Ui.RunAsync(notice, async () =>
            {
                await ShareHelpers.OpenComposerAsync(destination, caption.Text, exported!, line);
                if (ShareDisclosurePresentation.Tip(destination, line) is { } tip) Ui.Show(notice, tip);
            }, "Share");
        }
        finally { composing = false; }
    }
    private async Task ChooseFolderAsync()
    {
        var picker = new Windows.Storage.Pickers.FolderPicker(); picker.FileTypeFilter.Add("*");
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(owner));
        var picked = await picker.PickSingleFolderAsync(); if (picked is not null && !closed) folder.Text = picked.Path;
    }
    private async void Export(object? sender, InlineJobAction args)
    {
        args.Cancel = true;
        await StartAsync();
    }

    private async Task RefreshFootageAsync()
    {
        if (demo || model.PendingExportLine is null || model.Project.Media.Footage is not { Count: > 0 }) return;
        checkingFootage = true;
        UpdateTargetAvailability();
        try
        {
            var path = primaryPath() ?? model.Project.Media.Source.AbsolutePath;
            await model.RefreshRecordingMediaAsync(App.Services.Projects, owner.ProjectPath ?? path, path, lifetime.Token);
        }
        finally
        {
            checkingFootage = false;
            if (!closed) UpdateTargetAvailability();
        }
    }

    private async Task StartAsync()
    {
        if (target.SelectedIndex < 0) return;
        if (running || checkingFootage || demo || model.IsLeaving || model.IsReadOnly) return;
        await Ui.RunAsync(notice, async () =>
        {
            if (model.IsLeaving) return;
            if (!Path.IsPathFullyQualified(folder.Text)) { Ui.Show(notice, "Choose an absolute destination folder.", InfoBarSeverity.Warning); return; }
            await RefreshFootageAsync();
            if (closed || model.IsLeaving) return;
            var shapes = Shapes;
            var targets = Targets();
            if (targets.Count == 0) { Ui.Show(notice, "Choose clips to export."); return; }
            if (targets.Select(job => model.ExportBlocked(demo, false, job is ExportTarget.Clip clip ? clip.Id : null)).FirstOrDefault(reason => reason is not null) is { } blocked) { Ui.Show(notice, blocked); return; }
            if (!await model.TryStartVideoExportAsync(targets, shapes, () => RenderAsync(shapes), captionStyles, primaryMissing())) UpdateTargetAvailability();
        }, "Export");

        async Task RenderAsync(IReadOnlyList<ExportAspect> shapes)
        {
            var routes = ExportDialogRouting.ForAspects(model, shapes, onlyClip, target.SelectedIndex, quality.SelectedIndex,
                srt.IsChecked == true, folder.Text, App.Services.Get("export.fileNamePattern", "{project}-{clip}-{aspect}")).ToArray();
            var jobs = routes.SelectMany(route => route.Targets.Select(target => (Route: route, Target: target))).ToList();
            var output = routes[0].Project.Export;
            model.SetExport(output);
            activeSnapshot = new(model);
            using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            exporting = cancellation;
            model.CancelShelfExport = cancellation.Cancel;
            var token = cancellation.Token;
            running = true; model.Busy = true; App.Services.BusyOperations++; IsPrimaryButtonEnabled = false; progress.Visibility = Visibility.Visible;
            PrimaryButtonText = "Export";
            form.Visibility = Visibility.Collapsed;
            ExportTarget? currentTarget = null;
            try
            {
                Directory.CreateDirectory(output.Folder!);
                var jobNumber = 0;
                foreach (var (route, exportTarget) in jobs)
                {
                    var currentJob = ++jobNumber;
                    var clock = System.Diagnostics.Stopwatch.StartNew();
                    currentTarget = exportTarget;
                    activeSnapshot.RequireCurrent(); token.ThrowIfCancellationRequested();
                    var clip = exportTarget is ExportTarget.Clip clipTarget ? model.Clips.Single(clip => clip.Id == clipTarget.Id) : null;
                    model.SetExportActivity(exportTarget, ClipExportState.Exporting, 0);
                    var state = route.State(exportTarget);
                    var job = await route.JobAsync(exportTarget, snapshot, token);
                    using var sourceReads = await route.OpenSourcesAsync(job.Snapshot, App.Services.Projects, token);
                    activeSnapshot.RequireCurrent(); token.ThrowIfCancellationRequested();
                    var line = ShareDisclosurePresentation.Line(job.Snapshot.VoiceLab?.Prepared.Disclosure);
                    var result = await App.Services.Exporter.ExportAsync(job,
                        new Progress<ExportProgress>(value => { if (closed || !running || !ReferenceEquals(currentTarget, exportTarget)) return; progress.IsIndeterminate = value.Fraction is null; progress.Value = (value.Fraction ?? 0) * 100; model.SetExportActivity(exportTarget, ClipExportState.Exporting, value.Fraction); Ui.Show(notice, ExportProgressText.Format(currentJob, jobs.Count, value.Fraction, clock.Elapsed.TotalSeconds)); }), token);
                    await route.RecordAsync(App.Services.ExportLedger, exportTarget, result.Output, CancellationToken.None,
                        job.Snapshot.VoiceLab?.Prepared.Disclosure.Position ?? VoiceLabSettingsState.LabelPosition(App.Services.Settings.GetString("voiceLab.labelPosition")));
                    model.SetExportRecords(App.Services.ExportLedger.Records);
                    model.SetExportActivity(exportTarget, ClipExportState.None);
                    currentTarget = null;
                    if (closed) return;
                    exported = result.Output;
                    if (result.SoftwareEncoding) Ui.Show(notice, "Exporting without hardware acceleration");
                    if (result.Loudness is { } loudness) App.Services.Log.Write(Core.Services.Logging.LogLevel.Info, "export", loudness.LogLine());
                    var fileRow = new Button { Content = Path.GetFileName(result.Output) + " · " + EditorViewModel.Timecode(result.DurationSeconds), CanDrag = true };
                    fileRow.DragStarting += async (_, drag) =>
                    {
                        var deferral = drag.GetDeferral();
                        try { drag.Data.SetStorageItems([await Windows.Storage.StorageFile.GetFileFromPathAsync(result.Output)]); drag.Data.RequestedOperation = Windows.ApplicationModel.DataTransfer.DataPackageOperation.Copy; }
                        catch (Exception exception) { drag.Cancel = true; Ui.Show(notice, UiError.Message(exception, "Share"), InfoBarSeverity.Warning); }
                        finally { deferral.Complete(); }
                    };
                    exportedFiles.Children.Add(fileRow);
                    var shareId = clip?.Id ?? "full";
                    var words = model.Words.Where(word => state?.CutWordIds.Contains(word.Id) != true && (clip is null || model.Index(word.Id) >= model.Index(clip.Clip.StartWordId) && model.Index(word.Id) <= model.Index(clip.Clip.EndWordId))).Take(40).ToArray();
                    var sentence = new List<string>();
                    foreach (var word in words) { var text = model.DisplayText(word); sentence.Add(text); if (text.EndsWithAny(".!?…")) break; }
                    var defaultCaption = string.Join(" ", sentence);
                    if (sentence.Count == 40 && !defaultCaption.EndsWithAny(".!?…")) defaultCaption += "…";
                    if (clip is not null) defaultCaption = clip.Title + "\n\n" + defaultCaption;
                    // With AI-modified speech the field opens with the disclosure line appended when it is missing (voice-lab §11.3).
                    void SelectExport()
                    {
                        if (shareFlow.Pending is not null) { notice.Content = null; notice.IsOpen = false; }
                        exported = result.Output; captionTarget = shareId; shareFlow.Select(line);
                        caption.Text = ShareDisclosurePresentation.FieldText(model.Project.Share.Captions.GetValueOrDefault(shareId) ?? defaultCaption, line);
                    }
                    fileRow.Click += (_, _) => SelectExport(); SelectExport();
                }
                share.Visibility = Visibility.Visible; CloseButtonText = "Done"; Ui.Show(notice, $"Saved {jobs.Count} {(jobs.Count == 1 ? "video" : "videos")} to {output.Folder}");
                owner.RecordSummary(model, export: ProjectJobState.Succeeded);
                if (App.Services.Get("export.openFolderAfter", false) && exported is not null) ShareHelpers.Reveal(exported);
            }
            catch (OperationCanceledException)
            {
                if (currentTarget is not null) model.SetExportActivity(currentTarget, ClipExportState.None);
                if (!closed) { PrimaryButtonText = "Try again"; Ui.Show(notice, "Export cancelled. Your media and edits are safe."); }
            }
            catch (Exception exception)
            {
                if (currentTarget is not null) model.SetExportActivity(currentTarget, ClipExportState.Failed);
                owner.RecordSummary(model, export: ProjectJobState.Failed);
                Ui.Show(notice, UiError.ExportMessage(exception, folder.Text), InfoBarSeverity.Error);
                PrimaryButtonText = "Try again";
            }
            finally
            {
                running = false; activeSnapshot = null; exporting = null; model.Busy = false; App.Services.BusyOperations--;
                model.CancelShelfExport = null;
                owner.ShelfProbeFinished();
                UpdateTargetAvailability(); progress.Visibility = Visibility.Collapsed;
                if (share.Visibility != Visibility.Visible) form.Visibility = Visibility.Visible;
                if (closed) lifetime.Dispose();
            }
        }
    }
}
