#if WIN_UI_TESTS
using VoxClip.App.Services;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.Project;
using VoxClip.Media.Pipeline;
using Xunit;

namespace VoxClip.Ui.Tests;

public sealed class RecordingImportRowTests : IDisposable
{
    private readonly string root = Directory.CreateTempSubdirectory("voxclip-import-").FullName;
    private readonly ProjectStore projects = new();
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public void PreviewOpenAndFingerprintRunOffTheDispatcher()
    {
        var shared = Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR")!;
        var source = File.ReadAllText(Path.Combine(shared, "../apps/windows/src/VoxClip.WinUI/Services/RecordingImportSpeech.cs"));
        Assert.Contains("Task.Run(() => ExtractAsync(preview, ct), ct)", source);
        var worker = source.Split("private static async Task<PreviewAudio?> ExtractAsync(", StringSplitOptions.None)[1]
            .Split("internal static async Task<Transcript?> TryTranscribeAsync(", StringSplitOptions.None)[0];
        Assert.Contains("File.OpenRead(preview.Path)", worker);
        Assert.Contains("ComputeContentKeyAsync(preview.Path", worker);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task FindsExistingProjectAtFallbackPath(bool readOnlyCard)
    {
        var recording = await CreateRecordingAsync();
        var autosave = Directory.CreateDirectory(Path.Combine(root, "Autosave")).FullName;
        var source = await RecordingFolder.PrepareOriginalAsync(recording,
            await RecordingFolder.FingerprintAsync(recording.Original.Path, Ct), null, projects, Ct);
        var fallback = readOnlyCard ? Path.Combine(autosave, "saved.voxclip") : Path.Combine(root, "take 2.voxclip");
        if (!readOnlyCard) await SaveProjectAsync(Path.Combine(root, "take.voxclip"), source with { RecordingHash = new string('0', 64) });
        await SaveProjectAsync(fallback, source);

        var result = await RecordingImportRow.PrepareAsync(recording, null, autosave, [], [], projects,
            (_, _) => Task.FromResult<Transcript?>(null), Ct);

        Assert.Equal(fallback, result?.ExistingProject);
    }

    [Fact]
    public async Task CopyImportReusesProjectForRenamedRecordingWithoutWaitingForPreview()
    {
        var recording = await CreateRecordingAsync();
        var destination = Directory.CreateDirectory(Path.Combine(root, "Received")).FullName;
        var fingerprint = await RecordingFolder.FingerprintAsync(recording.Original.Path, Ct);
        var renamed = recording with { Original = recording.Original with { Path = Path.Combine(root, "earlier-name.mp4") } };
        File.Move(recording.Original.Path, renamed.Original.Path);
        var source = await RecordingFolder.PrepareOriginalAsync(renamed, fingerprint, destination, projects, Ct);
        var existing = Path.ChangeExtension(source.AbsolutePath, ".voxclip");
        await SaveProjectAsync(existing, source);
        File.Move(renamed.Original.Path, recording.Original.Path);
        var pendingPreview = new TaskCompletionSource<Transcript?>(TaskCreationOptions.RunContinuationsAsynchronously);
        CancellationToken previewToken = default;

        try
        {
            var result = await RecordingImportRow.PrepareAsync(recording, destination, Path.Combine(root, "Autosave"), [], [], projects,
                (_, token) => { previewToken = token; return pendingPreview.Task; }, Ct).WaitAsync(TimeSpan.FromSeconds(3), Ct);
            Assert.Equal(existing, result?.ExistingProject);
            Assert.True(previewToken.IsCancellationRequested);
        }
        finally { pendingPreview.TrySetResult(null); }
    }

    [Fact]
    public async Task NewRecordingProjectPersistsFullFingerprint()
    {
        var recording = await CreateRecordingAsync();
        var fingerprint = await RecordingFolder.FingerprintAsync(recording.Original.Path, Ct);
        var source = await RecordingFolder.PrepareOriginalAsync(recording, fingerprint, null, projects, Ct);
        var path = Path.Combine(root, "new.voxclip");
        var project = await LoadTemplateAsync();
        Assert.Equal(1, project.SchemaVersion);

        await projects.SaveAsync(project with { Media = new(source) }, path, Ct);

        Assert.Equal(fingerprint, (await projects.LoadAsync(path, Ct)).Project.Media.Source.RecordingHash);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task OriginalPreparationFailureCancelsPreviewWithoutWaiting(bool fingerprintFails)
    {
        var recording = await CreateRecordingAsync();
        var pendingPreview = new TaskCompletionSource<Transcript?>(TaskCreationOptions.RunContinuationsAsynchronously);
        var previewStarted = new TaskCompletionSource<CancellationToken>(TaskCreationOptions.RunContinuationsAsynchronously);
        if (fingerprintFails) File.Delete(recording.Original.Path);
        var destination = fingerprintFails ? null : recording.Original.Path;
        var preparing = RecordingImportRow.PrepareAsync(recording, destination, Path.Combine(root, "Autosave"), [], [], projects,
            (_, token) => { previewStarted.SetResult(token); return pendingPreview.Task; }, Ct);

        try
        {
            var previewToken = await previewStarted.Task.WaitAsync(TimeSpan.FromSeconds(3), Ct);
            await Assert.ThrowsAnyAsync<IOException>(() => preparing.WaitAsync(TimeSpan.FromSeconds(3), Ct));
            Assert.True(previewToken.IsCancellationRequested);
            Assert.False(Ct.IsCancellationRequested);
            Assert.False(pendingPreview.Task.IsCompleted);
        }
        finally
        {
            pendingPreview.TrySetResult(null);
            try { await preparing; }
            catch (IOException) { }
        }
    }

    private async Task<FolderRecording> CreateRecordingAsync()
    {
        var path = Path.Combine(root, "take.mp4");
        await File.WriteAllTextAsync(path, "original bytes", Ct);
        var file = new FileInfo(path);
        var original = new MediaInfo(path, 1, null, null, default, null, null, false, -1, -1, 0);
        return new(original, file.Length, file.LastWriteTimeUtc, original with { Path = Path.ChangeExtension(path, ".LRF") });
    }

    private async Task SaveProjectAsync(string path, MediaReference source)
    {
        var template = ContextDemoProject.UpgradeToV4(await LoadTemplateAsync());
        await projects.SaveAsync(template with { Media = new(source) }, path, Ct);
    }

    private static async Task<Project> LoadTemplateAsync()
    {
        var shared = Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR")!;
        return ProjectSerialization.Deserialize(await File.ReadAllTextAsync(Path.Combine(shared, "fixtures", "projects", "interview-take.voxclip"), Ct));
    }

    public void Dispose() => Directory.Delete(root, recursive: true);
}
#endif
