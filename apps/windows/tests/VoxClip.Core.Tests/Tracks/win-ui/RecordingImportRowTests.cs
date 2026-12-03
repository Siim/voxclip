#if WIN_UI_TESTS
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Tests.Tracks.WinUi;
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

    [Fact]
    public async Task UnopenedSecondImportAlreadyHasRetakeCutsAfterRestart()
    {
        await SaveRetakeImportAsync("first");
        var saved = await SaveRetakeImportAsync("second");

        var reopened = await new ProjectStore().LoadAsync(saved.Path, Ct);
        var editor = new EditorViewModel(reopened.Project);

        Assert.Equal(["word1", "word2", "word3", "word4", "word5"], editor.Project.Edits.CutWordIds);
        Assert.True(editor.ShowsSpokenRetakeReview);
        Assert.False(editor.CanUndo);
        Assert.True(editor.CanUndoSpokenRetakes);
        editor.UndoSpokenRetakes();
        Assert.Empty(editor.Project.Edits.CutWordIds);
        Assert.Null(editor.Project.PendingSpokenRetakes);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task CopyOnlyFolderImportReviewsItsFirstTranscriptOnce(bool hasSessionImport)
    {
        var (project, transcript, path) = await CreateRetakeImportAsync("copy-only");
        var saved = await RecordingImportRow.SaveNewAsync(project, null, null, path, root, projects, Ct);
        var loaded = (await new ProjectStore().LoadAsync(saved.Path, Ct)).Project;
        Assert.True(loaded.NeedsFirstTranscription);
        var editor = new EditorViewModel(loaded, newVideoImport: hasSessionImport);

        editor.SetTranscript(transcript);

        Assert.False(editor.Project.NeedsFirstTranscription);
        Assert.True(editor.ShowsSpokenRetakeReview);
        Assert.Equal(["word1", "word2", "word3", "word4", "word5"], editor.Project.Edits.CutWordIds);
        editor.UndoSpokenRetakes();
        editor.SetTranscript(transcript with { Words = transcript.Words.Select(word => word.Id == "word0" ? word with { Text = "Second take." } : word).ToArray() });
        Assert.False(editor.ShowsSpokenRetakeReview);
        Assert.Empty(editor.Project.Edits.CutWordIds);
    }

    [Theory]
    [InlineData("project")]
    [InlineData("source")]
    [InlineData("transcript")]
    [InlineData("wordsSameRawKey")]
    [InlineData("editSameRawKey")]
    public async Task FileAtSamePathMustMatchSavedRevisionForReviewAndAutoStart(string replacementKind)
    {
        var saved = await SaveRetakeImportAsync("replaced");
        var savedOpen = await projects.LoadAsync(saved.Path, Ct);
        var original = savedOpen.Project;
        Assert.Same(saved, saved.ForOpen(savedOpen));
        var replacement = replacementKind switch
        {
            "project" => original with { Id = Guid.NewGuid().ToString() },
            "source" => original with { Media = original.Media with { Source = original.Media.Source with { ContentKey = new string('a', 64) } } },
            "transcript" => original with { Transcript = original.Transcript! with { RawKey = new string('b', 64) } },
            "wordsSameRawKey" => original with { Transcript = original.Transcript! with { Words = original.Transcript.Words.Select(word => word.Id == "word0" ? word with { Text = "Different" } : word).ToArray() } },
            "editSameRawKey" => original with { Title = "Another revision" },
            _ => throw new ArgumentOutOfRangeException(nameof(replacementKind))
        };
        await File.WriteAllTextAsync(saved.Path, ProjectSerialization.Serialize(replacement), Ct);

        var reopened = await projects.LoadAsync(saved.Path, Ct);
        var folderImport = saved.ForOpen(reopened);
        var editor = new EditorViewModel(reopened.Project);
        editor.RestoreFolderImportRetakeReview(folderImport?.Retakes);

        Assert.Null(folderImport);
        Assert.True(editor.ShowsSpokenRetakeReview);
        Assert.False(editor.CanUndo);
        Assert.Same(reopened.Project, editor.Project);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task SameSessionFolderOpenSeedsOneUndoStepWithoutRescanning(bool claudeMode)
    {
        var saved = await SaveRetakeImportAsync("opened");
        var opened = await projects.LoadAsync(saved.Path, Ct);
        var loaded = opened.Project;
        var editor = new EditorViewModel(loaded);
        if (claudeMode) editor.ClaudeMode.Services = new ClaudeModeTests.Claude().Services(editor);

        editor.RestoreFolderImportRetakeReview(saved.ForOpen(opened)?.Retakes);
        editor.RestoreFolderImportRetakeReview(saved.ForOpen(opened)?.Retakes);

        if (!claudeMode) Assert.Same(loaded, editor.Project);
        Assert.Equal(claudeMode, editor.IsDirty);
        Assert.Equal(!claudeMode, editor.ShowsSpokenRetakeReview);
        Assert.Equal("Cut spoken retakes", editor.UndoActionName);
        editor.Undo();
        Assert.Empty(editor.Project.Edits.CutWordIds);
        Assert.False(editor.CanUndo);
        Assert.True(editor.IsDirty);
        Assert.Equal(!claudeMode, editor.ShowsSpokenRetakeUndoReason);
        editor.Redo();
        Assert.Equal(loaded.Edits.CutWordIds, editor.Project.Edits.CutWordIds);
        Assert.True(editor.IsDirty);
        if (claudeMode) return;

        Assert.True(editor.Apply(new EditOperation.SetWordCuts(["word0"], true)));
        Assert.True(editor.Apply(new EditOperation.Correct("word8", "better ending.")));
        editor.UndoSpokenRetakes();
        string[] remaining = ["word0", .. loaded.Edits.CutWordIds];
        Assert.Equivalent(remaining, editor.Project.Edits.CutWordIds, strict: true);
        Assert.Equal("better ending.", editor.Project.Edits.Corrections["word8"]);
        Assert.Equal("These cuts have already been undone.", editor.SpokenRetakeUndoReason);
        editor.KeepSpokenRetakes();
        Assert.False(editor.ShowsSpokenRetakeReview);

        await projects.SaveAsync(editor.Project, saved.Path, Ct);
        var reopened = new EditorViewModel((await new ProjectStore().LoadAsync(saved.Path, Ct)).Project);
        Assert.Equivalent(remaining, reopened.Project.Edits.CutWordIds, strict: true);
        Assert.False(reopened.ShowsSpokenRetakeReview);
        Assert.False(reopened.CanUndo);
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

    private async Task<RecordingImportRow.SavedImport> SaveRetakeImportAsync(string name)
    {
        var (project, transcript, path) = await CreateRetakeImportAsync(name);
        return await RecordingImportRow.SaveNewAsync(project, transcript, null, path, root, projects, Ct);
    }

    private async Task<(Project Project, Transcript Transcript, string Path)> CreateRetakeImportAsync(string name)
    {
        var sourcePath = Path.Combine(root, name + ".mp4");
        await File.WriteAllTextAsync(sourcePath, name, Ct);
        var contentKey = await projects.ComputeContentKeyAsync(sourcePath, null, Ct);
        var template = await LoadTemplateAsync();
        var source = new MediaReference(sourcePath, Path.GetFileName(sourcePath), new FileInfo(sourcePath).Length, 30, contentKey, null, new(48000, 1));
        var project = template with { Id = Guid.NewGuid().ToString(), Transcript = null, Media = new(source) };
        string[] text = ["Intro.", "discarded", "cobalt", "lanterns—", "Cut", "this.", "cobalt", "lanterns", "kept."];
        var transcript = template.Transcript! with { Words = text.Select((word, index) => new TimedWord($"word{index}", word, WordKind.Word,
            index + 1, index + 1.4, null, null, null, null, TimingSource.Native)).ToArray(), DurationSeconds = 30 };
        return (project, transcript, Path.ChangeExtension(sourcePath, ".voxclip"));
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
