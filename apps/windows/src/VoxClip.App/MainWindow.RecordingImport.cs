using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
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
    private sealed record ImportedRecording(MediaInfo? Preview);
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
        if (importingRecordingFolder || App.Restart.IsPreparing) return;
        importingRecordingFolder = true;
        try
        {
            var status = Ui.Text("Reading recordings…");
            var list = Ui.Stack(8);
            list.Children.Add(status);
            var dialog = new ContentDialog
            {
                XamlRoot = Root.XamlRoot, Title = Path.GetFileName(Path.TrimEndingDirectorySeparator(folder)),
                Content = new ScrollViewer { Content = list, MaxHeight = 400 },
                PrimaryButtonText = "Copy and open", SecondaryButtonText = "Open in place", CloseButtonText = "Cancel",
                IsPrimaryButtonEnabled = false, IsSecondaryButtonEnabled = false, DefaultButton = ContentDialogButton.Primary
            };
            using var scanning = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
            dialog.Closed += (_, _) => scanning.Cancel();
            var showing = dialog.ShowAsync();
            var rows = new List<(FolderRecording Recording, CheckBox Choice, Image Poster)>();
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
                    var title = $"{Path.GetFileName(recording.Original.Path)} · {time}";
                    var row = Ui.Stack(8);
                    row.Orientation = Orientation.Horizontal;
                    row.Children.Add(poster);
                    row.Children.Add(Ui.Text(title));
                    var choice = new CheckBox { Content = row, IsChecked = true };
                    Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(choice, title);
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
            catch
            {
                dialog.Hide();
                await showing;
                throw;
            }
            var choiceResult = await showing;
            scanning.Cancel();
            await thumbnails;
            if (choiceResult == ContentDialogResult.None) return;
            var destination = choiceResult == ContentDialogResult.Primary
                ? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyVideos), "VoxClip", "Received") : null;
            await ImportSelectedRecordingsAsync(rows.Where(row => row.Choice.IsChecked == true).Select(row => row.Recording), destination);

            void UpdateSelection() => dialog.IsPrimaryButtonEnabled = dialog.IsSecondaryButtonEnabled = rows.Any(row => row.Choice.IsChecked == true);
        }
        finally { importingRecordingFolder = false; }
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
        var progress = new ContentDialog { XamlRoot = Root.XamlRoot, Title = "Import recordings", Content = status, CloseButtonText = "Stop" };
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
                var transcriptTask = RecordingImportSpeech.TryTranscribeAsync(recording.Preview, ct);
                var originalTask = Task.Run(async () =>
                {
                    var fingerprint = await RecordingFolder.FingerprintAsync(recording.Original.Path, ct);
                    return seen.Add(fingerprint) ? await RecordingFolder.PrepareOriginalAsync(recording, fingerprint, destination, App.Services.Projects, ct) : null;
                }, ct);
                try
                {
                    await Task.WhenAll(originalTask, transcriptTask);
                    if (await originalTask is not { } source) continue;
                    var target = Path.ChangeExtension(source.AbsolutePath, ".voxclip");
                    if (File.Exists(target) && await ExistingImportAsync(target, source, ct)) { first ??= target; continue; }
                    var project = ProjectFactory.Create(source, Path.GetFileNameWithoutExtension(recording.Original.Path));
                    if (await transcriptTask is { } transcript) project = ProjectStore.ReplaceTranscript(project, transcript);
                    target = ProjectFactory.AvailablePath(target);
                    try { await App.Services.Projects.SaveAsync(project, target, ct); }
                    catch (UnauthorizedAccessException)
                    {
                        target = Path.Combine(App.Services.Data.Autosave, project.Id + ".voxclip");
                        await App.Services.Projects.SaveAsync(project, target, ct);
                    }
                    folderImports[target] = new(recording.Preview);
                    await App.Services.RememberAsync(target, ct);
                    first ??= target;
                }
                catch (Exception error) when (error is not OperationCanceledException and not OutOfMemoryException) { failure ??= error; }
            }
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        finally { if (!closed) progress.Hide(); await showing; }
        if (first is not null && !lifetime.IsCancellationRequested) await OpenPathAsync(first, ShellPath.ImportVideo);
        if (failure is not null) ShowError(failure, "Import recordings");
    }

    private static async Task<bool> ExistingImportAsync(string path, MediaReference source, CancellationToken ct)
    {
        try
        {
            var existing = await App.Services.Projects.LoadAsync(path, ct);
            return existing.ResolvedMediaPath is { } original && StringComparer.OrdinalIgnoreCase.Equals(original, source.AbsolutePath)
                && existing.Project.Media.Source.RecordingHash == source.RecordingHash;
        }
        catch (Exception error) when (error is VoxClipException or IOException or UnauthorizedAccessException) { return false; }
    }
}
