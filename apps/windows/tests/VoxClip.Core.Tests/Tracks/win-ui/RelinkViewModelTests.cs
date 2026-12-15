#if WIN_UI_TESTS
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Project;
using Xunit;

namespace VoxClip.Ui.Tests;

public sealed class RelinkViewModelTests
{
    private static Project Fixture() => ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(
        Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR")!, "fixtures", "projects", "interview-take.voxclip")));

    [Theory]
    [InlineData(false, true)]
    [InlineData(true, true)]
    [InlineData(true, false)]
    public async Task MatchOrExplicitConfirmationSavesExactlyOnce(bool different, bool confirmed)
    {
        var original = Fixture();
        var model = new EditorViewModel(original);
        var preview = new MediaInfo("original.LRF", original.Media.Source.DurationSeconds, null, null, new(16, 9), null, null, false, 0, 0, 0);
        model.SetImportPreview(original.Media.Source.ContentKey, preview);
        Assert.Same(preview, model.ImportPreviewFor(original));
        model.SetMediaUnavailable(true);
        var store = new Store(different);
        var picks = new Queue<string?>(["chosen.mp4", null]);
        var confirmations = 0;
        var result = await model.RelinkAsync(store, "project.voxclip", () => Task.FromResult(picks.Dequeue()),
            selected => Task.FromResult(new MediaInfo(selected, original.Media.Source.DurationSeconds, null, null, new(16, 9), null, null, false, 0, 0, 0)),
            () => { confirmations++; return Task.FromResult(confirmed); }, TestContext.Current.CancellationToken);
        Assert.Equal(!different || confirmed, result);
        Assert.Equal(result ? 1 : 0, store.Saves);
        Assert.Equal(different ? 1 : 0, confirmations);
        Assert.Equal(!result, model.IsReadOnly);
        Assert.Same(original.Transcript, model.Project.Transcript);
        Assert.Equal(original.Edits, model.Project.Edits);
        Assert.Equal(result ? "chosen.mp4" : original.Media.Source.AbsolutePath, model.Project.Media.Source.AbsolutePath);
        Assert.Equal("Locate the video to export.", model.ExportBlocked(false, true, null));
        Assert.Same(different && confirmed ? null : preview, model.ImportPreviewFor(model.Project));
        Assert.Same(different && confirmed ? null : preview, model.ImportPreviewFor(original));
    }

    [Fact]
    public void IgnoresPreviewFromAnotherOriginal()
    {
        var project = Fixture();
        var model = new EditorViewModel(project);
        var preview = new MediaInfo("other.LRF", project.Media.Source.DurationSeconds, null, null, new(16, 9), null, null, false, 0, 0, 0);
        model.SetImportPreview("another-original", preview);
        Assert.Null(model.ImportPreviewFor(project));
        model.SetImportPreview(project.Media.Source.ContentKey, preview);
        var other = project with { Media = new(project.Media.Source with { ContentKey = "another-original" }) };
        Assert.Null(model.ImportPreviewFor(other));
    }

    [Fact]
    public async Task CancelKeepsReadOnlyAndDoesNotSave()
    {
        var model = new EditorViewModel(Fixture());
        model.SetMediaUnavailable(true);
        var store = new Store(false);
        Assert.False(await model.RelinkAsync(store, "project.voxclip", () => Task.FromResult<string?>(null),
            _ => throw new InvalidOperationException(), () => throw new InvalidOperationException(), TestContext.Current.CancellationToken));
        Assert.True(model.IsReadOnly);
        Assert.Equal(0, store.Saves);
        Assert.False(model.Apply(new EditOperation.CutFillers()));
    }

    /// <summary>A relink's store. <paramref name="whileSaving"/> runs inside the relink's own save, as a change made while
    /// that write is awaited (r24 D1).</summary>
    internal sealed class Store(bool different, Action? whileSaving = null) : IProjectStore
    {
        public int Saves { get; private set; }
        public Task SaveAsync(Project project, string path, CancellationToken ct) { Saves++; whileSaving?.Invoke(); return Task.CompletedTask; }
        public Task<ProjectRelinkResult> RelinkAsync(Project project, string mediaPath, MediaInfo probe, bool confirmedDifferent, CancellationToken ct) =>
            Task.FromResult(different && !confirmedDifferent ? new ProjectRelinkResult(RelinkDecision.NeedsConfirmation, null)
                : new(different ? RelinkDecision.Different : RelinkDecision.Match, project with { Media = new(project.Media.Source with
                {
                    AbsolutePath = mediaPath,
                    ContentKey = different ? "replacement-content" : project.Media.Source.ContentKey
                }) }));
        public Task<ProjectOpenResult> LoadAsync(string path, CancellationToken ct) => throw new NotSupportedException();
        public Task<string?> ResolveMediaAsync(MediaReference source, string projectPath, CancellationToken ct) => throw new NotSupportedException();
        public Task<RecordingMediaResolution> ResolveRecordingAsync(MediaReference source, string projectPath, string? primaryPath, CancellationToken ct,
            Func<MediaReference, string, CancellationToken, Task<RecordingMediaResolution>>? check = null) => throw new NotSupportedException();
        public Task<RecordingMediaResolution> CheckRecordingAsync(MediaReference source, string path, CancellationToken ct) => throw new NotSupportedException();
        public Task<string> ComputeContentKeyAsync(string mediaPath, IProgress<double>? progress, CancellationToken ct) => throw new NotSupportedException();
    }
}
#endif
