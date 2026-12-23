#if WIN_UI_TESTS
using System.Collections.Specialized;
using System.Text.Json;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Settings;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Ui.Tests;

/// <summary>The ADR-R29 sidebar: design §2 and §3.4.</summary>
public sealed class ShellViewModelTests
{
    [Fact]
    public void ImportSectionsSurviveRecentEvictionAndSettingsRoundTrip()
    {
        var day = DateTimeOffset.FromUnixTimeSeconds(1780000000);
        var imports = Enumerable.Range(1, 25).Select(number => new ImportedProject(
            new($"card-{number}", $"/saved/{number}.voxclip"), day, "/card/Product tips")).ToArray();
        var unrelated = new ImportedProject(new("unrelated", "/other/new.voxclip"), day, null);
        var legacy = new AppSettings("voxclip-settings/1");
        Assert.Empty(ProjectGroups.ReadImports(legacy));
        var restored = ProjectGroups.ReadImports(legacy.With(ProjectGroups.ImportsKey, ProjectGroups.EncodeImports(imports)));
        Assert.Equal(imports, restored);
        var sections = ProjectGroups.Automatic(ProjectGroups.AutomaticProjects(restored, [unrelated]), day, TimeZoneInfo.Utc);
        Assert.Equal(25, Assert.Single(sections.Skip(1)).Projects.Count);
        Assert.Equal(26, sections[0].Projects.Count);
    }

    [Fact]
    public void WorkspaceLayoutIsAnAppSettingAndCommandsKeepTheCurrentChoice()
    {
        var oldSettings = new AppSettings("voxclip-settings/1");
        Assert.Equal(WorkspaceVariant.ChatCentre, WorkspaceLayouts.Read(oldSettings));
        var shell = new ShellViewModel();
        var editor = WithSuggestion();
        shell.Update(editor, false, [], null);
        var clipRows = shell.ClipStripRows.ToArray();
        Assert.NotEmpty(clipRows);
        var commands = shell.LayoutCommands(variant => shell.SetWorkspaceVariant(variant));
        Assert.Equal(new[] { "Chat Centre", "Stage Centre", "Two-Pane Focus" }, commands.Select(command => command.Title));
        Assert.All(commands, command => Assert.True(command.IsEnabled));
        foreach (var (variant, command) in Enum.GetValues<WorkspaceVariant>().Zip(commands))
        {
            Assert.True(command.TryExecute());
            Assert.Same(command, Assert.Single(commands, item => item.IsChecked));
            Assert.Equal(clipRows, shell.ClipStripRows.ToArray());
            var saved = oldSettings.With(WorkspaceLayouts.SettingKey, JsonSerializer.SerializeToElement(variant.SettingValue()));
            var reopened = Assert.IsType<AppSettings>(JsonSerializer.Deserialize<AppSettings>(JsonSerializer.Serialize(saved)));
            Assert.Equal(variant, WorkspaceLayouts.Read(reopened));
        }
    }

    [Fact]
    public void ImportSectionsKeepLegacyRecentFoldersAndPreferRecordedFolders()
    {
        var day = DateTimeOffset.FromUnixTimeSeconds(1_780_000_000);
        var indexed = new ProjectGroupReference("indexed", "/saved/new.voxclip");
        var legacy = new ProjectGroupReference("legacy", "/saved/old.voxclip");
        var candidates = ProjectGroups.AutomaticProjects([new(indexed, day, "/card/Recorded")],
            [new(indexed, day, "/copied/Staging"), new(legacy, day, "/card/Legacy")]);
        var sections = ProjectGroups.Automatic(candidates, day, TimeZoneInfo.Utc).Skip(1).ToArray();

        Assert.Equal(legacy, Assert.Single(Assert.Single(sections, section => section.Name.StartsWith("Legacy · ")).Projects));
        Assert.Equal(indexed, Assert.Single(Assert.Single(sections, section => section.Name.StartsWith("Recorded · ")).Projects));
        Assert.Equal(2, sections.Length);
    }

    [Fact]
    public void ProjectGroupsAdvanceAtLocalMondayMidnightAndRezone()
    {
        var sunday = new DateTimeOffset(2026, 3, 8, 23, 59, 55, TimeSpan.Zero);
        var project = new ImportedProject(new("sunday", null), sunday, null);
        var east = TimeZoneInfo.CreateCustomTimeZone("East", TimeSpan.FromHours(2), "East", "East");
        var midnight = ProjectGroups.NextLocalMidnight(sunday, TimeZoneInfo.Utc);
        Assert.Equal(TimeSpan.FromSeconds(5), midnight - sunday);
        Assert.Single(ProjectGroups.Automatic([project], sunday, TimeZoneInfo.Utc)[0].Projects);
        Assert.Empty(ProjectGroups.Automatic([project], midnight, TimeZoneInfo.Utc)[0].Projects);
        Assert.Equal(TimeSpan.FromSeconds(79205), ProjectGroups.NextLocalMidnight(sunday, east) - sunday);
    }

    [Fact]
    public void KeyboardMembershipRequestTargetsTheFocusedRecentProject()
    {
        var editor = WithSuggestion();
        var shell = new ShellViewModel();
        var open = new RecentProject(@"C:\Takes\open.voxclip", "Open");
        var focused = new RecentProject(@"C:\Takes\focused.voxclip", "Focused");
        shell.Update(editor, false, [open, focused], open.Path);
        var row = Assert.Single(shell.ProjectRows, item => item.Recent == focused);
        var otherRow = Assert.Single(shell.ProjectRows, item => item.Kind == SidebarKind.RecentHeader);
        Assert.Equal(focused.GroupReference, ProjectGroups.MembershipTarget(row, null));
        Assert.Null(ProjectGroups.MembershipTarget(otherRow, null));
    }

    [Fact]
    public void ArrivingSuggestionKeepsAnInlineRename()
    {
        var sidebar = new ProjectGroupSidebarState();
        var offer = new ProjectGroupOffer("new-project", "scripted", "Interviews");
        var offerUpdates = new List<ProjectGroupOffer?>();
        sidebar.OfferChanged += () => offerUpdates.Add(sidebar.Offer);
        sidebar.SetOffer(offer);
        sidebar.SetOffer(offer);
        Assert.Equal(offer, Assert.Single(offerUpdates));
        // The suggestion is a list row under the project; the group being renamed keeps its footer signature, so its field stays.
        var settings = new AppSettings("voxclip-settings/1");
        var groups = ProjectGroups.Read(settings);
        var id = Assert.IsType<string>(groups.Create("Tips"));
        var shelf = Shelf.Project(settings, groups, [], [], null, true);
        ShelfEntry Renaming() => ShelfFooter.Entries(shelf, true, false, renaming: id).Single(entry => entry.Key == "group:" + id);
        var shell = new ShellViewModel();
        shell.Update(null, true, [], null, shelf);
        var before = ShelfFooter.Signature(Renaming(), groups);
        shell.GroupOffer = new("Interviews", false);
        shell.Update(null, true, [], null, shelf);
        Assert.Equal(before, ShelfFooter.Signature(Renaming(), groups));
        Assert.True(Renaming().Renaming);
    }

    private static RecentProject Listed(string path, string? id)
    {
        var row = new RecentProject(path, "Interview");
        if (id is null) row.Fail(missingFile: true);
        else row.Load(HomeViewModelTests.Fixture("interview-take.voxclip") with { Id = id }, false, DateTimeOffset.Now);
        return row;
    }

    private static readonly TimeSpan Wait = TimeSpan.FromSeconds(60);

    private static ProjectGroups Grouped(params ProjectGroupReference[] members)
    {
        var groups = ProjectGroups.Read(new AppSettings("voxclip-settings/1"));
        for (var index = 0; index < members.Length; index++) Assert.True(groups.Add(Assert.IsType<string>(groups.Create("Group " + index)), members[index]));
        return groups;
    }

    private static IEnumerable<string?> Paths(ProjectGroups groups) => groups.Entries.Select(entry => Assert.Single(entry.Projects).Path);

    [Fact]
    public void AMemberShowsItsVerifiedCopyOnlyUntilItsOwnFileIsBack()
    {
        // The local copy has other edits. The stored file is on a drive that is unplugged, then plugged in again.
        var member = new ProjectGroupReference("first", "E:\\Takes\\first.voxclip");
        ProjectGroupReference[] known = [new("first", "C:\\Takes\\first.voxclip")];
        var unplugged = new RecentProject(member.Path!, "Interview");
        unplugged.Fail(missingFile: ShelfRecovery.NotFound(ShelfRecovery.Parent(member.Path, "E:\\", path => path.StartsWith("C:", StringComparison.Ordinal)).Path) == "notFound");
        Assert.Null(ProjectGroups.VerifiedPath(member, unplugged, known));
        Assert.Equal(new ShelfLine(ShelfLineKind.Warning, "Can't read project"), unplugged.ShelfLine);
        Assert.Null(ProjectGroups.VerifiedPath(member, Listed(member.Path!, "first"), known));
        // On a drive that is there, a deleted file's row shows the copy, and goes back when the file does.
        Assert.Equal(known[0].Path, ProjectGroups.VerifiedPath(member, Listed(member.Path!, null), known));
        Assert.Null(ProjectGroups.VerifiedPath(member, Listed(member.Path!, "first"), known));
    }

    [Fact]
    public async Task OpeningAMovedProjectSavesItsPathInItsGroups()
    {
        var opened = new ProjectGroupReference("first", "/new/first.voxclip");
        var groups = Grouped(new("first", "/old/first.voxclip"), new("first", "/reused/first.voxclip"), new("first", "/copies/first.voxclip"),
            new("first", "/unplugged/first.voxclip"), new("first", null), opened, new("second", "/old/first.voxclip"));
        var reads = new List<string>();
        await ProjectGroups.FollowAsync(groups, opened, path =>
        {
            reads.Add(path);
            return Task.FromResult<(string, string?)>(path switch
            {
                "/old/first.voxclip" => ("notFound", null),
                "/reused/first.voxclip" => ("read", "third"),
                "/copies/first.voxclip" => ("read", "first"),
                _ => ("readError", null),
            });
        }, save => Assert.True(save(groups))).WaitAsync(Wait, TestContext.Current.CancellationToken);
        // Each stored path is read at that moment, and only a file that is gone or holds another project gives its place up.
        Assert.Equal(["/copies/first.voxclip", "/old/first.voxclip", "/reused/first.voxclip", "/unplugged/first.voxclip"], reads.Order());
        Assert.Equal([opened.Path, opened.Path, "/copies/first.voxclip", "/unplugged/first.voxclip", opened.Path, opened.Path, "/old/first.voxclip"], Paths(groups));
        // The settings keep it, so it is there after a restart.
        var settings = new AppSettings("voxclip-settings/1").With(ProjectGroups.Key, groups.Encode());
        Assert.Equal(Paths(groups), Paths(ProjectGroups.Read(settings)));
    }

    [Fact]
    public async Task AMemberChangedDuringItsCheckIsLeftAloneAndAStalledOneHoldsUpNothing()
    {
        var opened = new ProjectGroupReference("first", "/new/first.voxclip");
        var groups = Grouped(new("first", "/old/first.voxclip"), new("first", "/located/first.voxclip"), new("first", "/stalled/first.voxclip"));
        var reads = new[] { "/old/first.voxclip", "/located/first.voxclip", "/stalled/first.voxclip" }
            .ToDictionary(path => path, _ => new TaskCompletionSource<(string, string?)>());
        var follow = ProjectGroups.FollowAsync(groups, opened, path => reads[path].Task, save => save(groups));
        // Locate finds the second one before its check ends.
        Assert.True(groups.RepairMembers(member => member.Path == "/located/first.voxclip" ? "/found/first.voxclip" : null));
        reads["/located/first.voxclip"].SetResult(("notFound", null));
        reads["/old/first.voxclip"].SetResult(("notFound", null));
        Assert.Equal([opened.Path, "/found/first.voxclip", "/stalled/first.voxclip"], Paths(groups));
        Assert.False(follow.IsCompleted);
        // The file is back when its check ends.
        reads["/stalled/first.voxclip"].SetResult(("read", "first"));
        await follow.WaitAsync(Wait, TestContext.Current.CancellationToken);
        Assert.Equal([opened.Path, "/found/first.voxclip", "/stalled/first.voxclip"], Paths(groups));
    }

    [Fact]
    public async Task TwoWindowsOpenOneFileOnce()
    {
        var opening = new OpeningFiles<string>();
        var opens = new List<string>();
        foreach (var end in new Action<TaskCompletionSource>[] { open => open.SetResult(), open => open.SetException(new IOException("gone")), open => open.SetCanceled(TestContext.Current.CancellationToken) })
        {
            var media = new TaskCompletionSource();
            var first = opening.RunAsync(@"C:\Takes\a.voxclip", "first", take =>
            {
                // An import takes the project it makes beside the video, then its fallback in the Autosave folder.
                opens.Add("first");
                take(@"C:\Takes\new.voxclip");
                take(@"C:\Data\Autosave\new.voxclip");
                return media.Task;
            });
            // The same file, still opening: the first window comes forward. Another file opens as usual.
            Assert.Equal("first", await opening.RunAsync(@"C:\TAKES\A.voxclip", "second", _ => { opens.Add("second"); return Task.CompletedTask; }));
            foreach (var made in new[] { @"C:\Takes\new.voxclip", @"C:\Data\AUTOSAVE\new.voxclip" })
                Assert.Equal("first", await opening.RunAsync(made, "second", _ => { opens.Add("second"); return Task.CompletedTask; }));
            Assert.Null(await opening.RunAsync(@"C:\Takes\b.voxclip", "second", _ => Task.CompletedTask));
            end(media);
            await ((Task)first).ContinueWith(_ => { }, TestContext.Current.CancellationToken, TaskContinuationOptions.None, TaskScheduler.Default).WaitAsync(Wait, TestContext.Current.CancellationToken);
            Assert.Equal(["first"], opens);
            // Opened, failed or cancelled, the path is free again.
            foreach (var path in new[] { @"Takes\a", @"Takes\new", @"Data\Autosave\new" }) Assert.Null(await opening.RunAsync($@"C:\{path}.voxclip", "second", _ => Task.CompletedTask));
            opens.Clear();
        }
    }

    [Fact]
    public void AReusedFileNameNeverStandsForTheMember()
    {
        var stored = new ProjectGroupReference("original", "/takes/a.voxclip");
        ProjectGroupReference[] known = [new("original", "/takes/a copy.voxclip")];
        Assert.Equal("/takes/a copy.voxclip", ProjectGroups.VerifiedPath(stored, Listed(stored.Path!, "replacement"), known));
        Assert.Null(ProjectGroups.VerifiedPath(stored, Listed(stored.Path!, "replacement"), []));
        // An unfinished read decides nothing, and a file that is there but unreadable may come back.
        Assert.Null(ProjectGroups.VerifiedPath(stored, new RecentProject(stored.Path!, "a"), known));
        var unreadable = new RecentProject(stored.Path!, "a");
        unreadable.Fail();
        Assert.Null(ProjectGroups.VerifiedPath(stored, unreadable, known));
    }

    [Fact]
    public void ActivityShowsAMemberWhoseFileNameWasReusedAsMissing()
    {
        var settings = new AppSettings("voxclip-settings/1");
        settings.Set(ShelfView.Key, System.Text.Json.JsonSerializer.SerializeToElement("activity"));
        var member = new ProjectGroupReference("original", "/takes/a.voxclip");
        var models = new ShelfMemberModels();
        var row = models.ForMember(member, Listed(member.Path!, "replacement"));
        Assert.Equal(member, row.GroupReference);
        Assert.Equal(new ShelfLine(ShelfLineKind.Warning, "Project missing"), row.ShelfLine);
        Assert.Same(row, models.ForMember(member, Listed(member.Path!, "replacement")));
        var healthy = Listed(member.Path!, "original");
        Assert.Same(healthy, models.ForMember(member, healthy));
        var shell = new ShellViewModel();
        shell.UpdateProjects(settings, true, [row], new(), null, "", []);
        Assert.Equal("explorer.row.activity.needsYou.original", shell.ProjectRows[^1].Key);
    }

    [Fact]
    public async Task AFileClickedAgainAfterItsOpenWasCancelledStillOpens()
    {
        // The cancelled open is still letting go of the window, whose navigation runs one open at a time.
        var opening = new OpeningFiles<string>();
        TaskCompletionSource cancelled = new(), again = new();
        var ran = false;
        var first = opening.RunAsync("/share/a.voxclip", "first", _ => cancelled.Task);
        var second = opening.RunAsync("/share/a.voxclip", "first", _ => { ran = true; return again.Task; });
        Assert.True(ran);
        cancelled.SetResult();
        Assert.Null(await first.WaitAsync(Wait, TestContext.Current.CancellationToken));
        // The path stays taken until the second one ends too.
        Assert.Equal("first", await opening.RunAsync("/share/a.voxclip", "second", _ => Task.CompletedTask));
        again.SetResult();
        Assert.Null(await second.WaitAsync(Wait, TestContext.Current.CancellationToken));
        Assert.Null(await opening.RunAsync("/share/a.voxclip", "second", _ => Task.CompletedTask));
    }

    [Fact]
    public async Task AClickOpensAFileWhoseRowIsStillLoadingAndOnlyOnce()
    {
        var opener = new ShelfOpener();
        var opened = new List<string>();
        Task Act(string path, string read, string? id)
        {
            opened.Add($"{path} {ShelfRecovery.Opening(read, id, null, false)}");
            return Task.CompletedTask;
        }
        var reading = new TaskCompletionSource<(string, string?)>();
        var first = opener.RunAsync("/takes/a.voxclip", () => reading.Task, (read, id, _) => Act("a", read, id));
        await opener.RunAsync("/TAKES/a.voxclip", () => Task.FromResult<(string, string?)>(("read", "a")), (read, id, _) => Act("twice", read, id));
        Assert.Empty(opened);
        reading.SetResult(("read", "a"));
        await first;
        Assert.Equal(["a open"], opened);

        // A later click on another file wins over one that is still being read, and the first file can be clicked again.
        var slow = new TaskCompletionSource<(string, string?)>();
        var waiting = opener.RunAsync("/share/slow.voxclip", () => slow.Task, (read, id, _) => Act("slow", read, id));
        await opener.RunAsync("/takes/b.voxclip", () => Task.FromResult<(string, string?)>(("notFound", null)), (read, id, _) => Act("b", read, id));
        slow.SetResult(("read", "slow"));
        await waiting;
        Assert.Equal(["a open", "b repair"], opened);
        await opener.RunAsync("/share/slow.voxclip", () => Task.FromResult<(string, string?)>(("read", "slow")), (read, id, _) => Act("slow", read, id));
        Assert.Equal("slow open", opened[^1]);
    }

    [Fact]
    public async Task TheLastClickWins()
    {
        var opener = new ShelfOpener();
        var opened = new List<string>();
        var reading = new TaskCompletionSource<(string, string?)>();
        // The first file's read ends well after a click on a missing file showed its repair, which reads nothing.
        var pending = opener.RunAsync("/share/a.voxclip", () => reading.Task, (_, _, _) => { opened.Add("a"); return Task.CompletedTask; });
        opener.Cancel(except: "/takes/gone.voxclip");
        reading.SetResult(("read", "a"));
        await pending.WaitAsync(Wait, TestContext.Current.CancellationToken);
        Assert.Empty(opened);

        // A later click also takes back a project that is still being loaded.
        var loading = new TaskCompletionSource();
        var click = CancellationToken.None;
        pending = opener.RunAsync("/share/a.voxclip", () => Task.FromResult<(string, string?)>(("read", "a")), (_, _, token) => { click = token; return loading.Task; });
        opener.Cancel(except: "/SHARE/a.voxclip");
        Assert.False(click.IsCancellationRequested);
        await opener.RunAsync("/takes/b.voxclip", () => Task.FromResult<(string, string?)>(("read", "b")), (_, _, _) => { opened.Add("b"); return Task.CompletedTask; });
        Assert.True(click.IsCancellationRequested);
        loading.SetResult();
        await pending.WaitAsync(Wait, TestContext.Current.CancellationToken);
        Assert.Equal(["b"], opened);
        await opener.RunAsync("/share/a.voxclip", () => Task.FromResult<(string, string?)>(("read", "a")), (_, _, _) => { opened.Add("a"); return Task.CompletedTask; });
        Assert.Equal(["b", "a"], opened);
    }

    [Fact]
    public void ProjectGroupsRoundTripWithoutChangingOtherSettings()
    {
        var legacy = new AppSettings("voxclip-settings/1");
        legacy.Set("general.recentProjects", System.Text.Json.JsonSerializer.SerializeToElement(new[] { "/takes/first.voxclip" }));
        var groups = ProjectGroups.Read(legacy);
        Assert.Empty(groups.Entries);
        var first = Assert.IsType<string>(groups.Create(" Product tips "));
        var second = Assert.IsType<string>(groups.Create("Interviews"));
        Assert.Null(groups.Create("product TIPS"));
        Assert.True(groups.Move(second, -1));
        Assert.True(groups.Rename(second, "Weekly Q&A"));
        var take = new ProjectGroupReference("first", "/takes/first.voxclip");
        Assert.True(groups.Add(first, take));
        Assert.False(groups.Add(first, take));
        Assert.True(groups.Add(first, new("second", null)));
        Assert.True(groups.RepairMembers(member => member.Id == "second" ? "/takes/second.voxclip" : null));
        Assert.True(groups.Add(second, take));
        var restored = ProjectGroups.Read(legacy.With(ProjectGroups.Key, groups.Encode()));
        Assert.Equal(new[] { "Weekly Q&A", "Product tips" }, restored.Entries.Select(group => group.Name));
        Assert.Equal(new[] { "/takes/first.voxclip", "/takes/second.voxclip" }, restored.Entries.Last().Projects.Select(project => project.Path));
        Assert.True(groups.Remove(first, "second"));
        Assert.True(groups.Delete(first));
        Assert.Equal(take, Assert.Single(Assert.Single(groups.Entries).Projects));
    }

    [Fact]
    public void AutomaticProjectSectionsUseCreationWeekAndImportFolderDay()
    {
        using var fixture = FixtureLoader.ReadJson("fixtures/project-groups/automatic-sections.json");
        var vector = fixture.RootElement;
        var projects = vector.GetProperty("projects").Deserialize<ImportedProject[]>(new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
        var sections = ProjectGroups.Automatic(projects, vector.GetProperty("now").GetDateTimeOffset(), TimeZoneInfo.Utc);
        Assert.Equal(vector.GetProperty("names").Deserialize<string[]>(), sections.Select(group => group.Name));
        Assert.Equal(vector.GetProperty("members").Deserialize<string[][]>(), sections.Select(group => group.Projects.Select(project => project.Id).ToArray()).ToArray());
    }

    [Theory]
    [InlineData(null, "Doesn’t hold together: Introduce the brass compass.", "Not holding together", "Not holding together")]
    [InlineData(ClipListenThroughVerdict.SkipReason.Unavailable, "Check unavailable", "Kept", "Pending")]
    [InlineData(ClipListenThroughVerdict.SkipReason.Metered, "Not checked: the connector is billed per request", "Kept", "Pending")]
    public void StripShowsAndSpeaksListenThroughState(ClipListenThroughVerdict.SkipReason? notChecked,
        string checkLabel, string keptStatus, string pendingStatus)
    {
        var editor = WithListenThrough(notChecked);
        var shell = new ShellViewModel();
        shell.Update(editor, false, [], null);
        var kept = shell.ClipStripRows.Single(row => row.Kind == SidebarKind.Clip);
        var pending = shell.ClipStripRows.Single(row => row.Kind == SidebarKind.Suggestion);

        Assert.Equal(keptStatus, kept.StripStatus);
        Assert.Equal(pendingStatus, pending.StripStatus);
        Assert.EndsWith($", {keptStatus}, {checkLabel}", kept.AccessibleName);
        Assert.EndsWith($", {pendingStatus}, {checkLabel}", pending.AccessibleName);
    }

    [Fact]
    public void StripDropsTheProblemStateWhenAnEditClearsTheVerdict()
    {
        var editor = WithListenThrough();
        var shell = new ShellViewModel();
        shell.Update(editor, false, [], null);
        editor.Changed += (_, _) => shell.Update(editor, false, [], null);
        var kept = shell.ClipStripRows.Single(row => row.Kind == SidebarKind.Clip);
        var pending = shell.ClipStripRows.Single(row => row.Kind == SidebarKind.Suggestion);
        Assert.Equal("Not holding together", kept.StripStatus);
        Assert.Equal("Not holding together", pending.StripStatus);

        editor.Select(editor.Index("w2"));
        editor.CutSelection();
        Assert.Equal("Kept", kept.StripStatus);
        Assert.EndsWith(", Kept, Not checked", kept.AccessibleName);
        Assert.Equal("Not holding together", pending.StripStatus);

        editor.Select(editor.Index("w5"));
        editor.CutSelection();
        Assert.Equal("Pending", pending.StripStatus);
        Assert.EndsWith(", Pending, Not checked", pending.AccessibleName);
    }

    private static EditorViewModel WithListenThrough(ClipListenThroughVerdict.SkipReason? notChecked = null)
    {
        var project = Fixture("interview-take.voxclip");
        var words = new[] { "Find", "the", "compass", "Follow", "the", "needle" }.Select((text, index) =>
            new TimedWord($"w{index + 1}", text, WordKind.Word, index, index + 0.8, null, null, null, null, TimingSource.Native)).ToArray();
        var verdict = new ClipListenThroughVerdict(false, notChecked is null ? "Introduce the brass compass." : null) { NotChecked = notChecked };
        var kept = new ClipRange("kept", "w1", "w3", "Compass", ClipOrigin.Manual, null, null, true) { ListenThrough = verdict };
        var pending = new ClipRange("pending", "w4", "w6", "Needle", ClipOrigin.Ai, null, null, false) { ListenThrough = verdict };
        return new EditorViewModel(project with { Transcript = project.Transcript! with { Words = words },
            Edits = new ProjectEdits(1, 0.15, [], [], new Dictionary<string, string>(), [kept, pending], null) });
    }

    private static Project Fixture(string name)
    {
        for (var directory = new DirectoryInfo(AppContext.BaseDirectory); directory is not null; directory = directory.Parent)
        {
            var path = Path.Combine(directory.FullName, "shared", "fixtures", "projects", name);
            if (File.Exists(path)) return ProjectSerialization.Deserialize(File.ReadAllText(path));
        }
        throw new FileNotFoundException("Shared project fixture not found.", name);
    }

    /// <summary>The long-take fixture with its AI clip left unchecked: one kept manual clip and one suggestion.</summary>
    private static EditorViewModel WithSuggestion()
    {
        var project = Fixture("clip-from-long-take.voxclip");
        var clips = project.Edits.Clips.Select(clip => clip.Origin == ClipOrigin.Ai ? clip with { Selected = false } : clip).ToArray();
        return new EditorViewModel(project with { Edits = project.Edits with { Clips = clips, ActiveClipId = null } });
    }

    /// <summary>Design §2: while Home shows, the editor is hidden, so the project's clip, suggestion, Suggested and none-found
    /// rows only navigate. Keep, Dismiss, Rename, Remove, Export clip…, Keep all and Find clips… come back with the editor,
    /// on the same row instances.</summary>
    [Fact]
    public void OnHomeTheProjectsRowsOnlyNavigate()
    {
        var editor = WithSuggestion();
        var shell = new ShellViewModel { NoneFound = "No clips found. Try another preset." };
        shell.Update(editor, true, [], null);
        SidebarKind[] project = [SidebarKind.Clip, SidebarKind.SuggestedHeader, SidebarKind.Suggestion, SidebarKind.NoneFound];
        var rows = shell.Rows.Where(row => project.Contains(row.Kind)).ToArray();
        Assert.Equal(project, rows.Select(row => row.Kind));
        Assert.All(rows, row => Assert.False(row.Edits, row.Key));
        Assert.DoesNotContain(shell.Rows, row => row.Kind == SidebarKind.Action);
        shell.Update(editor, false, [], null);
        Assert.All(rows, row => Assert.Contains(row, shell.Rows));
        Assert.All(rows, row => Assert.True(row.Edits, row.Key));
        shell.Update(editor, true, [], null);
        Assert.All(rows, row => Assert.False(row.Edits, row.Key));
    }

    [Fact]
    public void EditorRowsFollowTheSharedOrder()
    {
        var editor = WithSuggestion();
        var shell = new ShellViewModel();
        shell.Update(editor, false, [], null);
        Assert.Equal(new[] { SidebarKind.Home, SidebarKind.Separator, SidebarKind.Project, SidebarKind.FullTake, SidebarKind.ClipsHeader, SidebarKind.Clip,
            SidebarKind.SuggestedHeader, SidebarKind.Suggestion, SidebarKind.OutlineHeader }
            .Concat(Enumerable.Repeat(SidebarKind.Outline, editor.Paragraphs.Count))
            .Concat([SidebarKind.Separator, SidebarKind.Action, SidebarKind.Action]),
            shell.Rows.Select(row => row.Kind));
        var kept = shell.Rows.Single(row => row.Kind == SidebarKind.Clip);
        var suggestion = shell.Rows.Single(row => row.Kind == SidebarKind.Suggestion);
        Assert.Equal(("1", "Iga sõna asukoht"), (kept.Number, kept.Title));
        Assert.Equal(("2", "Miks sõnade kaupa on kiirem"), (suggestion.Number, suggestion.Title));
        Assert.StartsWith("Clip 1, Iga sõna asukoht, ", kept.AccessibleName);
        Assert.StartsWith("Suggested clip 2, Miks sõnade kaupa on kiirem, ", suggestion.AccessibleName);
        Assert.EndsWith(", Not checked", suggestion.AccessibleName);
        Assert.EndsWith(", Not checked", kept.AccessibleName);
        Assert.Equal(" · Suggested · Not checked", suggestion.MetaStatus);
        Assert.Equal(suggestion.MetaTime + suggestion.MetaStatus, suggestion.Meta);
        Assert.Matches(@"^\d+:\d{2}$", kept.MetaTime);
        Assert.Equal(" · Not checked", kept.MetaStatus);
        Assert.Equal(kept.MetaTime + kept.MetaStatus, kept.Meta);
        Assert.Equal("Suggested", shell.Rows.Single(row => row.Kind == SidebarKind.SuggestedHeader).Title);
        Assert.Equal("Sõnade kaupa lõikamine", shell.Rows.Single(row => row.Kind == SidebarKind.Project).Title);
        Assert.Equal("voxclip-demo.mp4", shell.Rows.Single(row => row.Kind == SidebarKind.Project).Detail);
        Assert.Equal(["New clip from selection", "Find clips with AI"], shell.Rows.Where(row => row.Kind == SidebarKind.Action).Select(row => row.Title));
        Assert.Equal(["Ctrl+Alt+K", "Ctrl+Shift+K"], shell.Rows.Where(row => row.Kind == SidebarKind.Action).Select(row => row.Detail));
    }

    [Fact]
    public void FullTakeNamesItsEditedLength()
    {
        var editor = WithSuggestion();
        var shell = new ShellViewModel();
        shell.Update(editor, false, [], null);
        var full = shell.Rows.Single(row => row.Kind == SidebarKind.FullTake);
        Assert.Equal(EditorViewModel.Duration(editor.FullTakeDuration), full.Meta);
        Assert.Equal($"Full take, {ShellViewModel.Spoken(editor.FullTakeDuration)} after cuts", full.AccessibleName);
        shell.TakeMedia = new MediaTile("take", null, null, new MediaStatus.Missing());
        shell.Update(editor, false, [], null);
        Assert.Equal($"Full take, video not found, {ShellViewModel.Spoken(editor.FullTakeDuration)} after cuts", full.AccessibleName);
        Assert.InRange(editor.FullTakeDuration, 1, editor.Project.Media.Source.DurationSeconds);
    }

    [Theory]
    [InlineData(0, "0 seconds")]
    [InlineData(1, "1 second")]
    [InlineData(20.4, "20 seconds")]
    [InlineData(60, "1 minute")]
    [InlineData(130, "2 minutes 10 seconds")]
    [InlineData(61, "1 minute 1 second")]
    public void SpokenLengthsReadNaturally(double seconds, string expected) => Assert.Equal(expected, ShellViewModel.Spoken(seconds));

    [Fact]
    public void RowsKeepTheirInstancesAcrossRebuilds()
    {
        var editor = WithSuggestion();
        var shell = new ShellViewModel();
        shell.Update(editor, false, [], null);
        var before = shell.Rows.ToArray();
        var changes = new List<NotifyCollectionChangedEventArgs>();
        shell.Rows.CollectionChanged += (_, change) => changes.Add(change);
        shell.Update(editor, false, [], null);
        Assert.Equal(before, shell.Rows);
        Assert.Empty(changes);
        editor.Select(0); editor.Select(2, true);
        var newClip = editor.MakeClip();
        Assert.NotNull(newClip);
        shell.Update(editor, false, [], null);
        Assert.Equal(2, changes.Count);
        Assert.All(changes, change => Assert.Equal(NotifyCollectionChangedAction.Add, change.Action));
        var added = changes.Select(change => Assert.Single(change.NewItems!.Cast<SidebarRow>())).ToArray();
        Assert.Contains(added, row => row.Kind == SidebarKind.Clip && row.ClipId == newClip);
        Assert.Contains(added, row => row.Key == "action:add-part" && !row.IsEnabled);
        Assert.All(before, row => Assert.Contains(row, shell.Rows));
        var numbers = shell.Rows.Where(row => row.Kind is SidebarKind.Clip or SidebarKind.Suggestion).Select(row => row.Number);
        Assert.Equal(["1", "2", "3"], numbers);
    }

    [Fact]
    public void ScopeRowFollowsTheActiveClipAndFallsBackToFullTake()
    {
        var editor = WithSuggestion();
        var shell = new ShellViewModel();
        shell.Update(editor, false, [], null);
        Assert.Equal(SidebarKind.FullTake, shell.ScopeRow(null)!.Kind);
        var suggestion = editor.Clips.Single(ShellViewModel.IsSuggestion);
        Assert.True(editor.Apply(new EditOperation.SetActiveClip(suggestion.Id)));
        shell.Update(editor, false, [], null);
        var active = shell.ScopeRow(editor.State!.ActiveClipId)!;
        Assert.Equal((SidebarKind.Suggestion, suggestion.Id, true), (active.Kind, active.ClipId, active.IsActive));
        Assert.All(shell.Rows.Where(row => row.ClipId is not null && row != active), row => Assert.False(row.IsActive));
        Assert.Equal(SidebarKind.FullTake, shell.ScopeRow("missing")!.Kind);
    }

    [Fact]
    public void WorkspacePreservesHomeRecentOrderAndKeepsTheSameProjectMetadata()
    {
        var editor = WithSuggestion();
        var shell = new ShellViewModel();
        var current = new RecentProject(@"C:\Projects\Evening.voxclip", "Evening");
        var other = new RecentProject(@"C:\Projects\Morning.voxclip", "Morning");
        shell.Update(editor, false, [current, other], current.Path);
        Assert.Equal([current, other], shell.ProjectRows.Where(row => row.Kind == SidebarKind.Recent).Select(row => row.Recent));
        Assert.DoesNotContain(shell.ProjectRows, row => row.Kind == SidebarKind.FullTake);
        Assert.Contains(shell.ClipToolRows, row => row.Kind == SidebarKind.FullTake);
    }

    [Fact]
    public void HomeKeepsTheProjectSectionWithoutActionsAndListsOtherRecents()
    {
        var editor = WithSuggestion();
        var shell = new ShellViewModel();
        var recent = Enumerable.Range(0, 15).Select(index => new RecentProject($@"C:\Projects\take-{index}.voxclip", $"take-{index}")).ToArray();
        shell.Update(editor, true, recent, @"c:\projects\TAKE-0.voxclip");
        Assert.DoesNotContain(shell.Rows, row => row.Kind == SidebarKind.Action);
        Assert.Contains(shell.Rows, row => row.Kind == SidebarKind.FullTake);
        var recents = shell.Rows.Where(row => row.Kind == SidebarKind.Recent).ToArray();
        Assert.Equal(ShellViewModel.RecentLimit, recents.Length);
        Assert.DoesNotContain(recents, row => row.Recent!.Path.EndsWith("take-0.voxclip", StringComparison.Ordinal));
        Assert.Equal("take-1", recents[0].Title);
        Assert.Equal(SidebarKind.RecentHeader, shell.Rows[shell.Rows.IndexOf(recents[0]) - 1].Kind);
        shell.Update(null, true, recent, null);
        Assert.Equal([SidebarKind.Home, SidebarKind.Separator, SidebarKind.RecentHeader], shell.Rows.Take(3).Select(row => row.Kind));
        Assert.Equal("take-0", shell.Rows.First(row => row.Kind == SidebarKind.Recent).Title);
    }

    [Fact]
    public void ActionsFollowSelectionAndTranscript()
    {
        var editor = WithSuggestion();
        var shell = new ShellViewModel();
        shell.Update(editor, false, [], null);
        Assert.False(shell.Rows.Single(row => row.Key == "action:make").IsEnabled);
        Assert.True(shell.Rows.Single(row => row.Key == "action:find").IsEnabled);
        editor.Select(3);
        shell.Update(editor, false, [], null);
        Assert.True(shell.Rows.Single(row => row.Key == "action:make").IsEnabled);
        editor.Busy = true;
        shell.Update(editor, false, [], null);
        Assert.All(shell.Rows.Where(row => row.Kind == SidebarKind.Action), row => Assert.False(row.IsEnabled));
    }

    [Fact]
    public void EmptyRowSitsUnderClipsUntilThereIsAClip()
    {
        var editor = WithSuggestion();
        foreach (var clip in editor.Clips.ToArray()) Assert.True(editor.Remove(clip.Id));
        var shell = new ShellViewModel();
        shell.Update(editor, false, [], null);
        var empty = shell.Rows.Single(row => row.Kind == SidebarKind.Empty);
        Assert.Equal(SidebarKind.ClipsHeader, shell.Rows[shell.Rows.IndexOf(empty) - 1].Kind);
        Assert.Equal("No clips yet. Select words and press Ctrl+Alt+K.", empty.Title);
        shell.Finding = "Claude Code · reading 2:10 of transcript";
        shell.Update(editor, false, [], null);
        Assert.DoesNotContain(shell.Rows, row => row.Kind == SidebarKind.Empty);
        shell.Finding = null;
        editor.Select(0); editor.Select(2, true);
        Assert.NotNull(editor.MakeClip());
        shell.Update(editor, false, [], null);
        Assert.DoesNotContain(shell.Rows, row => row.Kind == SidebarKind.Empty);
    }

    [Fact]
    public void FindingRowSitsUnderSuggestedWithItsConnectorLine()
    {
        var editor = WithSuggestion();
        var shell = new ShellViewModel { Finding = "Claude Code · reading 2:10 of transcript" };
        shell.Update(editor, false, [], null);
        Assert.Equal([SidebarKind.SuggestedHeader, SidebarKind.Suggestion, SidebarKind.Finding, SidebarKind.OutlineHeader],
            shell.Rows.SkipWhile(row => row.Kind != SidebarKind.SuggestedHeader).Take(4).Select(row => row.Kind));
        var finding = shell.Rows.Single(row => row.Kind == SidebarKind.Finding);
        Assert.Equal(("Finding clips…", "Claude Code · reading 2:10 of transcript"), (finding.Title, finding.Detail));
        Assert.True(editor.Dismiss(editor.Clips.Single(ShellViewModel.IsSuggestion).Id));
        shell.Update(editor, false, [], null);
        Assert.Equal([SidebarKind.Clip, SidebarKind.SuggestedHeader, SidebarKind.Finding],
            shell.Rows.SkipWhile(row => row.Kind != SidebarKind.Clip).Take(3).Select(row => row.Kind));
        Assert.Equal("Suggested", shell.Rows.Single(row => row.Kind == SidebarKind.SuggestedHeader).Title);
        shell.Finding = null;
        shell.Update(editor, false, [], null);
        Assert.DoesNotContain(shell.Rows, row => row.Kind is SidebarKind.Finding or SidebarKind.SuggestedHeader);
    }

    [Fact]
    public void CalloutFollowsTheActionsOnlyInTheEditor()
    {
        var editor = WithSuggestion();
        var shell = new ShellViewModel { Callout = ClipCallouts.NoConnector };
        shell.Update(editor, false, [], null);
        var callout = shell.Rows[^1];
        Assert.Equal((SidebarKind.Callout, "Choose how VoxClip finds clips: your API key, a model on this computer, or an installed CLI.",
            "You can also select words and press Ctrl+Alt+K to make a clip yourself.", "Set up AI…", true),
            (callout.Kind, callout.Title, callout.Detail, callout.Action, callout.HasAction));
        Assert.Equal(SidebarKind.Action, shell.Rows[^2].Kind);
        shell.Callout = ClipCallouts.NotReady(ConnectorId.Codex, "Codex (installed CLI)", new ConnectorStatus.CliMissing(), "Install Codex, then run codex login.", null);
        shell.Update(editor, false, [], null);
        Assert.Same(callout, shell.Rows[^1]);
        Assert.Equal(("", "Codex isn't installed. Install Codex, then run codex login. Your edits are saved.", false),
            (callout.Title, callout.Detail, callout.HasAction));
        shell.Update(editor, true, [], null);
        Assert.DoesNotContain(shell.Rows, row => row.Kind == SidebarKind.Callout);
    }

    /// <summary>The connector Find clips and its callout's Retry use comes from the current llm.connector value (AI spec §11
    /// gate 4); an empty or unknown setting is "Clips: no connector". FindClipsJob re-reads the setting before each run, which
    /// only the native walk exercises.</summary>
    [Fact]
    public void ChosenConnectorComesFromTheCurrentSetting()
    {
        string[] catalogue = ["anthropic", "ollama", "codex"];
        Assert.Equal("ollama", ClipCallouts.Chosen("ollama", catalogue, id => id));
        Assert.Equal("anthropic", ClipCallouts.Chosen("anthropic", catalogue, id => id));
        Assert.Null(ClipCallouts.Chosen("", catalogue, id => id));
        Assert.Null(ClipCallouts.Chosen("apple-foundation", catalogue, id => id));
        Assert.Equal(("Choose how VoxClip finds clips: your API key, a model on this computer, or an installed CLI.", "Set up AI…"),
            (ClipCallouts.NoConnector.Title, ClipCallouts.NoConnector.Action));
    }

    /// <summary>Design §13's callout rows and AI spec §5's messages, each ending "Your edits are saved." once (AI spec §5).</summary>
    [Fact]
    public void ClipCalloutsUseTheDesignCopy()
    {
        static (string, string) Read(SidebarCallout callout) => (callout.Message, callout.Action);
        Assert.Equal(("Claude Code isn't signed in. Open Terminal, run claude, and sign in. Your edits are saved.", "Sign-in help"),
            Read(ClipCallouts.NotReady(ConnectorId.ClaudeCode, "Claude Code (installed CLI)", new ConnectorStatus.CliSignedOut(), null, "Open Terminal, run claude, and sign in.")));
        Assert.Equal(("Ollama isn't running at http://127.0.0.1:11434. Start Ollama and try again. Your edits are saved.", ""),
            Read(ClipCallouts.NotReady(ConnectorId.Ollama, "Ollama", new ConnectorStatus.NotRunning("http://127.0.0.1:11434"), null, null)));
        Assert.Equal(("LM Studio's server isn't running at http://127.0.0.1:1234. Start it from LM Studio's Developer tab. Your edits are saved.", ""),
            Read(ClipCallouts.NotReady(ConnectorId.LmStudio, "LM Studio", new ConnectorStatus.NotRunning("http://127.0.0.1:1234"), null, null)));
        Assert.Equal(("Add your Anthropic API key in Settings › Providers & Keys. Your edits are saved.", "Retry"),
            Read(ClipCallouts.NotReady(ConnectorId.Anthropic, "Anthropic", new ConnectorStatus.NeedsKey(), null, null)));
        Assert.Equal(("Ollama has no chat models. Run `ollama pull <model>`, then refresh. Your edits are saved.", "Retry"),
            Read(ClipCallouts.NotReady(ConnectorId.Ollama, "Ollama", new ConnectorStatus.NoModels(), null, null)));
        Assert.Equal(("Load or download a model in LM Studio, then refresh. Your edits are saved.", "Retry"),
            Read(ClipCallouts.NotReady(ConnectorId.LmStudio, "LM Studio", new ConnectorStatus.NoModels(), null, null)));
        Assert.Equal(("Your Codex 0.9.1 is too old for VoxClip. Update it, then try again. Your edits are saved.", "Retry"),
            Read(ClipCallouts.NotReady(ConnectorId.Codex, "Codex (installed CLI)", new ConnectorStatus.CliTooOld("0.9.1", ["--json"]), null, null)));
        Assert.Equal(("Your Claude Code is too old for VoxClip. Update it, then try again. Your edits are saved.", "Retry"),
            Read(ClipCallouts.NotReady(ConnectorId.ClaudeCode, "Claude Code (installed CLI)", new ConnectorStatus.CliTooOld("unknown", []), null, null)));
        Assert.Equal(("The model returned clips VoxClip can't use. Try again. Your edits are saved.", "Retry"),
            Read(ClipCallouts.Failed("The model returned clips VoxClip can't use. Try again. Your edits are saved.")));
        Assert.Equal(("You're offline. Your edits are saved.", "Retry"), Read(ClipCallouts.Failed("You're offline.")));
    }

    /// <summary>Design §7.1: without a transcript the Full take reads "Not transcribed", the actions explain why they're off,
    /// and Export still works with no captions and no cuts.</summary>
    [Fact]
    public void UntranscribedTakeSaysSoAndExplainsTheActions()
    {
        var project = Fixture("clip-from-long-take.voxclip");
        var editor = new EditorViewModel(project with
        {
            Transcript = null, Edits = project.Edits with { Clips = [], CutWordIds = [], CutPauseIds = [], ActiveClipId = null }, Ai = project.Ai with { Results = [] }
        });
        Assert.False(editor.HasTranscript);
        var shell = new ShellViewModel();
        shell.Update(editor, false, [], null);
        var full = shell.Rows.Single(row => row.Kind == SidebarKind.FullTake);
        Assert.Equal(("", "Not transcribed", "Not transcribed", "Full take, not transcribed", false),
            (full.MetaTime, full.MetaStatus, full.Meta, full.AccessibleName, full.ShowsCancel));
        Assert.DoesNotContain(shell.Rows, row => row.Kind == SidebarKind.Empty);
        var actions = shell.Rows.Where(row => row.Kind == SidebarKind.Action).ToArray();
        Assert.Equal(2, actions.Length);
        Assert.All(actions, row => Assert.Equal((false, "Transcribe the video to select words."), (row.IsEnabled, row.ToolTip)));

        Assert.True(editor.CanExport);
        Assert.Null(editor.ExportBlocked(false, false, null));

        shell.TakeMedia = new MediaTile("take", null, null, new MediaStatus.Transcribing(0.42, MediaTranscriptionStage.Transcribing));
        shell.Update(editor, false, [], null);
        Assert.Equal(("", "Transcribing · 42%", true, "Cancel transcribing Sõnade kaupa lõikamine", "Full take, transcribing 42 percent"),
            (full.MetaTime, full.MetaStatus, full.ShowsCancel, full.CancelName, full.AccessibleName));
    }

    /// <summary>Design §13 "Clips: none found": the prompt file's message under Suggested, until the next run.</summary>
    [Fact]
    public void NoneFoundSitsUnderSuggested()
    {
        var editor = WithSuggestion();
        Assert.True(editor.Dismiss(editor.Clips.Single(ShellViewModel.IsSuggestion).Id));
        var shell = new ShellViewModel { NoneFound = "No clips matched. Try another style or describe what you want." };
        shell.Update(editor, false, [], null);
        Assert.Equal([SidebarKind.Clip, SidebarKind.SuggestedHeader, SidebarKind.NoneFound, SidebarKind.OutlineHeader],
            shell.Rows.SkipWhile(row => row.Kind != SidebarKind.Clip).Take(4).Select(row => row.Kind));
        var none = shell.Rows.Single(row => row.Kind == SidebarKind.NoneFound);
        Assert.Equal(("No clips matched. Try another style or describe what you want.", "No clips matched. Try another style or describe what you want."),
            (none.Title, none.AccessibleName));
        Assert.Equal("Suggested", shell.Rows.Single(row => row.Kind == SidebarKind.SuggestedHeader).Title);
        // A new run replaces it with the Finding row; a run that finds clips clears it.
        shell.Finding = "Claude Code · reading 2:10 of transcript";
        shell.Update(editor, false, [], null);
        Assert.DoesNotContain(shell.Rows, row => row.Kind == SidebarKind.NoneFound);
        shell.Finding = null;
        shell.NoneFound = null;
        shell.Update(editor, false, [], null);
        Assert.DoesNotContain(shell.Rows, row => row.Kind is SidebarKind.NoneFound or SidebarKind.SuggestedHeader);
    }

    [Fact]
    public void SuggestedHeaderCountsFromTwoAndOffersKeepAll()
    {
        var project = Fixture("clip-from-long-take.voxclip");
        var editor = new EditorViewModel(project with { Edits = project.Edits with { Clips = [], ActiveClipId = null } });
        var words = editor.Words;
        editor.AddAiResult(new("run-1", DateTimeOffset.UtcNow, "anthropic", "test-model", ClipPreset.Best, null, "et", new string('0', 64),
            [new("One", "Strong hook", 8, words[0].Id, words[3].Id), new("Two", "", 6, words[5].Id, words[8].Id)]));
        var shell = new ShellViewModel();
        shell.Update(editor, false, [], null);
        var header = shell.Rows.Single(row => row.Kind == SidebarKind.SuggestedHeader);
        Assert.Equal(("Suggested (2)", true), (header.Title, header.ShowsKeepAll));
        var suggestions = shell.Rows.Where(row => row.Kind == SidebarKind.Suggestion).ToArray();
        Assert.Equal(("8/10 · Strong hook", "6/10"), (suggestions[0].ToolTip, suggestions[1].ToolTip));
        Assert.Equal(("Keep suggested clip 1", "Dismiss suggested clip 1"), (suggestions[0].KeepName, suggestions[0].DismissName));
        Assert.True(editor.Keep(suggestions[0].ClipId!));
        shell.Update(editor, false, [], null);
        Assert.Equal(("Suggested", false), (header.Title, header.ShowsKeepAll));
        Assert.Equal(("Keep suggested clip 2", "2"), (suggestions[1].KeepName, suggestions[1].Number));
        Assert.True(editor.KeepAll());
        shell.Update(editor, false, [], null);
        Assert.DoesNotContain(shell.Rows, row => row.Kind is SidebarKind.SuggestedHeader or SidebarKind.Suggestion);
    }

    [Fact]
    public void ClipRowsTakeTheirTilesById()
    {
        var editor = WithSuggestion();
        var suggestion = editor.Clips.Single(ShellViewModel.IsSuggestion);
        var tile = new MediaTile("take|" + suggestion.Id, null, null, new MediaStatus.None());
        var shell = new ShellViewModel { ClipMedia = new Dictionary<string, MediaTile> { [suggestion.Id] = tile } };
        shell.Update(editor, false, [], null);
        Assert.Same(tile, shell.Rows.Single(row => row.Kind == SidebarKind.Suggestion).Media);
        Assert.Null(shell.Rows.Single(row => row.Kind == SidebarKind.Clip).Media);
    }
}
#endif
