#if WIN_UI_TESTS
using System.Text.Json;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Project;
using Xunit;

namespace VoxClip.Ui.Tests;

/// <summary>A clip's scene goes with its clip and comes back with it (review 4b, 3): removing the clip takes the scene in
/// the same step, Undo and Redo move both, and what is saved and opened again is what the editor shows.</summary>
public sealed class SceneUndoTests
{
    private static string Scenes(Project project) =>
        string.Join("\n", project.Scenes.Select(scene => JsonSerializer.Serialize(scene)));

    [Fact]
    public async Task RemovingAClipTakesItsSceneAndUndoBringsItBack()
    {
        var ct = TestContext.Current.CancellationToken;
        var original = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(SharedResources.ResolveRoot(),
            "fixtures", "scenes", "v11-project.voxclip")));
        var golden = Scenes(original);
        Assert.Contains("\"clip-main\"", golden);
        var editor = new EditorViewModel(original, now: () => original.ModifiedAt);

        Assert.True(editor.Apply(new EditOperation.RemoveClip("clip-main")), editor.Notice);
        Assert.Empty(editor.Project.Scenes);
        editor.Undo();
        Assert.Equal(golden, Scenes(editor.Project));
        editor.Redo();
        Assert.Empty(editor.Project.Scenes);
        editor.Undo();
        Assert.Equal(golden, Scenes(editor.Project));

        // Saved and opened again: the scene as the editor has it.
        var directory = Directory.CreateTempSubdirectory("voxclip-scene-undo-");
        try
        {
            var path = Path.Combine(directory.FullName, "scene.voxclip");
            var store = new ProjectStore();
            await store.SaveAsync(editor.Project, path, ct);
            Assert.Equal(golden, Scenes((await store.LoadAsync(path, ct)).Project));
            editor.Redo();
            await store.SaveAsync(editor.Project, path, ct);
            Assert.Empty((await store.LoadAsync(path, ct)).Project.Scenes);
        }
        finally { directory.Delete(recursive: true); }
    }
}
#endif
