using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using VoxClip.App.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Media.Audio;
using VoxClip.Media.Pipeline;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;
using Windows.Storage.Pickers;

namespace VoxClip.App.Pages;

public sealed partial class EditorPage
{
    private static readonly string[] RecordingExtensions = [".mp4", ".mov", ".m4v", ".mkv", ".webm", ".avi"];
    private Button? pickAdd;
    private TextBlock? pickReason;
    private StackPanel? recordingVoiceNotice;
    private MediaReference? pendingRecording;
    private ProjectMedia? recordingMediaInput;
    private TranscriptionDialog? recordingTranscription;
    private bool readingRecording;
    private string? recordingProgress;
    private TextBlock? recordingProgressText;

    internal string? TranscribingRecordingLabel => pendingRecording is { } pending && recordingTranscription?.IsTranscribingRecording == true
        ? ProjectClock.Label(pending) : null;

    internal void CancelRecordingTranscription() => recordingTranscription?.RequestClose();

    private string OtherRecordingLinesSetting => $"ui.outline.otherRecordings.{ViewModel.Project.Id}";

    internal void SetOtherRecordingLinesExpanded(bool expanded)
    {
        if (ViewModel.OtherRecordingLinesExpanded == expanded) return;
        ViewModel.SetOtherRecordingLinesExpanded(expanded);
        if (!demo) _ = RunAsync(() => App.Services.SetAsync(OtherRecordingLinesSetting, expanded), "Save Outline preference");
    }

    private string? RecordingImportReason => readingRecording || pendingRecording is not null
        ? "Finish or cancel the recording you're adding first." : ViewModel.AddRecordingReason;

    private readonly Dictionary<string, Task<string?>> recordingColorTags = new(StringComparer.OrdinalIgnoreCase);

    private UIElement RecordingColorRow(MediaReference recording)
    {
        var library = new ImportedLutLibrary();
        var key = recording.ContentKey;
        var choice = ViewModel.RecordingLogFor(key);
        var row = new StackPanel { Spacing = 5 };
        var choices = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5 };
        choices.Children.Add(Ui.Text("Shot in Log?"));
        var status = Ui.Text("", "HelperText");
        var enabled = !ViewModel.Busy && !ViewModel.IsReadOnly && !ViewModel.IsRelinking;
        AddChoice("Auto", null);
        AddChoice("None", "none");
        AddChoice("Apple Log", "apple-log");
        AddChoice("D-Log M", "d-log-m");
        if (ImportedLutLibrary.IsId(choice)) AddChoice("LUT", choice);
        var useForDLogM = new CheckBox { Content = "Use for every D-Log M recording" };
        var detail = Ui.Text("", "HelperText");
        var target = new Border { Child = Ui.Text("Drop a .cube conversion LUT here"), Padding = new Thickness(6), AllowDrop = true };
        var import = new StackPanel { Visibility = Visibility.Collapsed, Spacing = 4 };
        import.Children.Add(target);
        import.Children.Add(useForDLogM);
        import.Children.Add(detail);
        var openImport = Ui.Button("Use a LUT…", () => import.Visibility = import.Visibility == Visibility.Visible ? Visibility.Collapsed : Visibility.Visible);
        openImport.IsEnabled = enabled;
        choices.Children.Add(openImport);
        row.Children.Add(choices);
        row.Children.Add(status);
        row.Children.Add(import);
        LoadStatus();
        target.DragOver += (_, args) =>
        {
            if (enabled && args.DataView.Contains(StandardDataFormats.StorageItems)) args.AcceptedOperation = DataPackageOperation.Copy;
            args.Handled = true;
        };
        target.Drop += async (_, args) =>
        {
            args.Handled = true;
            if (!enabled || !args.DataView.Contains(StandardDataFormats.StorageItems)) return;
            try
            {
                if ((await args.DataView.GetStorageItemsAsync()).FirstOrDefault() is not StorageFile file) return;
                var entry = await Task.Run(() => library.ImportFile(file.Path));
                if (disposed || ViewModel.ColorRecording?.ContentKey != key) return;
                var always = useForDLogM.IsChecked == true;
                if (always) library.SetDLogMDefault(entry.Id);
                if (!ViewModel.SetRecordingLog(key, always ? "d-log-m" : entry.Id)) await UpdatePreviewAsync();
                RefreshSelectorBar();
            }
            catch (Exception failure) { detail.Text = failure.Message; }
        };
        return row;

        void AddChoice(string title, string? value)
        {
            var button = new ToggleButton { Content = title, IsChecked = choice == value, IsEnabled = enabled };
            button.Click += (_, _) =>
            {
                if (ViewModel.SetRecordingLog(key, value)) RefreshSelectorBar();
                else button.IsChecked = choice == value;
            };
            choices.Children.Add(button);
        }

        async void LoadStatus()
        {
            string? detected = null;
            if (!demo && ViewModel.ResolvedRecordingPath(recording) is { } path)
            {
                if (!recordingColorTags.TryGetValue(path, out var reading))
                    recordingColorTags[path] = reading = Task.Run(() => RecordingRendering.DetectCameraLog(path));
                try { detected = await reading; }
                catch { recordingColorTags.Remove(path); }
            }
            if (disposed) return;
            status.Text = RecordingLogChoice.DisplayLabel(choice, detected, library.DLogMDefault);
        }
    }

    private void RefreshSelectorBar()
    {
        if (disposed) return;
        var chips = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var scroll = new ScrollViewer { Content = chips, HorizontalScrollMode = ScrollMode.Enabled,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled };
        SelectorBar.Children.Clear();
        recordingProgressText = null;
        SelectorBar.Children.Add(scroll);
        void AddNotesButton(string key, string? unavailable = null, Panel? host = null)
        {
            var reason = ViewModel.NotesEntryReason ?? unavailable;
            var notes = Ui.Button("Take notes", () => OpenRecordingNotes(key));
            notes.IsEnabled = reason is null;
            ToolTipService.SetToolTip(notes, reason);
            AutomationProperties.SetHelpText(notes, reason ?? "");
            (host ?? chips).Children.Add(notes);
        }
        var singleRecording = false;
        if (ViewModel.ColorRecording is { Video: not null } colorRecording)
            SelectorBar.Children.Add(RecordingColorRow(colorRecording));
        var scope = ViewModel.TranscriptRecordingView;
        if (ViewModel.HasSeveralRecordings && ViewModel.ActiveClip is not null)
            Chip(new(RecordingViewKind.PlayOrder), $"{ViewModel.ActiveClipLabel} · play order");
        if (ViewModel.HasSeveralRecordings || pendingRecording is not null)
        {
            foreach (var (region, index) in ViewModel.RecordingRegions.Select((region, index) => (region, index)))
            {
                var duration = EditorViewModel.RecordingTime((double)region.DurationSamples / ViewModel.RecordingClock!.SampleRate);
                var status = region.GainDb == 0 ? "Transcribed" : FormattableString.Invariant(
                    $"{(region.GainDb < 0 ? "−" : "+")}{Math.Abs(region.GainDb):0.0} dB to match {ViewModel.RecordingRegions[0].Label}");
                Chip(new(RecordingViewKind.Recording, region.Key), $"{region.Label} · {duration} · {status}", region, $"Recording {region.Label}, {index + 1} of {ViewModel.RecordingRegions.Count}, transcribed");
            }
            if (ViewModel.HasSeveralRecordings) Chip(new(RecordingViewKind.All), "All");
        }
        else singleRecording = true;
        foreach (var source in ViewModel.RecordingCompanions.Where(source => source.ContentKey != pendingRecording?.ContentKey))
        {
            chips.Children.Add(Ui.Text($"{ProjectClock.Label(source)} · Not transcribed"));
            AddNotesButton(source.ContentKey);
            var transcribe = Ui.Button("Transcribe on this PC", () => TranscribeCompanion(source));
            transcribe.IsEnabled = RecordingImportReason is null && ViewModel.ResolvedRecordingPath(source) is not null;
            chips.Children.Add(transcribe);
        }
        if (pendingRecording is { } pending)
        {
            recordingProgressText = Ui.Text($"{ProjectClock.Label(pending)} · {recordingProgress ?? "Not transcribed"}");
            chips.Children.Add(recordingProgressText);
            AddNotesButton(pending.ContentKey, ViewModel.RecordingCompanions.Any(source => source.ContentKey == pending.ContentKey)
                ? null : "Save this recording to the project before taking notes.");
            var cancel = Ui.Button("Cancel", () => recordingTranscription?.RequestClose());
            chips.Children.Add(cancel);
        }
        else if (readingRecording) chips.Children.Add(Ui.Text("Reading recording…"));
        if (singleRecording)
        {
            // A single recording's Take notes sits beside Add a recording, in the row that was already there, so opening
            // a one-recording project doesn't take a button row's height from the transcript.
            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            AddNotesButton(ViewModel.Project.Media.Source.ContentKey, host: actions);
            AddRecordingControl(actions);
            SelectorBar.Children.Add(actions);
        }
        else AddRecordingControl(SelectorBar);
        pickAdd = null;
        pickReason = null;
        if (ViewModel.PartPickPrompt is { } prompt)
        {
            var strip = new StackPanel { Spacing = 4 };
            strip.Children.Add(Ui.Text(prompt));
            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            pickAdd = Ui.Button("", () => ViewModel.AddSelectionAsPart());
            actions.Children.Add(pickAdd);
            actions.Children.Add(Ui.Button("Done", () => ViewModel.FinishPartPick()));
            pickReason = Ui.Text("", "HelperText");
            strip.Children.Add(actions);
            strip.Children.Add(pickReason);
            SelectorBar.Children.Add(strip);
        }
        else if (scope.Kind == RecordingViewKind.PlayOrder)
            SelectorBar.Children.Add(Ui.Button(ViewModel.ShowsRecordingContext ? "Hide surrounding context" : "Show surrounding context", ViewModel.ToggleRecordingContext));
        recordingVoiceNotice = new StackPanel { Spacing = 3 };
        SelectorBar.Children.Add(recordingVoiceNotice);
        RefreshRecordingSelection();

        void Chip(RecordingView choice, string title, ProjectClock.Region? region = null, string? accessible = null)
        {
            var button = new ToggleButton { Content = region is null ? title : RecordingStyle.Label(SelectorBar, region, title), IsChecked = scope == choice };
            AutomationProperties.SetName(button, accessible ?? title);
            button.Click += (_, _) => { if (ViewModel.ChooseRecordingView(choice)) RevealRecordingStart(); };
            if (region is not null)
            {
                var menu = new MenuFlyout();
                var notes = new MenuFlyoutItem { Text = "Take notes on this recording", IsEnabled = ViewModel.NotesEntryReason is null };
                notes.Click += (_, _) => OpenRecordingNotes(region.Key);
                menu.Items.Add(notes);
                var start = new MenuFlyoutItem { Text = $"Start a New Clip from {region.Label}" };
                var unmatch = new MenuFlyoutItem { Text = "Don't match level" };
                menu.Opening += (_, _) =>
                {
                    var reason = ViewModel.StartFromDisabledReason(region.Key);
                    start.IsEnabled = reason is null;
                    AutomationProperties.SetHelpText(start, reason ?? "");
                    var levelReason = ViewModel.StopMatchingRecordingLevelReason(region.Key);
                    unmatch.IsEnabled = levelReason is null;
                    AutomationProperties.SetHelpText(unmatch, levelReason ?? "");
                };
                start.Click += (_, _) => StartFromRecording(region.Key);
                menu.Items.Add(start);
                if (region.Prefix.Length > 0)
                {
                    unmatch.Click += (_, _) => ViewModel.StopMatchingRecordingLevel(region.Key);
                    menu.Items.Add(unmatch);
                }
                button.ContextFlyout = menu;
            }
            chips.Children.Add(button);
        }
    }

    internal void StartFromRecording(string key)
    {
        if (ViewModel.StartFromRecording(key)) RevealRecordingStart();
    }

    private void RefreshRecordingSelection()
    {
        if (pickAdd is not null && pickReason is not null)
        {
            pickAdd.Content = $"Add as Part {ViewModel.RecordingPartNumber}";
            pickAdd.IsEnabled = ViewModel.CanAddPart;
            pickReason.Text = ViewModel.AddPartHelp;
            pickReason.Visibility = pickReason.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
            AutomationProperties.SetHelpText(pickAdd, pickReason.Text);
        }
        if (recordingVoiceNotice is not null)
        {
            recordingVoiceNotice.Children.Clear();
            if (ViewModel.RecordingVoiceRegion() is { } region && ViewModel.RecordingVoiceReason() is { } reason &&
                ViewModel.RecordingReference(region.Key) is { } source)
            {
                recordingVoiceNotice.Children.Add(Ui.Text(reason, "HelperText"));
                if (ViewModel.RecordingUnavailable(region.Key) is not null)
                {
                    var locate = Ui.Button("Locate…", () => LocateRecording(region.Key));
                    locate.IsEnabled = ViewModel.RecordingOffersLocate(region.Key);
                    recordingVoiceNotice.Children.Add(locate);
                }
                else
                {
                    var open = Ui.Button($"Open {region.Label}", () =>
                    {
                        if (ViewModel.ResolvedRecordingPath(source) is { } path)
                            _ = RunAsync(() => owner.OpenPathAsync(path, ShellPath.ImportVideo), "Open recording");
                    });
                    open.IsEnabled = ViewModel.ResolvedRecordingPath(source) is not null;
                    recordingVoiceNotice.Children.Add(open);
                }
            }
        }
    }

    internal void AddRecordingControl(Panel host)
    {
        var reason = RecordingImportReason;
        var menu = new MenuFlyout();
        foreach (var source in ViewModel.RecordingCompanions)
        {
            var item = new MenuFlyoutItem { Text = $"{ProjectClock.Label(source)} · in this project as B-roll", IsEnabled = ViewModel.ResolvedRecordingPath(source) is not null };
            item.Click += (_, _) =>
            {
                if (ViewModel.ResolvedRecordingPath(source) is { } path) StartRecordingImport(path, source);
            };
            menu.Items.Add(item);
        }
        var choose = new MenuFlyoutItem { Text = "Choose a file…" };
        choose.Click += (_, _) => _ = RunAsync(async () =>
        {
            if (await PickRecordingFileAsync() is { } path) await ImportRecordingAsync(path, null, false);
        }, "Add a recording");
        menu.Items.Add(choose);
        var add = new DropDownButton { Content = "+ Add a recording", Flyout = menu, IsEnabled = reason is null };
        AutomationProperties.SetName(add, "Add a recording");
        AutomationProperties.SetHelpText(add, reason ?? "");
        host.Children.Add(add);
        if (reason is not null) host.Children.Add(Ui.Text(reason, "HelperText"));
    }

    internal void RevealRecordingStart()
    {
        Transcript.RefreshVisuals();
        if (ViewModel.Paragraphs.FirstOrDefault() is { } paragraph) Transcript.RevealWord(paragraph.StartIndex);
    }

    private void RevealRecordingAt(double time)
    {
        if (!ViewModel.HasSeveralRecordings || ViewModel.RecordingClock?.LocalTime(time) is not { } local) return;
        var index = Enumerable.Range(0, ViewModel.Words.Count).FirstOrDefault(index =>
            ViewModel.RecordingOf(index)?.Key == local.Key && ViewModel.Words[index].End >= time, -1);
        if (index < 0) return;
        ViewModel.FollowRecording(index);
        Transcript.RevealWord(index);
    }

    private async Task<string?> PickRecordingFileAsync()
    {
        var picker = new FileOpenPicker();
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(owner));
        foreach (var extension in RecordingExtensions) picker.FileTypeFilter.Add(extension);
        return (await picker.PickSingleFileAsync())?.Path;
    }

    internal void RefreshRecordingMedia() => _ = RunAsync(() => RefreshRecordingMediaAsync(lifetime.Token), "Check recordings");

    private async Task RefreshRecordingMediaAsync(CancellationToken ct)
    {
        if (demo || disposed || ViewModel.IsLeaving) return;
        recordingMediaInput = ViewModel.Project.Media;
        var primary = (ViewModel.IsRelinking ? null : MediaPath) ?? ViewModel.Project.Media.Source.AbsolutePath;
        await ViewModel.RefreshRecordingMediaAsync(App.Services.Projects, owner.ProjectPath ?? primary, primary, ct);
    }

    private void RecordingDragOver(object sender, DragEventArgs args)
    {
        if (RecordingImportReason is null && args.DataView.Contains(StandardDataFormats.StorageItems)) args.AcceptedOperation = DataPackageOperation.Copy;
        args.Handled = true;
    }

    private async void RecordingDrop(object sender, DragEventArgs args)
    {
        args.Handled = true;
        if (RecordingImportReason is not null || !args.DataView.Contains(StandardDataFormats.StorageItems)) return;
        var deferral = args.GetDeferral();
        try
        {
            var files = await args.DataView.GetStorageItemsAsync();
            if (files.OfType<StorageFile>().FirstOrDefault(file => RecordingExtensions.Contains(file.FileType, StringComparer.OrdinalIgnoreCase)) is { } file)
                StartRecordingImport(file.Path);
        }
        finally { deferral.Complete(); }
    }

    internal void StartRecordingImport(string path, MediaReference? companion = null, bool local = false) =>
        _ = RunAsync(() => ImportRecordingAsync(path, companion, local), "Add a recording");

    private async Task ImportRecordingAsync(string path, MediaReference? companion, bool local)
    {
        if (RecordingImportReason is not null) return;
        readingRecording = true;
        RefreshSelectorBar();
        try
        {
            var token = lifetime.Token;
            var original = ViewModel.Project;
            var info = await App.Services.Probe.ProbeAsync(path, token);
            if (info.Video is null || info.Audio is null || info.DurationSeconds <= 0)
            {
                ViewModel.Notice = "Choose a video with audio to add a recording.";
                return;
            }
            var key = await App.Services.Projects.ComputeContentKeyAsync(path, null, token);
            if (ViewModel.RecordingRegions.Any(region => region.Key == key))
            {
                ViewModel.Notice = "This recording is already in the transcript.";
                return;
            }
            companion ??= ViewModel.RecordingReference(key);
            if (companion is not null && companion.ContentKey != key) throw new InvalidOperationException("Choose the original recording.");
            var source = companion ?? ProjectFactory.Create(path, info, key).Media.Source;
            source = source with { AbsolutePath = path, Video = info.Video, Audio = info.Audio, DurationSeconds = info.DurationSeconds };
            var cached = await RecordingTranscriptCache.ReadAsync(key, token);
            if (disposed || !ReferenceEquals(original, ViewModel.Project)) return;
            if (cached is not null && await CommitAsync(cached, token))
            {
                RevealRecordingStart();
                return;
            }
            if (disposed || !ReferenceEquals(original, ViewModel.Project)) return;
            pendingRecording = source;
            var job = new TranscriptionDialog(owner, ViewModel, source, local, async (transcript, jobToken) =>
            {
                using var linked = CancellationTokenSource.CreateLinkedTokenSource(token, jobToken);
                if (await CommitAsync(transcript, linked.Token)) RevealRecordingStart();
            }, progress =>
            {
                recordingProgress = progress;
                agentChat?.Refresh();
                if (recordingProgressText is not null) recordingProgressText.Text = $"{ProjectClock.Label(source)} · {progress}";
            });
            recordingTranscription = job;
            job.Dismissed += (_, _) =>
            {
                pendingRecording = null;
                recordingProgress = null;
                recordingTranscription = null;
                RefreshSelectorBar();
                agentChat?.Refresh();
            };
            await job.ShowAsync();

            Task<bool> CommitAsync(Transcript transcript, CancellationToken ct) => ViewModel.AddSpokenRecordingAsync(source, transcript,
                (project, command, matchToken) => RecordingLevelMatch.MatchOnAddAsync(project, command, App.Services.Projects,
                    owner.ProjectPath ?? path, matchToken), ct);
        }
        finally
        {
            readingRecording = false;
            RefreshSelectorBar();
        }
    }

    internal void LocateRecording(string key) => LocateRecording(key, fromExport: false);

    private void LocateExportMedia(string key) => LocateRecording(key, fromExport: true);

    private void LocateRecording(string key, bool fromExport) => _ = RunAsync(async () =>
    {
        if (!fromExport && !ViewModel.RecordingOffersLocate(key)) return;
        if (ViewModel.RecordingReference(key) is not { } source) return;
        if (key == ViewModel.Project.Media.Source.ContentKey) { await LocateAsync(); return; }
        if (await PickRecordingFileAsync() is not { } path) return;
        var primary = MediaPath ?? ViewModel.Project.Media.Source.AbsolutePath;
        await ViewModel.LocateRecordingAsync(App.Services.Projects, source, path, owner.ProjectPath ?? primary, primary, lifetime.Token);
    }, "Locate recording");


    internal void TranscribeCompanion(MediaReference source)
    {
        if (ViewModel.ResolvedRecordingPath(source) is { } path) StartRecordingImport(path, source, local: true);
    }
}
