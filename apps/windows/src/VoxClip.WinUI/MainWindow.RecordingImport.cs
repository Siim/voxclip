using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using VoxClip.App.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Project;
using VoxClip.Media.Pipeline;
using VoxClip.Media.Thumbnails;
using Windows.Storage.Pickers;

namespace VoxClip.App;

public sealed partial class MainWindow
{
    private sealed record ImportedRecording(string OriginalContentKey, MediaInfo? Preview);
    private enum FolderImportChoice { Cancel, Copy, OpenInPlace }
    private readonly Dictionary<string, ImportedRecording> folderImports = new(StringComparer.OrdinalIgnoreCase);
    private bool importingRecordingFolder;

    internal static string? FindDjiCard(CancellationToken ct)
    {
        foreach (var drive in DriveInfo.GetDrives())
        {
            ct.ThrowIfCancellationRequested();
            try
            {
                if (drive.DriveType is not (DriveType.Removable or DriveType.Fixed) || !drive.IsReady) continue;
                var dcim = Path.Combine(drive.RootDirectory.FullName, "DCIM");
                if (Directory.Exists(dcim) && Directory.EnumerateDirectories(dcim).Any(path =>
                    Path.GetFileName(path) is ['D' or 'd', 'J' or 'j', 'I' or 'i', '_', >= '0' and <= '9', >= '0' and <= '9', >= '0' and <= '9']))
                    return dcim;
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException) { }
        }
        return null;
    }

    internal async Task ChooseRecordingFolderAsync()
    {
        if (importingRecordingFolder || !home.ViewModel.CanChooseStartFile) return;
        try
        {
            var picker = new FolderPicker();
            picker.FileTypeFilter.Add("*");
            WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
            if (await picker.PickSingleFolderAsync() is { } folder) await ImportRecordingFolderAsync(folder.Path);
        }
        catch (Exception error) { ShowError(error, "Import folder"); }
    }

    internal async Task ImportRecordingFolderAsync(string folder)
    {
        if (importingRecordingFolder || App.Restart.IsPreparing || home.ViewModel.IsImporting) return;
        if (ContentFrame.Content is not Pages.HomePage) ShowHome(ShellPath.SidebarHome);
        if (ContentFrame.Content is not Pages.HomePage) return;
        importingRecordingFolder = true;
        using var scanning = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        var result = new TaskCompletionSource<(FolderImportChoice Choice, FolderRecording[] Recordings)>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var cancelResult = scanning.Token.Register(() => result.TrySetResult((FolderImportChoice.Cancel, [])));
        var previousFocus = FocusManager.GetFocusedElement(Root.XamlRoot) as Control;
        void CancelOnLeave(object sender, RoutedEventArgs args) => scanning.Cancel();
        home.Unloaded += CancelOnLeave;
        try
        {
            var status = Ui.Text("Reading recordings…");
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetLiveSetting(status, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
            var list = Ui.Stack(8);
            var title = Path.GetFileName(Path.TrimEndingDirectorySeparator(folder));
            var heading = Ui.Text(string.IsNullOrEmpty(title) ? folder : title);
            heading.TextWrapping = TextWrapping.Wrap;
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetHeadingLevel(heading, Microsoft.UI.Xaml.Automation.Peers.AutomationHeadingLevel.Level2);
            var copy = new Button { Content = "Copy and open", IsEnabled = false };
            var open = new Button { Content = "Open in place", IsEnabled = false };
            var cancel = new Button { Content = "Cancel" };
            var rows = new List<(FolderRecording Recording, CheckBox Choice, Image Poster)>();
            copy.Click += (_, _) => Complete(FolderImportChoice.Copy);
            open.Click += (_, _) => Complete(FolderImportChoice.OpenInPlace);
            cancel.Click += (_, _) => Complete(FolderImportChoice.Cancel);
            var actions = Ui.Stack(8);
            actions.Orientation = Orientation.Horizontal;
            actions.Children.Add(copy);
            actions.Children.Add(open);
            actions.Children.Add(cancel);
            var panel = Ui.Stack(8);
            panel.Children.Add(heading);
            panel.Children.Add(status);
            panel.Children.Add(new ScrollViewer { Content = list, MaxHeight = 320 });
            panel.Children.Add(actions);
            home.SetRecordingPicker(panel);
            cancel.Focus(FocusState.Programmatic);
            Task thumbnails = Task.CompletedTask;
            try
            {
                var recordings = await RecordingFolder.ScanAsync(folder, new FfmpegMediaProbe(), scanning.Token);
                scanning.Token.ThrowIfCancellationRequested();
                status.Text = recordings.Count == 0 ? "No supported recordings found. VoxClip can import MOV, MP4 and M4V." : "Pick recordings";
                foreach (var recording in recordings)
                {
                    var poster = new Image { Width = 64, Height = 36 };
                    var time = TimeSpan.FromSeconds(recording.Analysis.DurationSeconds).ToString(@"h\:mm\:ss");
                    var rowTitle = $"{Path.GetFileName(recording.Original.Path)} · {time}";
                    var row = Ui.Stack(8);
                    row.Orientation = Orientation.Horizontal;
                    row.Children.Add(poster);
                    row.Children.Add(Ui.Text(rowTitle));
                    var choice = new CheckBox { Content = row, IsChecked = true };
                    Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(choice, rowTitle);
                    rows.Add((recording, choice, poster));
                    list.Children.Add(choice);
                    choice.Checked += (_, _) => UpdateSelection();
                    choice.Unchecked += (_, _) => UpdateSelection();
                }
                UpdateSelection();
                thumbnails = LoadImportPostersAsync(rows, scanning.Token);
            }
            catch (OperationCanceledException) { }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException)
            {
                status.Text = "Couldn't read this folder. Check that the card is still connected.";
            }
            var (choiceResult, selected) = await result.Task;
            scanning.Cancel();
            await thumbnails;
            if (choiceResult == FolderImportChoice.Cancel || !home.IsLoaded || lifetime.IsCancellationRequested) return;
            var destination = choiceResult == FolderImportChoice.Copy
                ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyVideos), "VoxClip", "Received") : null;
            await ImportSelectedRecordingsAsync(selected, destination);

            void UpdateSelection() => copy.IsEnabled = open.IsEnabled = rows.Any(row => row.Choice.IsChecked == true);
            void Complete(FolderImportChoice choice)
            {
                FolderRecording[] selectedNow = choice == FolderImportChoice.Cancel ? [] : rows.Where(row => row.Choice.IsChecked == true).Select(row => row.Recording).ToArray();
                if (!result.TrySetResult((choice, selectedNow))) return;
                copy.IsEnabled = open.IsEnabled = cancel.IsEnabled = false;
                foreach (var row in rows) row.Choice.IsEnabled = false;
                scanning.Cancel();
            }
        }
        finally
        {
            scanning.Cancel();
            home.Unloaded -= CancelOnLeave;
            importingRecordingFolder = false;
            home.SetRecordingPicker(null);
            if (home.IsLoaded) previousFocus?.Focus(FocusState.Programmatic);
        }
    }

    private static async Task LoadImportPostersAsync(IEnumerable<(FolderRecording Recording, CheckBox Choice, Image Poster)> rows, CancellationToken ct)
    {
        foreach (var (recording, _, poster) in rows)
        {
            if (ct.IsCancellationRequested) return;
            try
            {
                var jpeg = await ReadAsync(recording.Analysis) ?? (recording.Preview is null ? null : await ReadAsync(recording.Original));
                if (jpeg is null || ct.IsCancellationRequested) continue;
                using var stream = new MemoryStream(jpeg);
                var bitmap = new BitmapImage();
                await bitmap.SetSourceAsync(stream.AsRandomAccessStream());
                if (!ct.IsCancellationRequested) poster.Source = bitmap;
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { return; }
            catch (Exception error) when (error is not OutOfMemoryException and not OperationCanceledException)
            {
                App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "project", $"action=Import thumbnail code={error.GetType().Name}");
            }
        }

        async Task<byte[]?> ReadAsync(MediaInfo media)
        {
            try { return await PosterFrames.ReadJpegAsync(media.Path, [0, Math.Min(0.5, media.DurationSeconds / 2)], media.Video!.RotationDegrees, 128, 72, ct); }
            catch (Exception error) when (error is VoxClipException or IOException or UnauthorizedAccessException) { return null; }
        }
    }

    private async Task ImportSelectedRecordingsAsync(IEnumerable<FolderRecording> selected, string? destination)
    {
        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        var ct = cancellation.Token;
        var status = Ui.Text(destination is null ? "Reading recordings…" : "Copying to this PC");
        var warning = new InfoBar { Severity = InfoBarSeverity.Warning, IsClosable = false };
        var content = Ui.Stack(8);
        content.Children.Add(status);
        content.Children.Add(warning);
        var progress = new ContentDialog { XamlRoot = Root.XamlRoot, Title = "Import recordings", Content = content, CloseButtonText = "Stop" };
        var closed = false;
        progress.Closed += (_, _) => { closed = true; cancellation.Cancel(); };
        var showing = progress.ShowAsync();
        string? first = null;
        Exception? failure = null;
        var seen = new HashSet<string>(StringComparer.Ordinal);
        try
        {
            foreach (var recording in selected)
            {
                ct.ThrowIfCancellationRequested();
                status.Text = $"{(destination is null ? "Reading recordings…" : "Copying to this PC")} · {Path.GetFileName(recording.Original.Path)}";
                try
                {
                    var prepared = await RecordingImportRow.PrepareAsync(recording, destination, App.Services.Data.Autosave,
                        App.Services.Get<string[]>("general.recentProjects", []), seen, App.Services.Projects, RecordingImportSpeech.TryTranscribeAsync, ct);
                    if (prepared?.ExistingProject is { } existing) { first ??= existing; continue; }
                    if (prepared?.Source is not { } source) continue;
                    var target = Path.ChangeExtension(source.AbsolutePath, ".voxclip");
                    var project = ProjectFactory.Create(source, Path.GetFileNameWithoutExtension(recording.Original.Path));
                    if (prepared.Transcript is { } transcript) project = ProjectStore.ReplaceTranscript(project, transcript);
                    target = ProjectFactory.AvailablePath(target);
                    try { await App.Services.Projects.SaveAsync(project, target, ct); }
                    catch (UnauthorizedAccessException)
                    {
                        target = Path.Combine(App.Services.Data.Autosave, project.Id + ".voxclip");
                        await App.Services.Projects.SaveAsync(project, target, ct);
                    }
                    folderImports[target] = new(source.ContentKey, recording.Preview);
                    await App.Services.RememberAsync(target, ct);
                    first ??= target;
                }
                catch (Exception error) when (error is not OperationCanceledException and not OutOfMemoryException)
                {
                    if (failure is not null) continue;
                    failure = error;
                    warning.Message = UiError.Describe(error, "Import recordings");
                    warning.IsOpen = warning.Message.Length > 0;
                }
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        finally { if (!closed) progress.Hide(); await showing; }
        if (failure is not null) ShowError(failure, "Import recordings");
        if (first is not null && !lifetime.IsCancellationRequested) await OpenPathAsync(first, ShellPath.ImportVideo);
    }
}
