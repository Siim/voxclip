#if WIN_UI_TESTS
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Settings;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Ui.Tests;

/// <summary>The clip style card on Windows (design §6.6): shown once when the project has clips, folded by a choice and
/// reopened from the status bar item; a choice is one undo step; a caption style the user picks fixes the clip style's
/// captions so no AI pick replaces it.</summary>
public sealed class ClipStyleViewModelTests
{
    private static string SharedRoot()
    {
        for (var directory = new DirectoryInfo(AppContext.BaseDirectory); directory is not null; directory = directory.Parent)
        {
            var path = Path.Combine(directory.FullName, "shared");
            if (File.Exists(Path.Combine(path, "data", "clip-styles.json"))) return path;
        }
        throw new DirectoryNotFoundException("shared");
    }

    [Fact]
    public void AcceptingDefaultKitRecordsItsSnapshotInOneUndo()
    {
        var (model, catalog, styles) = Open();
        var kit = StyleKit.Create("workshop", "Workshop", catalog.Find("auto").Style);
        model.ChooseClipStyle(kit.ClipStyle, styles, collapse: true, defaultKit: kit);
        Assert.Equal(kit, model.Project.StyleKit);
        Assert.True((kit with { Version = 2 }).IsNewerThan(model.Project.StyleKit));
        model.Undo();
        Assert.Null(model.Project.StyleKit);
        Assert.Null(model.Project.ClipStyle);
    }

    [Fact]
    public void DoneKeepsTheFallbackForAMalformedMigratedDefault()
    {
        var (model, catalog, styles) = Open();
        var directory = Directory.CreateTempSubdirectory();
        try
        {
            var fallback = catalog.Find("auto").Style;
            var library = new StyleKitLibrary(directory.FullName);
            library.Migrate(fallback);
            var file = Path.Combine(directory.FullName, "kits", $"{StyleKit.MigrationId}.json");
            var invalid = JsonNode.Parse(File.ReadAllText(file))!;
            invalid["clipStyle"]!["maxLengthSec"] = 4;
            var malformed = invalid.ToJsonString();
            File.WriteAllText(file, malformed);
            var shown = model.ReadStyleKitsForCard(() => library);
            Assert.Equal("Couldn't read the style kit: clipStyle.maxLengthSec.", shown.Error);
            model.ChooseClipStyle(fallback, styles, collapse: true, defaultKit: shown.Default);
            var reopened = false;
            model.SaveMigratedStyleKitForCard(shown.Default, fallback.SettingsDefault, () => { reopened = true; return library; });
            Assert.False(reopened);
            Assert.True(fallback.SameAs(Assert.IsType<ClipStyle>(model.Project.ClipStyle)));
            Assert.Null(model.Project.StyleKit);
            Assert.Equal(malformed, File.ReadAllText(file));
            Assert.Equal(shown.Error, model.ReadStyleKitsForCard(() => library).Error);
        }
        finally { directory.Delete(recursive: true); }
    }

    [Fact]
    public void StyleKitCaptionUpdatesAndUndoFollowTheSharedVector()
    {
        using var vectors = JsonDocument.Parse(FixtureLoader.ReadText("fixtures/agent-chat/style-kit-caption-updates.json"));
        foreach (var vector in vectors.RootElement.EnumerateArray())
        {
            var (model, catalog, styles) = Open();
            var clipId = Assert.IsType<string>(model.Project.Edits.ActiveClipId);
            var kit = StyleKit.Create("workshop", "Workshop", catalog.Find("auto").Style with { Captions = vector.GetProperty("before").GetString()! });
            Assert.True(model.ReplaceProject(kit.Applying(model.Project, styles), "Apply style kit"));
            Assert.Equal(vector.GetProperty("beforePin").GetString(), model.Project.ClipStyle?.CaptionPicks.GetValueOrDefault(clipId)?.StyleId);
            var latest = kit with { Version = 2, ClipStyle = kit.ClipStyle with { Captions = vector.GetProperty("after").GetString()! } };
            Assert.True(model.UpdateToLatestStyleKit(latest, styles));
            Assert.Equal(latest, model.Project.StyleKit);
            Assert.Equal(vector.GetProperty("afterPin").GetString(), model.Project.ClipStyle?.CaptionPicks.GetValueOrDefault(clipId)?.StyleId);
            model.Undo();
            Assert.Equal(kit, model.Project.StyleKit);
            Assert.Equal(vector.GetProperty("beforePin").GetString(), model.Project.ClipStyle?.CaptionPicks.GetValueOrDefault(clipId)?.StyleId);
        }
    }

    [Fact]
    public void UpdatingKitIsOnlyAvailableForANewerVersionAndUndoesTogether()
    {
        var (model, catalog, styles) = Open();
        var baseKit = StyleKit.Create("workshop", "Workshop", catalog.Find("auto").Style);
        Assert.True(model.ReplaceProject(baseKit.Applying(model.Project, styles), "Apply style kit"));
        Assert.False(model.UpdateToLatestStyleKit(baseKit, styles));
        var before = model.Project;
        var latest = baseKit with { Version = 2, ClipStyle = baseKit.ClipStyle with { Captions = "off" }, Look = "softSkin", TitleTemplateId = "title" };
        Assert.True(model.UpdateToLatestStyleKit(latest, styles));
        Assert.Equal("Updated captions and look. New title template applies to the next title.", model.StyleKitNotice);
        Assert.Equal("off", model.CaptionStyleId);
        Assert.Equal("softSkin", ClipControlsProject.Controls(model.Project.Edits.ActiveClipId, model.Project)?.ColorGrade?.Preset);
        Assert.Equal(before.ClipEffects, model.Project.ClipEffects);
        Assert.Equal(2, model.Project.StyleKit?.Version);
        Assert.Equal("auto", model.Project.ClipStyle?.Preset);
        model.Undo();
        Assert.Equal(1, model.Project.StyleKit?.Version);
        Assert.Equal(before.ClipControls, model.Project.ClipControls);
        Assert.Equal("auto", model.Project.ClipStyle?.Preset);
    }

    [Fact]
    public void KitLookUpdateWaitsForAnActiveClip()
    {
        var (model, catalog, styles) = Open();
        var kit = StyleKit.Create("workshop", "Workshop", catalog.Find("auto").Style);
        Assert.True(model.ReplaceProject(kit.Applying(model.Project, styles), "Apply style kit"));
        var latest = kit with { Version = 2, Look = "bw" };
        var clipId = model.Project.Edits.ActiveClipId;
        Assert.True(model.SetScope(null));
        Assert.Equal("Select a clip to update it", model.StyleKitUpdateBlockReason(latest));
        Assert.False(model.UpdateToLatestStyleKit(latest, styles));
        Assert.Equal(kit, model.Project.StyleKit);
        Assert.True(latest.IsNewerThan(model.Project.StyleKit));
        Assert.True(model.SetScope(clipId));
        Assert.True(model.UpdateToLatestStyleKit(latest, styles));
        Assert.Equal(latest, model.Project.StyleKit);
    }

    private static (EditorViewModel Model, ClipStyleCatalog Catalog, IReadOnlySet<string> Library) Open()
    {
        var root = SharedRoot();
        var project = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(root, "fixtures", "projects", "clip-from-long-take.voxclip")));
        var words = project.Transcript!.Words;
        ClipRange[] clips = [new("clip-a", words[0].Id, words[3].Id, "Hook", ClipOrigin.Manual, null, null, true),
                             new("clip-b", words[4].Id, words[8].Id, "Story", ClipOrigin.Manual, null, null, true)];
        var model = new EditorViewModel(project with { ClipStyle = null, Captions = project.Captions with { StyleId = "box-highlight" },
            Edits = project.Edits with { Clips = clips, ActiveClipId = "clip-b" } });
        return (model, ClipStyleCatalog.Load(root), CaptionStyleLibrary.Load(root).Styles.Select(style => style.Id).ToHashSet(StringComparer.Ordinal));
    }

    [Fact]
    public void TheCardShowsOnceFoldsOnAChoiceAndReopensFromTheStatusItem()
    {
        var (model, catalog, library) = Open();
        Assert.True(model.ShowsClipStyleCard);
        Assert.Null(ClipStyleCard.StatusText(model.Project, catalog));
        model.ChooseClipStyle(catalog.Find("auto").Style, library, collapse: true);
        Assert.False(model.ShowsClipStyleCard);
        Assert.Equal("Style: Auto · ≤60 s · 16:9+9:16", ClipStyleCard.StatusText(model.Project, catalog));
        Assert.True(model.CanUndo);
        model.ClipStyleReopened = true;
        Assert.True(model.ShowsClipStyleCard);
        model.ChooseClipStyle(catalog.Find("punchy").Style, library, collapse: true);
        Assert.Equal(("punch-in", false), (model.Project.Captions.StyleId, model.ShowsClipStyleCard));
        model.Undo();
        Assert.Equal(("auto", "box-highlight"), (model.Project.ClipStyle!.Preset, model.Project.Captions.StyleId));
    }

    [Fact]
    public void EachClipKeepsItsOwnStyleAndTheUsersChoiceIsTheActiveClipsPick()
    {
        var (model, catalog, library) = Open();
        var picks = new Dictionary<string, ClipCaptionPick> { ["clip-b"] = new("minimal", "Quiet story.") };
        model.ChooseClipStyle(catalog.Find("auto").Style.Recording(picks), library, collapse: true);
        // Claude's pick shows for clip-b; the project default stays (no more copying the pick into captions.styleId).
        Assert.Equal(("minimal", "box-highlight"), (model.CaptionStyleId, model.Project.Captions.StyleId));
        Assert.Equal("This clip: Minimal · Claude's pick", model.CaptionStyleSource(id => id == "minimal" ? "Minimal" : id));
        // The user's choice with clip-b active is clip-b's own, one undo step; clip-a and the default are unchanged.
        model.SetCaptionStyle("marker");
        Assert.Equal(("marker", "box-highlight", "auto"), (model.CaptionStyleId, model.Project.Captions.StyleId, model.Project.ClipStyle!.Captions));
        Assert.Equal("This clip: marker · your pick", model.CaptionStyleSource(id => id));
        Assert.Equal("box-highlight", ClipCaptionStyles.StyleId(model.Project, "clip-a"));
        Assert.True(model.SetScope("clip-a"));
        Assert.Equal(("box-highlight", "Project default"), (model.CaptionStyleId, model.CaptionStyleSource(id => id)));
        // With no clip active the choice changes the project default, which clips without a pick follow.
        Assert.True(model.SetScope(null));
        model.SetCaptionStyle("glow");
        Assert.Equal(("glow", "glow", "marker"), (ClipCaptionStyles.StyleId(model.Project, "clip-a"), model.Project.ClipStyle!.Captions, ClipCaptionStyles.StyleId(model.Project, "clip-b")));
        model.Undo();
        Assert.Equal(("box-highlight", "marker"), (model.Project.Captions.StyleId, ClipCaptionStyles.StyleId(model.Project, "clip-b")));
        model.Undo();
        Assert.Equal("minimal", ClipCaptionStyles.StyleId(model.Project, "clip-b"));
    }

    [Fact]
    public void ExportAllRoutesThreeClipsToThreeStylesAndFingerprintsEachClipsOwn()
    {
        var root = SharedRoot();
        var project = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(root, "fixtures", "projects", "clip-from-long-take.voxclip")));
        var words = project.Transcript!.Words;
        ClipRange[] clips = [new("clip-a", words[0].Id, words[2].Id, "Hook", ClipOrigin.Manual, null, null, true),
                             new("clip-b", words[3].Id, words[5].Id, "Story", ClipOrigin.Manual, null, null, true),
                             new("clip-c", words[6].Id, words[8].Id, "End", ClipOrigin.Manual, null, null, true)];
        var picks = new SortedDictionary<string, ClipCaptionPick>(StringComparer.Ordinal) { ["clip-a"] = new("punch-in", "Fast."), ["clip-b"] = new("minimal", "Calm.") };
        var model = new EditorViewModel(project with { ClipStyle = ClipStyleCatalog.Load(root).Find("auto").Style with { CaptionPicks = picks },
            Captions = project.Captions with { StyleId = "box-highlight" }, Edits = project.Edits with { Clips = clips, ActiveClipId = null } });
        var route = new ExportDialogRouting(model, null, ExportDialogRouting.Scopes(null).ToList().IndexOf(ExportScopeKind.AllClips), 0, 0, false, Path.GetTempPath(), "{clip}");
        Assert.Equal(3, route.Targets.Count);
        // Each routed job renders its own clip (EditorPage.SnapshotAsync resolves the scoped project's active clip).
        var styles = route.Targets.Select(target =>
        {
            var scoped = ExportRenderInput.ScopedProject(route.Project, route.State(target));
            return ClipCaptionStyles.StyleId(scoped, scoped.Edits.ActiveClipId);
        }).ToArray();
        Assert.Equal(["punch-in", "minimal", "box-highlight"], styles);
        // A clip's pick is part of its fingerprint only: changing clip-a's style leaves clip-b's export current.
        var a = new VoxClip.Core.Domain.Shared.ExportTarget.Clip("clip-a");
        var b = new VoxClip.Core.Domain.Shared.ExportTarget.Clip("clip-b");
        var before = route.Project;
        var after = ClipCaptionStyles.Choosing(before, "clip-a", "glow");
        Assert.NotEqual(ExportFingerprint.For(before, a), ExportFingerprint.For(after, a));
        Assert.Equal(ExportFingerprint.For(before, b), ExportFingerprint.For(after, b));
        // Without picks the fingerprint is the one an older build recorded.
        var plain = before with { ClipStyle = before.ClipStyle! with { CaptionPicks = new SortedDictionary<string, ClipCaptionPick>(StringComparer.Ordinal) } };
        Assert.Equal(ExportFingerprint.For(plain with { ClipStyle = null }, a), ExportFingerprint.For(plain, a));
    }
}
#endif
