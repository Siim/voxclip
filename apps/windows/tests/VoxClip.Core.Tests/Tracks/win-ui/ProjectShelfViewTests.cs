#if WIN_UI_TESTS
using System.Text.Json;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Settings;
using Xunit;

namespace VoxClip.Ui.Tests;

/// <summary>The Projects panel's Library view on Windows (design.md §3.4, issue #150 package 1): expansion kept per stable ID
/// in local settings, each project once per view, rows that say in words why a project can't open, and a footer without the
/// permanent group chrome. Synthetic paths and names only.</summary>
public sealed class ProjectShelfViewTests
{
    private static readonly JsonElement True = JsonSerializer.SerializeToElement(true);

    private static RecentProject Recent(string name) => new($@"C:\Takes\{name}.voxclip", name);

    [Fact]
    public void ExpansionDefaultsAndStableKeys()
    {
        var settings = new AppSettings("voxclip-settings/1");
        Assert.True(ShelfExpansion.Recent(settings) && ShelfExpansion.Groups(settings));
        Assert.False(ShelfExpansion.History(settings));
        Assert.False(ShelfExpansion.Group(settings, "g1"));
        Assert.True(ShelfExpansion.HistorySection(settings, "week"));
        Assert.Equal("ui.explorer.group.g1", ShelfExpansion.GroupKey("g1"));
        Assert.Equal("ui.explorer.history.week", ShelfExpansion.HistorySectionKey("week"));
        Assert.True(ShelfExpansion.Group(settings.With(ShelfExpansion.GroupKey("g1"), True), "g1"));
    }

    [Fact]
    public void HomeListsEachProjectOnceAndAnExpandedGroupClaimsFirst()
    {
        var recents = new[] { Recent("a"), Recent("b"), Recent("c") };
        var groups = ProjectGroups.Read(new AppSettings("voxclip-settings/1"));
        var field = Assert.IsType<string>(groups.Create("Field recordings"));
        Assert.True(groups.Add(field, recents[1].GroupReference));
        var settings = new AppSettings("voxclip-settings/1");
        var collapsed = Shelf.Project(settings, groups, [], recents, open: null, showingHome: true);
        Assert.Equal(3, collapsed.Recent.Count);
        Assert.Equal(1, Assert.Single(collapsed.Groups).Count);
        var shelf = Shelf.Project(settings.With(ShelfExpansion.GroupKey(field), True), groups, [], recents, open: null, showingHome: true);
        Assert.Equal([recents[0].Path, recents[2].Path], shelf.Recent.Select(item => item.Path));
        var shell = new ShellViewModel();
        shell.Update(null, true, recents, null, shelf);
        Assert.Equal(["a", "c"], shell.Rows.Where(row => row.Kind == SidebarKind.Recent).Select(row => row.Title));
        var header = Assert.Single(shell.Rows, row => row.Kind == SidebarKind.RecentHeader);
        Assert.Equal("RECENT", header.Title);
        Assert.Equal("2", header.Detail);
        Assert.Equal("Recent, 2 items", header.AccessibleName);
        shell.RecentExpanded = false;
        shell.Update(null, true, recents, null, shelf);
        Assert.Contains(shell.Rows, row => row.Kind == SidebarKind.RecentHeader);
        Assert.DoesNotContain(shell.Rows, row => row.Kind == SidebarKind.Recent);
        Assert.Equal([SidebarKind.Home, SidebarKind.Separator, SidebarKind.RecentHeader], shell.Rows.Take(3).Select(row => row.Kind));
    }

    [Fact]
    public void RowsSayWhyAProjectCannotOpenAndKeepTheirSuffix()
    {
        var missing = Recent("DJI_20261205024901_0060_D");
        missing.Fail(missingFile: true);
        Assert.Equal(new ShelfLine(ShelfLineKind.Warning, "Project missing"), missing.ShelfLine);
        Assert.True(missing.ShelfLineIsWarning && missing.ShowsFileGlyph);
        Assert.EndsWith("0060_D", missing.ShelfTitle, StringComparison.Ordinal);
        Assert.Contains("…", missing.ShelfTitle, StringComparison.Ordinal);
        var broken = Recent("broken");
        broken.Fail();
        Assert.Equal("Can't read project", broken.ShelfLine.Text);
        Assert.Equal(new ShelfLine(ShelfLineKind.Warning, "Unsaved project"), Shelf.MemberLine(null, new("draft", null), resolvedPath: null));
        var folder = Directory.CreateTempSubdirectory("shelf-");
        try
        {
            var unreadable = Path.Combine(folder.FullName, "take.voxclip");
            File.WriteAllText(unreadable, "not a project");
            Assert.Equal("Can't read project", Shelf.MemberLine(null, new("take", unreadable), resolvedPath: null).Text);
            Assert.Equal("Project missing", Shelf.MemberLine(null, new("gone", Path.Combine(folder.FullName, "gone.voxclip")), resolvedPath: null).Text);
        }
        finally { folder.Delete(recursive: true); }
    }

    [Fact]
    public void TheFooterShowsGroupChromeOnlyWhenAsked()
    {
        var empty = new ShelfInput(null, [], null, [new("g1", "Field recordings", [new("x", @"C:\Takes\x.voxclip")], false)], [], false);
        var entries = ShelfFooter.Entries(ProjectShelf.Project(empty), groupsExpanded: true, creating: false);
        Assert.Equal([ShelfEntryKind.GroupsHeader, ShelfEntryKind.Group], entries.Select(entry => entry.Kind));
        Assert.Equal(1, entries[0].Count);
        Assert.Contains(ShelfFooter.Entries(ProjectShelf.Project(empty), groupsExpanded: true, creating: true), entry => entry.Kind == ShelfEntryKind.NameField);
        var open = empty with
        {
            Groups = [new("g1", "Field recordings", [new("x", @"C:\Takes\x.voxclip")], true)],
            History = [new("week", "This week", [], true), new("k1", "Desktop · Dec 5", [new("y", @"C:\Takes\y.voxclip")], true)],
        };
        entries = ShelfFooter.Entries(ProjectShelf.Project(open), groupsExpanded: true, creating: false);
        Assert.Equal([ShelfEntryKind.GroupsHeader, ShelfEntryKind.Group, ShelfEntryKind.Member, ShelfEntryKind.RemoveTarget, ShelfEntryKind.HistoryHeader],
            entries.Select(entry => entry.Kind));
        Assert.False(entries[^1].Expanded);
        Assert.Equal(1, entries[^1].Count);
        entries = ShelfFooter.Entries(ProjectShelf.Project(open with { HistoryExpanded = true }), groupsExpanded: false, creating: true);
        Assert.Equal([ShelfEntryKind.GroupsHeader, ShelfEntryKind.HistoryHeader, ShelfEntryKind.HistorySection, ShelfEntryKind.Member], entries.Select(entry => entry.Kind));
        Assert.Equal(entries.Count, entries.Select(entry => entry.Key).Distinct(StringComparer.Ordinal).Count());
    }
}
#endif
