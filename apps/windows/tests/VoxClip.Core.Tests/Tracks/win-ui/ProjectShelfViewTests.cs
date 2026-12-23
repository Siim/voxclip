#if WIN_UI_TESTS
using System.Text.Json;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Settings;
using Xunit;

namespace VoxClip.Ui.Tests;

/// <summary>The Projects panel's Library view on Windows (design.md §3.4): expansion kept per stable ID
/// in local settings, Recent by file and members by project, rows that say why a project can't open, and a footer without the
/// permanent group chrome. Synthetic paths and names only.</summary>
public sealed class ProjectShelfViewTests
{
    [Fact]
    public void ActivityUsesTheLiveProjectAndKeepsReviewInLibrary()
    {
        var settings = new AppSettings("voxclip-settings/1");
        Assert.Equal(ProjectsPanelViewMode.Library, ShelfView.Read(settings));
        var project = HomeViewModelTests.Fixture("interview-take.voxclip");
        var open = Recent("open");
        var waiting = Recent("waiting");
        open.Load(project with { Id = "open" }, false, DateTimeOffset.Now);
        waiting.Load(project with { Id = "waiting" }, false, DateTimeOffset.Now);
        var summary = new ProjectSummary("waiting", "Waiting", 4, 5, 1, 2, DateTimeOffset.UtcNow,
            ProjectJobState.None, ProjectJobState.None, false, DateTimeOffset.UtcNow.AddDays(-1));
        var store = new ProjectSummaryStore();
        store.RecordSave(summary);
        store.RecordSave(summary with { ProjectId = "open" });
        var live = new ProjectActivityLive(summary with { ProjectId = "open", PendingDecisionCount = 0 }, IsExporting: true);
        var shell = new ShellViewModel();
        shell.UpdateProjects(settings, true, [open, waiting], store, live, "", []);
        Assert.Equal(ShelfLineKind.Review, waiting.ShelfLine.Kind);
        Assert.Equal(summary.LastOpenedAt, waiting.LastOpenedAt);
        Assert.Same(waiting, shell.ReviewWaiting.Single());
        settings.Set(ShelfView.Key, JsonSerializer.SerializeToElement("activity"));
        shell.UpdateProjects(settings, true, [open, waiting], store, live, "", []);
        Assert.Empty(shell.ReviewWaiting);
        Assert.Equal(new[] { "NEEDS YOU", "IN PROGRESS" }, shell.ProjectRows.Where(row => row.Kind == SidebarKind.ActivityHeader).Select(row => row.Title));
        var selected = Assert.IsType<SidebarRow>(shell.PaneRow(false, "open"));
        Assert.Equal(SidebarKind.ActivityRow, selected.Kind);
        Assert.Equal("open", ProjectGroups.MembershipTarget(selected, null)?.Id);
        shell.UpdateProjects(settings, true, [open, waiting], store, live, "absent", []);
        Assert.Single(shell.ProjectRows);
        Assert.Equal(SidebarKind.Home, shell.ProjectRows[0].Kind);
        open.Transcription = new(MediaTranscriptionStage.Transcribing, 0.29);
        shell.UpdateProjects(settings, true, [open], new(), null, "", []);
        Assert.Equal("IN PROGRESS", shell.ProjectRows[1].Title);
        settings.Set("ui.explorer.activity.inProgress", JsonSerializer.SerializeToElement(false));
        shell.UpdateProjects(settings, true, [open], new(), null, "", []);
        Assert.Equal(2, shell.ProjectRows.Count);
        Assert.False(shell.ProjectRows[1].IsExpanded);
    }

    [Fact]
    public void ActivityHasNamedNativeControls()
    {
        var markup = Source("MainWindow.xaml");
        foreach (var id in new[] { "voxclip.explorer.viewSwitch", "voxclip.explorer.view.library", "voxclip.explorer.view.activity", "voxclip.explorer.reviewWaiting", "controls:ExplorerPane" })
            Assert.Contains(id, markup, StringComparison.Ordinal);
    }

    [Fact]
    public void OnlyAnOpenedProjectSavesItsPathInItsGroups()
    {
        string groups = Source("MainWindow.ProjectGroups.cs"), window = Source("MainWindow.xaml.cs");
        // The sync that follows a finished check, a filter change or another window's edit saves no path.
        var sync = groups[groups.IndexOf("private void SyncProjectGroups()", StringComparison.Ordinal)..groups.IndexOf("private void MarkOpenProject(", StringComparison.Ordinal)];
        Assert.DoesNotContain("RepairProjectGroups(", sync, StringComparison.Ordinal);
        Assert.DoesNotContain("RepairMembers(", sync, StringComparison.Ordinal);
        // The window's path is its installed editor's, so no window ever sees one project's ID with another's path while B opens over A.
        Assert.Contains("string? ProjectPath => editor?.ProjectPath;", window, StringComparison.Ordinal);
        var installed = window.IndexOf("editor = incoming;", StringComparison.Ordinal);
        Assert.True(installed > 0 && window.IndexOf("FollowOpenProject();", installed, StringComparison.Ordinal) > installed);
    }

    [Fact]
    public void AFileOpensOnceInTheAppAndTheLastClickWins()
    {
        string groups = Source("MainWindow.ProjectGroups.cs"), window = Source("MainWindow.xaml.cs");
        // A click never waits for the thumbnail workers or gets dropped because its row is still loading.
        Assert.DoesNotContain("IsLoaded: false, ShowsFileGlyph: false }) return;", groups, StringComparison.Ordinal);
        Assert.Contains("shelfOpens.RunAsync(", groups, StringComparison.Ordinal);
        // The path is taken for the whole app before the open's first wait.
        var open = window[window.IndexOf("internal async Task OpenPathAsync(", StringComparison.Ordinal)..];
        Assert.InRange(open.IndexOf("App.Opening.RunAsync(", StringComparison.Ordinal), 1, open.IndexOf("navigation.WaitAsync(", StringComparison.Ordinal));
        // An import takes each project path it may write before that write, also its fallback in the Autosave folder.
        foreach (var made in new[] { "fullPath = ProjectFactory.AvailablePath(", "fullPath = Path.Combine(App.Services.Data.Autosave, " })
        {
            var write = open[open.IndexOf(made, StringComparison.Ordinal)..];
            Assert.InRange(write.IndexOf("take(fullPath);", StringComparison.Ordinal), 1, write.IndexOf("App.Services.Projects.SaveAsync(", StringComparison.Ordinal));
        }
        // Repair and the pane's other rows take back an open that is still pending.
        var click = groups[groups.IndexOf("private async Task InvokeShelfAsync(", StringComparison.Ordinal)..];
        Assert.InRange(click.IndexOf("shelfOpens.Cancel(", StringComparison.Ordinal), 1, click.IndexOf("ShowRepair(", StringComparison.Ordinal));
        var select = window[window.IndexOf("private void NavSelectionChanged(", StringComparison.Ordinal)..window.IndexOf("private async void NavItemInvoked(", StringComparison.Ordinal)];
        Assert.Contains("shelfOpens.Cancel();", select, StringComparison.Ordinal);
    }

    [Fact]
    public void ProjectSyncDropsStaleUndoAndGivesActivityEachMembersOwnRow()
    {
        var window = Source("MainWindow.ProjectGroups.cs");
        // Undo is refused inside the serialized edit, and every window's sync drops a stale one.
        Assert.Contains("if (!ShelfRecovery.Undo(stores, undo.Before, undo.After)) return settings;", window, StringComparison.Ordinal);
        Assert.Contains("!ShelfRecovery.Undo(ShelfStores(App.Services.Settings), edit.Before, edit.After)) ClearShelfUndo();", window, StringComparison.Ordinal);
        // Activity gets each member's own row, never whatever project now has its file name.
        Assert.Contains("shelfMembers.ForMember(", window, StringComparison.Ordinal);
    }

    [Fact]
    public void ShelfHasIndependentFilterRepairAndAccessibleGrip()
    {
        var shell = Source("MainWindow.xaml") + Source("MainWindow.Shell.cs") + Source("MainWindow.ProjectGroups.cs");
        foreach (var id in new[] { "voxclip.explorer.filter", "voxclip.explorer.filter.clear", "voxclip.explorer.filter.status",
            "voxclip.explorer.splitter", "voxclip.explorer.recovery.undo", ".recovery.locate", ".recovery.reveal" })
            Assert.Contains(id, shell, StringComparison.Ordinal);
        Assert.Contains("IExpandCollapseProvider", Source("Controls/ExplorerPane.cs"), StringComparison.Ordinal);
    }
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
        Assert.False(groups.Add(field, recents[1].GroupReference));
        recents[1].Load(HomeViewModelTests.Fixture("interview-take.voxclip") with { Title = "b" }, false, DateTimeOffset.Now);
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
    public void TwoRecentFilesWithOneProjectIDBothShow()
    {
        // Save As keeps the project ID: Recent is keyed by file, and only the open file leaves Home's Recent.
        var project = HomeViewModelTests.Fixture("interview-take.voxclip");
        var recents = new[] { Recent("Small Hours"), Recent("Small Hours copy") };
        foreach (var item in recents) item.Load(project, false, DateTimeOffset.Now);
        Assert.Equal(recents[0].GroupReference.Id, recents[1].GroupReference.Id);
        var settings = new AppSettings("voxclip-settings/1");
        var groups = ProjectGroups.Read(settings);
        var home = Shelf.Project(settings, groups, [], recents, open: null, showingHome: true);
        Assert.Equal(recents.Select(item => item.Path), home.Recent.Select(item => item.Path));
        var shell = new ShellViewModel();
        shell.Update(null, true, recents, null, home);
        Assert.Equal(2, shell.Rows.Count(row => row.Kind == SidebarKind.Recent));
        var open = new ProjectGroupReference(recents[1].GroupReference.Id, recents[1].Path);
        var homeOpen = Shelf.Project(settings, groups, [], recents, open, showingHome: true);
        Assert.Equal([recents[0].Path], homeOpen.Recent.Select(item => item.Path));
        var editor = Shelf.Project(settings, groups, [], recents, open, showingHome: false);
        Assert.Equal(recents.Select(item => item.Path), editor.Recent.Select(item => item.Path));
        foreach (var order in new[] { recents, recents.Reverse().ToArray() })
        {
            shell.Update(null, false, order, open.Path);
            Assert.Same(recents[1], shell.PaneRow(false, open.Id)?.Recent);
            Assert.Equal(order.Select(item => "explorer.row.recent." + item.Path),
                shell.ProjectRows.Where(row => row.Kind == SidebarKind.Recent).Select(row => row.Recent!.ShelfAutomationId));
        }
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
        // An open group shows no remove target until one of its members is dragged.
        entries = ShelfFooter.Entries(ProjectShelf.Project(open), groupsExpanded: true, creating: false);
        Assert.Equal([ShelfEntryKind.GroupsHeader, ShelfEntryKind.Group, ShelfEntryKind.Member, ShelfEntryKind.HistoryHeader],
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
        Assert.DoesNotContain("File.Exists(row.Path)", loader, StringComparison.Ordinal);
        // A file is missing only where its drive or share can be reached.
        Assert.Contains("row.Fail(missingFile: exception is FileNotFoundException or DirectoryNotFoundException && ShelfRecovery.NotFound(ParentFor(row.Path)) == \"notFound\");", loader, StringComparison.Ordinal);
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

    private static (ShelfProjection Shelf, ProjectGroups Groups, string Field, string Diary) TwoGroups()
    {
        var groups = ProjectGroups.Read(new AppSettings("voxclip-settings/1"));
        var field = Assert.IsType<string>(groups.Create("Field recordings"));
        var diary = Assert.IsType<string>(groups.Create("Studio diary"));
        Assert.True(groups.Add(field, new("x", @"C:\Takes\x.voxclip")));
        var settings = new AppSettings("voxclip-settings/1").With(ShelfExpansion.GroupKey(field), True);
        return (Shelf.Project(settings, groups, [], [], open: null, showingHome: true), groups, field, diary);
    }

    [Fact]
    public void TheFooterShowsTheRemoveTargetOnlyDuringAMemberDrag()
    {
        var (shelf, _, field, _) = TwoGroups();
        Assert.DoesNotContain(ShelfFooter.Entries(shelf, groupsExpanded: true, creating: false), entry => entry.Kind == ShelfEntryKind.RemoveTarget);
        // A Recent row's drag has no source group.
        Assert.DoesNotContain(ShelfFooter.Entries(shelf, true, false, dragSource: null), entry => entry.Kind == ShelfEntryKind.RemoveTarget);
        var dragging = ShelfFooter.Entries(shelf, true, false, dragSource: field);
        var remove = Assert.Single(dragging, entry => entry.Kind == ShelfEntryKind.RemoveTarget);
        Assert.Equal("Drop here to remove from Field recordings", remove.Title);
        Assert.Equal(field, remove.SectionId);
    }

    [Fact]
    public void TheFooterPutsTheNoticeUnderGroupsAndMarksARename()
    {
        var (shelf, groups, field, diary) = TwoGroups();
        var entries = ShelfFooter.Entries(shelf, true, false, renaming: diary, notice: new ShelfNotice("Deleted “Night walks”.", groups.Encode()));
        Assert.Equal([ShelfEntryKind.GroupsHeader, ShelfEntryKind.GroupsNotice], entries.Take(2).Select(entry => entry.Kind));
        Assert.Equal("Deleted “Night walks”.", entries[1].Title);
        Assert.True(entries[1].CanUndo);
        Assert.True(Assert.Single(entries, entry => entry.Key == "group:" + diary).Renaming);
        Assert.False(Assert.Single(entries, entry => entry.Key == "group:" + field).Renaming);
        Assert.False(ShelfFooter.Entries(shelf, true, false, notice: new ShelfNotice("“x” is already in Field recordings.", null))[1].CanUndo);
    }

    [Fact]
    public void FooterSignaturesTrackWhatTheirViewsUse()
    {
        var (shelf, groups, field, diary) = TwoGroups();
        var header = ShelfFooter.Entries(shelf, true, false)[0];
        var creatingHeader = ShelfFooter.Entries(shelf, true, true)[0];
        // + doesn't rebuild the GROUPS header, so focus can go to the new name field.
        Assert.Equal(ShelfFooter.Signature(header, groups), ShelfFooter.Signature(creatingHeader, groups));
        // Renaming another group changes this group's part, so its checks never use old names.
        var entry = ShelfFooter.Entries(shelf, true, false).Single(item => item.Key == "group:" + field);
        var before = ShelfFooter.Signature(entry, groups);
        var editing = entry with { Renaming = true };
        var editSignature = ShelfFooter.Signature(editing, groups);
        Assert.True(groups.Rename(diary, "Night walks"));
        Assert.NotEqual(before, ShelfFooter.Signature(entry, groups));
        Assert.Equal(editSignature, ShelfFooter.Signature(editing, groups));
    }

    [Fact]
    public void RowIdentifiersAreScopedBySection()
    {
        var (shelf, _, field, _) = TwoGroups();
        var member = Assert.Single(ShelfFooter.Entries(shelf, true, false), entry => entry.Kind == ShelfEntryKind.Member);
        Assert.Equal($"explorer.row.group.{field}.x", ShelfFooter.RowAutomationId(member));
        var history = new ShelfEntry(ShelfEntryKind.Member, "history:week:y", "", SectionId: "week", Project: new("y", null));
        Assert.Equal("explorer.row.history.week.y", ShelfFooter.RowAutomationId(history));
        var recent = Recent("a");
        Assert.Equal("explorer.row.recent." + recent.Path, recent.ShelfAutomationId);
    }

    [Fact]
    public void ProjectAndFullTakeRowsCarryTheMembershipMenu()
    {
        var open = new ProjectGroupReference("project-b", @"C:\Takes\b.voxclip");
        var shell = new ShellViewModel();
        var recents = new[] { Recent("a") };
        shell.Update(null, true, recents, null);
        var recentRow = shell.Rows.First(row => row.Kind == SidebarKind.Recent);
        Assert.Equal(recents[0].GroupReference, ProjectGroups.MembershipTarget(recentRow, open));
        Assert.Equal(open, ProjectGroups.MembershipTarget(new SidebarRow(SidebarKind.Project, "project"), open));
        Assert.Equal(open, ProjectGroups.MembershipTarget(new SidebarRow(SidebarKind.FullTake, "full"), open));
        Assert.Null(ProjectGroups.MembershipTarget(new SidebarRow(SidebarKind.Project, "project"), null));
        Assert.Null(ProjectGroups.MembershipTarget(shell.Home, open));
    }

    [Fact]
    public void TheConnectorSuggestionSitsUnderTheProjectRow()
    {
        var recents = new[] { Recent("a"), Recent("b") };
        var shell = new ShellViewModel { GroupOffer = new("Interviews", IsMember: false) };
        shell.Update(null, false, recents, recents[1].Path);
        var rows = shell.ProjectRows.ToList();
        var offer = Assert.Single(rows, row => row.Key == ShellViewModel.GroupOfferKey);
        // In the editor it follows the open project's Recent row.
        Assert.Same(recents[1], rows[rows.IndexOf(offer) - 1].Recent);
        Assert.DoesNotContain(shell.ClipToolRows, row => row.Key == ShellViewModel.GroupOfferKey);
        Assert.Equal("Add to Interviews", offer.Title);
        Assert.True(offer.IsEnabled);
        shell.GroupOffer = new("Interviews", IsMember: true);
        shell.Update(null, false, recents, recents[1].Path);
        offer = Assert.Single(shell.ProjectRows, row => row.Key == ShellViewModel.GroupOfferKey);
        Assert.False(offer.IsEnabled);
        Assert.Equal("This project is already in the group.", offer.ToolTip);
        shell.GroupOffer = null;
        shell.Update(null, false, recents, recents[1].Path);
        Assert.DoesNotContain(shell.ProjectRows, row => row.Key == ShellViewModel.GroupOfferKey);
    }

    [Fact]
    public void TheFooterCodeKeepsLiveRowsFocusAndContrast()
    {
        var footer = Source("MainWindow.ProjectGroups.cs");
        // A reordered member row keeps listening: WinUI raises the new Loaded before the old Unloaded.
        Assert.Contains("if (!host.IsLoaded) model.PropertyChanged -= Changed;", footer, StringComparison.Ordinal);
        // Focus goes back to a rebuilt header only when nothing else took it on purpose.
        Assert.Contains("FocusStillInFooter(part,", footer, StringComparison.Ordinal);
        // Turning high contrast on or off redraws the code-built footer too.
        Assert.Contains("RedrawFooter()", Source("MainWindow.xaml.cs") + Source("MainWindow.Shell.cs") + footer, StringComparison.Ordinal);
        Assert.Contains("HighContrastChanged", Source("MainWindow.xaml.cs") + Source("MainWindow.Shell.cs") + footer, StringComparison.Ordinal);
        // No permanent edit chrome inside an open group, and the hint says where + is.
        Assert.DoesNotContain("\"Rename group\", () =>", footer, StringComparison.Ordinal);
        Assert.DoesNotContain("GroupButton(\"↑\"", footer, StringComparison.Ordinal);
        Assert.Contains("Create a group with + next to Groups.", footer, StringComparison.Ordinal);
    }

    [Fact]
    public void FailedRowsRetryOnActivationRegardlessOfStamp()
    {
        Assert.Contains("home.RecheckFailedRecents()", Source("MainWindow.xaml.cs"), StringComparison.Ordinal);
        Assert.Contains("row.ShowsFileGlyph", Source("Pages/HomePage.xaml.cs"), StringComparison.Ordinal);
    }

    [Fact]
    public void RenameAndDisclosureHaveSeparateTargetsAndFocusStaysWithinTheEditor()
    {
        var footer = Source("MainWindow.ProjectGroups.cs");
        Assert.DoesNotContain("header.DoubleTapped", footer, StringComparison.Ordinal);
        Assert.Contains("name.DoubleTapped", footer, StringComparison.Ordinal);
        Assert.Equal(2, footer.Split("layout.LostFocus +=", StringSplitOptions.None).Length - 1);
        Assert.Contains("!layout.IsLoaded", footer, StringComparison.Ordinal);
    }

    [Fact]
    public void ProjectAndFullTakeAreKeyboardMenuAndDragSources()
    {
        Assert.Contains("IsDestination(row) || row.Kind == SidebarKind.Project", Source("Controls/ExplorerPane.cs"), StringComparison.Ordinal);
        var xaml = Source("MainWindow.xaml");
        Assert.Equal(2, xaml.Split("DragStarting=\"OpenProjectDragStarting\"", StringSplitOptions.None).Length - 1);
        Assert.Contains("{x:Bind ShelfCancelId}", xaml, StringComparison.Ordinal);
        var recent = Recent("take");
        Assert.Equal(recent.CancelAutomationId, new SidebarRow(SidebarKind.Recent, "recent") { Recent = recent }.ShelfCancelId);
        Assert.Equal("explorer.row.activity.inProgress.take.cancel", new SidebarRow(SidebarKind.ActivityRow, "explorer.row.activity.inProgress.take") { Recent = recent }.ShelfCancelId);
        var footer = Source("MainWindow.ProjectGroups.cs");
        Assert.Contains("member.AutomationId + \".cancel\"", footer, StringComparison.Ordinal);
        Assert.Contains("VcTintOnBrush", footer, StringComparison.Ordinal);
        Assert.Contains("await EditGroups", footer, StringComparison.Ordinal);
        Assert.Contains("outcome.Label)", footer, StringComparison.Ordinal);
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
