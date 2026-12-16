using System.Text.Json;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class ProjectSummaryStoreTests
{
    private static JsonDocument Cases() => FixtureLoader.ReadJson(Path.Combine("fixtures", "project-groups", "summary-store-cases.json"));

    private static ProjectSummary Summary(JsonElement item) => item.Deserialize(ProjectSummaryJsonContext.Default.ProjectSummary)!;

    [Fact]
    public async Task MissingOrCorruptStartsEmptyAndCanRecover()
    {
        using var vectors = Cases();
        var ct = TestContext.Current.CancellationToken;
        var other = Summary(vectors.RootElement.GetProperty("other"));
        foreach (var fallback in vectors.RootElement.GetProperty("fallbacks").EnumerateArray())
        {
            using var storage = new TestStorage();
            using var file = new ProjectSummaryFile(storage.Root);
            if (fallback.GetString() is { } content)
                await File.WriteAllTextAsync(storage.PathFor("project-summaries.json"), content, ct);
            var empty = await file.LoadAsync(ct);
            Assert.Empty(empty.Projects);
            Assert.Equal(ProjectsPanelViewMode.Library, empty.ViewMode);
            await file.UpdateAsync(store => store.RecordSave(other), ct);
            var recovered = await file.LoadAsync(ct);
            Assert.Equal(other, Assert.Single(recovered.Projects).Value);
            Assert.Equal(ProjectsPanelViewMode.Library, recovered.ViewMode);
        }
    }

    [Fact]
    public async Task ReplaceAtomicallyWithoutEditingProjectOrInventingOpens()
    {
        using var vectors = Cases();
        var data = vectors.RootElement;
        var ct = TestContext.Current.CancellationToken;
        using var storage = new TestStorage();
        using var file = new ProjectSummaryFile(storage.Root);
        var project = storage.PathFor("cut.voxclip");
        var index = storage.PathFor("project-summaries.json");
        await File.WriteAllTextAsync(project, "untouched", ct);
        var seed = data.GetProperty("seed").GetRawText();
        await File.WriteAllTextAsync(index, seed, ct);
        var first = (await file.LoadAsync(ct)).Projects["cut"];
        Assert.Equal("posters/cut.jpg", first.PosterPath);
        Assert.True(first.HasAIVoice);
        var saved = Summary(data.GetProperty("saved"));
        var closed = Summary(data.GetProperty("closed"));
        var other = Summary(data.GetProperty("other"));
        var opened = data.GetProperty("openedAt").GetDateTimeOffset();
        using (var previous = new StreamReader(new FileStream(index, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)))
        {
            await file.UpdateAsync(store => store.RecordSave(saved), ct);
            Assert.Equal(seed, await previous.ReadToEndAsync(ct));
        }
        Assert.Equal(saved with { LastOpenedAt = first.LastOpenedAt }, (await file.LoadAsync(ct)).Projects["cut"]);
        await file.UpdateAsync(store => store.RecordOpen(saved, opened), ct);
        await file.UpdateAsync(store => store.RecordClose(closed), ct);
        await file.UpdateAsync(store => store.RecordOpen(other, opened), ct);
        using var second = new ProjectSummaryFile(storage.Root);
        var reopened = await second.LoadAsync(ct);
        Assert.Equal(2, reopened.Projects.Count);
        Assert.Equal(closed with { LastOpenedAt = opened }, reopened.Projects["cut"]);
        Assert.Equal(other with { LastOpenedAt = opened }, reopened.Projects["other"]);
        Assert.Equal(ProjectsPanelViewMode.Activity, reopened.ViewMode);
        var retain = data.GetProperty("retain").EnumerateArray().Select(item => item.GetString()!).ToHashSet(StringComparer.Ordinal);
        await file.UpdateAsync(store =>
        {
            store.Prune(retain);
            store.ViewMode = ProjectsPanelViewMode.Library;
        }, ct);
        var pruned = await file.LoadAsync(ct);
        Assert.Equal(reopened.Projects["other"], Assert.Single(pruned.Projects).Value);
        Assert.Equal(ProjectsPanelViewMode.Library, pruned.ViewMode);
        Assert.Equal("untouched", await File.ReadAllTextAsync(project, ct));
    }
}
