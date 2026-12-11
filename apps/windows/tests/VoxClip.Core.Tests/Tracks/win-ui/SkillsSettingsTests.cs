#if WIN_UI_TESTS
using VoxClip.App.ViewModels;
using VoxClip.Core.Services.Settings;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinUi;

public sealed class SkillsSettingsTests
{
    [Fact]
    public void SkillRowsPutTheSwitchFirstAndTimeLast()
    {
        var repo = Path.Combine(VoxClip.Tests.Support.FixtureLoader.SharedRoot, "..");
        var mac = File.ReadAllText(Path.Combine(repo, "apps/macos/Sources/VoxClip/SkillsSettings.swift"));
        var windows = File.ReadAllText(Path.Combine(repo, "apps/windows/src/VoxClip.WinUI/Controls/SkillsSettingsPane.cs"));
        AssertOrder(mac, "Toggle(\"Enable", "Text(entry.name)", "\"star.fill\"", "Text(model.dateLabel(model.store?.modified(entry)))");
        AssertOrder(windows, "row.Children.Add(toggle)", "row.Children.Add(open)", "row.Children.Add(star)", "row.Children.Add(time)");
        Assert.Contains("Grid.SetColumn(open, 1)", windows);
        Assert.Contains("Grid.SetColumn(star, 2)", windows);
        Assert.Contains("Grid.SetColumn(time, 3)", windows);

        static void AssertOrder(string source, params string[] labels)
        {
            var previous = -1;
            foreach (var label in labels)
            {
                var index = source.IndexOf(label, StringComparison.Ordinal);
                Assert.True(index > previous, $"{label} is missing or out of order.");
                previous = index;
            }
        }
    }

    [Fact]
    public void PreferenceHandlersKeepTheFocusedControlsInTheRow()
    {
        var source = File.ReadAllText(Path.Combine(VoxClip.Tests.Support.FixtureLoader.SharedRoot, "..",
            "apps/windows/src/VoxClip.WinUI/Controls/SkillsSettingsPane.cs"));
        var row = source.Split("private Grid Row(")[1].Split("private StackPanel Editor(")[0];
        Assert.Contains("UpdatePreference(star,", row);
        Assert.Contains("UpdatePreference(toggle,", row);
        Assert.Contains("FocusManager.GetFocusedElement", row);
        Assert.Contains("control.Focus(FocusState.Keyboard)", row);
        Assert.DoesNotContain("Refresh();", row);
    }

    [Fact]
    public void KeepsAnEditWhenStartingAnotherDraft()
    {
        var root = Directory.CreateTempSubdirectory();
        try
        {
            var store = new SkillEditorStore(Path.Combine(root.FullName, "shared"), Path.Combine(root.FullName, "data"));
            var name = store.Save(SkillEditorStore.Template, creating: true);
            var model = new SkillsSettingsModel();
            model.Load(store);
            model.Open(name);
            model.Markdown += "Keep this edit.";
            model.OpenDraft(SkillEditorStore.Template + "Keep this draft too.");
            model.Open(name);
            Assert.EndsWith("Keep this edit.", model.Markdown);
            Assert.True(model.IsUnsaved(name));
            model.ReopenDraft(Assert.Single(model.Drafts).Id);
            Assert.EndsWith("Keep this draft too.", model.Markdown);
            model.DiscardCurrentDraft();
            Assert.False(model.IsEditing);
            Assert.Empty(model.Drafts);
            Assert.True(model.IsUnsaved(name));
        }
        finally { root.Delete(recursive: true); }
    }

    [Fact]
    public void ReviewsEditsAndUpdatesThePicker()
    {
        var root = Directory.CreateTempSubdirectory();
        try
        {
            var store = new SkillEditorStore(Path.Combine(root.FullName, "shared"), Path.Combine(root.FullName, "data"));
            var model = new SkillsSettingsModel();
            model.Load(store);
            model.OpenDraft(SkillEditorStore.Template);
            Assert.Empty(store.Library().Entries);
            model.Save();
            var entry = Assert.Single(model.Matches);
            model.Search = "no-match";
            Assert.Empty(model.Matches);
            model.Search = "describe";
            Assert.Equal(entry.Name, Assert.Single(model.Matches).Name);
            model.SetPreference(entry, new(true, true));
            Assert.True(Assert.Single(store.Library().Matching("")).Preference.Starred);
            model.SetPreference(entry, new(false, true));
            Assert.Empty(store.Library().Matching(""));
            model.Markdown = "Invalid";
            model.Save();
            Assert.Equal("This skill has an invalid header.", model.Error);
            Assert.Equal(SkillEditorStore.Template, Assert.Single(store.Library().Entries).Markdown);
        }
        finally { root.Delete(recursive: true); }
    }

    [Fact]
    public void RestoresAndResetsAnInlineEdit()
    {
        var root = Directory.CreateTempSubdirectory();
        try
        {
            var shared = Path.Combine(root.FullName, "shared");
            var folder = Directory.CreateDirectory(Path.Combine(shared, "skills", "my-skill"));
            File.WriteAllText(Path.Combine(folder.FullName, "SKILL.md"), SkillEditorStore.Template);
            var model = new SkillsSettingsModel();
            model.Load(new(shared, Path.Combine(root.FullName, "data")));
            model.Open("my-skill");
            model.Markdown += "\nKeep the closing beat.";
            model.Save();
            Assert.True(model.Entry?.IsOverride);
            model.Restore(Assert.Single(model.Versions).Number);
            Assert.Equal(SkillEditorStore.Template, model.Markdown);
            Assert.Equal(2, model.Versions.Count);
            model.Reset();
            Assert.False(model.Entry?.IsOverride);
            Assert.Equal(3, model.Versions.Count);
        }
        finally { root.Delete(recursive: true); }
    }
}
#endif
