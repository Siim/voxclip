#if WIN_UI_TESTS
using System.Text.Json;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Captions;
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
    public void RecentIsNeverThinnedAndAnExpandedGroupListsAllItsMembers()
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
        Assert.Equal(recents.Select(item => item.Path), shelf.Recent.Select(item => item.Path));
        var entries = ShelfFooter.Entries(shelf, groupsExpanded: true, creating: false);
        Assert.Equal(recents[1].Path, Assert.Single(entries, entry => entry.Kind == ShelfEntryKind.Member).Project?.Path);
        // Only the open project leaves Recent on Home; its group still lists it.
        var open = Shelf.Project(settings.With(ShelfExpansion.GroupKey(field), True), groups, [], recents, recents[1].GroupReference, showingHome: true);
        Assert.Equal([recents[0].Path, recents[2].Path], open.Recent.Select(item => item.Path));
        Assert.Contains(ShelfFooter.Entries(open, groupsExpanded: true, creating: false), entry => entry.Project?.Path == recents[1].Path);
        // The editor keeps the open project in Recent and caps Recent at 12 too.
        var many = Enumerable.Range(0, 14).Select(index => Recent("take-" + index)).ToArray();
        var editor = Shelf.Project(settings, groups, [], many, many[3].GroupReference, showingHome: false);
        Assert.Equal(many.Take(ShellViewModel.RecentLimit).Select(item => item.Path), editor.Recent.Select(item => item.Path));
        var shell = new ShellViewModel();
        shell.Update(null, true, recents, null, shelf);
        Assert.Equal(["a", "b", "c"], shell.Rows.Where(row => row.Kind == SidebarKind.Recent).Select(row => row.Title));
        var header = Assert.Single(shell.Rows, row => row.Kind == SidebarKind.RecentHeader);
        Assert.Equal("RECENT", header.Title);
        Assert.Equal("3", header.Detail);
        Assert.Equal("Recent, 3 items", header.AccessibleName);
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
        Assert.Equal("DJI_20261205024901_0060_D, project missing", missing.ShelfAccessibleName);
        var fitted = ShelfText.Fit(missing.Title, 7 * 20, text => 7 * text.Length);
        Assert.EndsWith("0060_D", fitted, StringComparison.Ordinal);
        Assert.Contains("…", fitted, StringComparison.Ordinal);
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
    private sealed class Part(string key)
    {
        public string Key { get; } = key;
        public int Builds { get; set; }
    }

    [Fact]
    public void TheFooterKeepsItsPartsAndRebuildsOnlyAChangedEntry()
    {
        // Toggling a group from the keyboard rebuilds that entry inside the same part, so focus stays on its header; the footer
        // is never cleared and rebuilt.
        var parts = new ShelfFooterParts<Part>();
        var children = new List<Part>();
        var created = 0;
        void Sync(params (string Key, string Signature)[] next) =>
            parts.Sync(children, next, key => { created++; return new Part(key); }, (_, part) => part.Builds++);
        Sync(("groups", "Groups 1 open"), ("group:g1", "Field 1 closed"), ("history", "Import history 1 closed"));
        var before = children.ToArray();
        Assert.Equal(3, created);
        Assert.All(before, part => Assert.Equal(1, part.Builds));
        Sync(("groups", "Groups 1 open"), ("group:g1", "Field 1 open"), ("group:g1:p1", "member"), ("history", "Import history 1 closed"));
        Assert.Equal(["groups", "group:g1", "group:g1:p1", "history"], children.Select(part => part.Key));
        Assert.Same(before[1], children[1]);
        Assert.Equal([1, 2, 1], before.Select(part => part.Builds));
        Assert.Equal(4, created);
        Sync(("groups", "Groups 1 open"), ("group:g1", "Field 1 closed"), ("history", "Import history 1 closed"));
        Assert.Equal(before, children);
        // A theme change redraws every part in place.
        parts.Invalidate();
        Sync(("groups", "Groups 1 open"), ("group:g1", "Field 1 closed"), ("history", "Import history 1 closed"));
        Assert.Equal([2, 4, 2], before.Select(part => part.Builds));
        Assert.Equal(before, children);
    }

    [Fact]
    public void AMemberOutsideRecentGetsItsOwnLiveModel()
    {
        var recents = new List<RecentProject> { Recent("a") };
        var members = new ShelfMemberModels();
        Assert.Same(recents[0], members.For(recents[0].Path, recents).Model);
        var (own, isNew) = members.For(@"C:\Takes\b.voxclip", recents);
        Assert.True(isNew);
        Assert.Equal("b", own.Title);
        Assert.DoesNotContain(own, recents);
        Assert.Same(own, members.For(@"c:\takes\B.voxclip", recents).Model);
        Assert.False(members.For(@"C:\Takes\b.voxclip", recents).IsNew);
        members.Keep([]);
        Assert.True(members.For(@"C:\Takes\b.voxclip", recents).IsNew);
    }

    [Fact]
    public void TheOpenProjectsRowShowsItsExport()
    {
        var row = new RecentProject(@"C:\Takes\Small hours.voxclip", "Small hours");
        row.Load(HomeViewModelTests.Fixture("interview-take.voxclip"), false, DateTimeOffset.Now);
        row.Export = new ShelfJob(ShelfJobKind.Exporting, 0.42);
        Assert.Equal(new ShelfLine(ShelfLineKind.Job, "Exporting 42%"), row.ShelfLine);
        row.Export = new ShelfJob(ShelfJobKind.Exporting, null);
        Assert.Equal("Exporting", row.ShelfLineText);
        row.Transcription = new(MediaTranscriptionStage.Transcribing, 0.29);
        Assert.Equal("Transcribing 29%", row.ShelfLineText);
        row.NeedsReview = true;
        Assert.Equal("Needs review", row.ShelfLineText);
        row.Export = null;
        row.Transcription = null;
        row.NeedsReview = false;
        Assert.Equal(ShelfLineKind.Meta, row.ShelfLine.Kind);
    }

    [Fact]
    public void TitlesCutInTheMiddleToTheirColumn()
    {
        static double Measure(string text) => 7 * new System.Globalization.StringInfo(text).LengthInTextElements;
        Assert.Equal("Small hours", ShelfText.Fit("Small hours", 200, Measure));
        const string title = "DJI_20261205024901_0060_D";
        var wide = ShelfText.Fit(title, 7 * 16, Measure);
        Assert.Equal("DJI_2026…_0060_D", wide);
        // Cancel takes 60 px: the cut is shorter and still fits, so nothing trims its end again.
        var narrow = ShelfText.Fit(title, 7 * 16 - 60, Measure);
        Assert.True(narrow.Length < wide.Length && Measure(narrow) <= 7 * 16 - 60);
        Assert.EndsWith("_D", narrow, StringComparison.Ordinal);
        Assert.Equal("…", ShelfText.Fit(title, 3, Measure));
    }

    [Fact]
    public void AFailedReadReplacesALoadedRowAndClearsWhenTheFileIsBack()
    {
        var row = new RecentProject(@"C:\Takes\Small hours.voxclip", "Small hours");
        var project = HomeViewModelTests.Fixture("interview-take.voxclip");
        row.Load(project, false, DateTimeOffset.Now);
        Assert.Equal(ShelfFileState.Available, row.ShelfFile);
        row.Fail(missingFile: true);
        Assert.Equal(new ShelfLine(ShelfLineKind.Warning, "Project missing"), row.ShelfLine);
        row.Load(project, false, DateTimeOffset.Now);
        Assert.Equal(ShelfFileState.Available, row.ShelfFile);
        // The loader marks every confirmed failure, also on a row that loaded before.
        var loader = Source("Pages/HomePage.xaml.cs");
        Assert.DoesNotContain("if (!row.IsLoaded) row.Fail", loader, StringComparison.Ordinal);
        Assert.Contains("row.Fail(missingFile: !File.Exists(row.Path));", loader, StringComparison.Ordinal);
    }

    [Fact]
    public void TheEditorKeepsTheOpenProjectSelectedByID()
    {
        var recents = new[] { Recent("a"), Recent("b") };
        var project = HomeViewModelTests.Fixture("interview-take.voxclip");
        recents[0].Load(project with { Id = "project-a" }, false, DateTimeOffset.Now);
        recents[1].Load(project with { Id = "project-b" }, false, DateTimeOffset.Now);
        var settings = new AppSettings("voxclip-settings/1");
        var groups = ProjectGroups.Read(settings);
        var shell = new ShellViewModel();
        shell.Update(null, false, recents, recents[1].Path, Shelf.Project(settings, groups, [], recents, recents[1].GroupReference, showingHome: false));
        var row = Assert.IsType<SidebarRow>(shell.PaneRow(showingHome: false, "project-b"));
        Assert.Same(recents[1], row.Recent);
        // A stale path never selects another project.
        Assert.Null(shell.PaneRow(showingHome: false, "project-gone"));
        Assert.Same(shell.Home, shell.PaneRow(showingHome: true, "project-b"));
    }

    private static string Source(string path)
    {
        for (var directory = new DirectoryInfo(AppContext.BaseDirectory); directory is not null; directory = directory.Parent)
        {
            var file = Path.Combine(directory.FullName, "apps", "windows", "src", "VoxClip.WinUI", path);
            if (File.Exists(file)) return File.ReadAllText(file);
        }
        throw new FileNotFoundException("WinUI source not found.", path);
    }
}
#endif
