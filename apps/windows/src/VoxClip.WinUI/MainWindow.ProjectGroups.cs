using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text.Json;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Data;
using Microsoft.UI.Xaml.Input;
using VoxClip.App.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using Windows.ApplicationModel.DataTransfer;

namespace VoxClip.App;

public sealed partial class MainWindow
{
    private const string GroupDragFormat = "VoxClip.GroupProject";
    private static readonly SemaphoreSlim projectGroupWrites = new(1);
    private readonly HashSet<RecentProject> watchedProjectGroupRecents = [];
    private readonly ShelfFooterParts<UIElement> footerParts = new();
    private readonly ShelfMemberModels shelfMembers = new();
    private string? projectGroupsSnapshot;
    private string projectGroupName = "";
    private Action? validateGroupDraft;
    private int groupEditGeneration;
    /// <summary>Groups + shows the name field until a group is created or Escape (design.md §3.4).</summary>
    private bool creatingProjectGroup;
    private readonly ProjectGroupSidebarState groupSidebar = new();
    /// <summary>A project row dragged inside the pane; a member's drag shows the remove target.</summary>
    private GroupDrag? activeGroupDrag;
    private Action? hideGroupCue;
    /// <summary>The manual group whose name is being edited in its header, and the text typed so far.</summary>
    private string? renamingGroupId;
    private string renameDraft = "";
    /// <summary>After an Escape in a rename, the group whose header takes focus back.</summary>
    private string? focusGroupHeader;
    /// <summary>The line under GROUPS after a delete, a move or a drop that changed nothing; it goes on the next change or after a few seconds.</summary>
    private ShelfNotice? groupNotice;
    private DispatcherQueueTimer? groupNoticeTimer;
    private Button? newGroupButton;
    private bool footerHighContrast;
    private string? projectWaitingForGroupSuggestion;
    private CancellationTokenSource? groupSuggestionRequest;
    private GroupOfferView? shownGroupOffer;
    private DispatcherQueueTimer? projectCalendarTimer;
    private GroupCalendarWindowProc? projectCalendarHook;

    private delegate nint GroupCalendarWindowProc(nint window, uint message, nuint wParam, nint lParam, nuint id, nuint data);

    [DllImport("comctl32.dll", ExactSpelling = true)]
    private static extern bool SetWindowSubclass(nint window, GroupCalendarWindowProc procedure, nuint id, nuint data);
    [DllImport("comctl32.dll", ExactSpelling = true)]
    private static extern bool RemoveWindowSubclass(nint window, GroupCalendarWindowProc procedure, nuint id);
    [DllImport("comctl32.dll", ExactSpelling = true)]
    private static extern nint DefSubclassProc(nint window, uint message, nuint wParam, nint lParam);

    private void StartProjectGroupCalendar()
    {
        groupSidebar.OfferChanged += RefreshProjectGroupOffer;
        ProjectGroupsHost.ActualThemeChanged += FooterThemeChanged;
        footerHighContrast = Ui.HighContrast;
        Ui.EffectsChanged += FooterHighContrastChanged;
        TranscriptionActivity.Changed += ShelfTranscriptionChanged;
        projectCalendarTimer = DispatcherQueue.CreateTimer();
        projectCalendarTimer.IsRepeating = false;
        projectCalendarTimer.Tick += (_, _) => RefreshProjectGroupCalendar();
        projectCalendarHook = ProjectGroupCalendarMessage;
        if (!SetWindowSubclass(WinRT.Interop.WindowNative.GetWindowHandle(this), projectCalendarHook, 1, 0)) projectCalendarHook = null;
        RefreshProjectGroupCalendar();
    }

    private nint ProjectGroupCalendarMessage(nint window, uint message, nuint wParam, nint lParam, nuint id, nuint data)
    {
        const uint settingChange = 0x001A;
        const uint timeChange = 0x001E;
        if (message is settingChange or timeChange) DispatcherQueue.TryEnqueue(RefreshProjectGroupCalendar);
        return DefSubclassProc(window, message, wParam, lParam);
    }

    private void RefreshProjectGroupCalendar()
    {
        if (projectCalendarTimer is not { } timer) return;
        TimeZoneInfo.ClearCachedData();
        var now = DateTimeOffset.UtcNow;
        var untilMidnight = ProjectGroups.NextLocalMidnight(now, TimeZoneInfo.Local) - now;
        timer.Stop();
        timer.Interval = projectCalendarHook is null && untilMidnight > TimeSpan.FromMinutes(1) ? TimeSpan.FromMinutes(1) : untilMidnight;
        timer.Start();
        SyncProjectGroups();
    }

    private sealed record GroupDrag(ProjectGroupReference Project, string? GroupId, string? Title = null);
    /// <summary>A footer member row: its group (when manual), resolved file, live display model, and whether it is the open project.</summary>
    private sealed record ShelfMember(ProjectGroupReference Project, string? GroupId, string? Path, RecentProject? Model, bool IsOpen, string AutomationId);
    private sealed record GroupOfferView(ProjectGroupOffer Offer, ProjectGroupReference Project, bool IsMember);

    private ImportedProject? CurrentGroupedProject => editor is { IsDemo: false } current && ProjectPath is { } path
        ? new(new(current.ViewModel.Project.Id, path), current.ViewModel.Project.CreatedAt, Path.GetDirectoryName(current.ViewModel.Project.Media.Source.AbsolutePath)) : null;

    private void ResetProjectGroupSuggestion(string? projectId)
    {
        groupSuggestionRequest?.Cancel();
        groupSuggestionRequest = null;
        projectWaitingForGroupSuggestion = projectId;
        groupSidebar.SetOffer(null);
    }

    private async void TryProjectGroupSuggestion()
    {
        if (editor is not { IsDemo: false } current || projectWaitingForGroupSuggestion is null) return;
        var project = current.ViewModel.Project;
        if (project.Id != projectWaitingForGroupSuggestion || project.Transcript is not { } transcript) return;
        projectWaitingForGroupSuggestion = null;
        var selected = App.Services.Get("llm.connector", "");
        var root = App.Services.SharedRoot;
        if (selected.Length == 0 || root is null) return;
        var words = transcript.Words.Where(word => word.Kind == WordKind.Word).Select(word => word.Text).ToArray();
        if (words.Length == 0) return;
        var title = string.IsNullOrWhiteSpace(project.Title) ? Path.GetFileNameWithoutExtension(ProjectPath) ?? "VoxClip" : project.Title.Trim();
        using var request = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        groupSuggestionRequest = request;
        try
        {
            var provider = (await ProviderCatalog.ReadAsync(request.Token)).FirstOrDefault(entry => entry.WireId == selected);
            if (provider is null || App.Services.Get("llm.connector", "") != selected) return;
            var connector = App.Services.Connector(provider.Id);
            var model = App.Services.Get("llm.model." + selected, provider.DefaultModel);
            var runner = new LlmRunner(App.Services.Keys, LlmCatalog.Load(root), new Redactor());
            var name = await ProjectGroupSuggestion.SuggestAsync(root, runner, connector, model, title, words, request.Token);
            if (name is null || request.IsCancellationRequested || !ReferenceEquals(current, editor) || App.Services.Get("llm.connector", "") != selected) return;
            groupSidebar.SetOffer(new(project.Id, selected, name));
        }
        catch (Exception) { }
        finally { if (ReferenceEquals(groupSuggestionRequest, request)) groupSuggestionRequest = null; }
    }

    private void ChangeProjectGroups(Func<ProjectGroups, bool> change) => _ = EditGroups(groups => (change(groups), null, false));

    private void RepairProjectGroups(Func<ProjectGroups, bool> repair) => _ = EditGroups(groups => (repair(groups), null, false), repair);

    /// <summary>Writes one group edit under the write lock. A change clears the line under GROUPS; the edit may return a new line,
    /// with Undo (restoring the groups as they were) when <c>Undo</c> is true.</summary>
    private async Task EditGroups(Func<ProjectGroups, (bool Changed, string? Line, bool Undo)> change, Func<ProjectGroups, bool>? repair = null)
    {
        try
        {
            await projectGroupWrites.WaitAsync(lifetime.Token);
            try
            {
                var groups = ProjectGroups.Read(App.Services.Settings);
                if (groupNotice?.AppliesTo(groups) == false) ShowGroupNotice(null);
                var before = groups.Encode();
                var (didChange, line, undo) = change(groups);
                if (didChange)
                {
                    var after = groups.Encode();
                    if (repair is not null) groupNotice = groupNotice?.Repair(repair);
                    await App.Services.SetAsync(ProjectGroups.Key, after, lifetime.Token);
                    if (repair is null) ShowGroupNotice(line is null ? null : new(line, undo ? before : null, after));
                }
                else if (line is not null)
                {
                    var notice = groupNotice?.Feedback(line) ?? new ShelfNotice(line, null);
                    if (!ReferenceEquals(groupNotice, notice)) ShowGroupNotice(notice);
                    else groupFeedback = line;
                }
            }
            finally { projectGroupWrites.Release(); }
            SyncProjectGroups();
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception exception) { ShowError(exception, "Project groups"); }
    }

    private string? groupFeedback;

    private void ShowGroupNotice(ShelfNotice? notice)
    {
        groupFeedback = null;
        groupNotice = notice;
        groupNoticeTimer?.Stop();
        if (notice is null) return;
        groupNoticeTimer ??= DispatcherQueue.CreateTimer();
        groupNoticeTimer.Interval = TimeSpan.FromSeconds(8);
        groupNoticeTimer.IsRepeating = false;
        groupNoticeTimer.Tick -= GroupNoticeExpired;
        groupNoticeTimer.Tick += GroupNoticeExpired;
        groupNoticeTimer.Start();
    }

    private void GroupNoticeExpired(DispatcherQueueTimer sender, object args)
    {
        ShowGroupNotice(null);
        SyncProjectGroups();
    }

    /// <summary>The line's Undo: writes the groups back as they were before the delete or move.</summary>
    private async void UndoGroupEdit()
    {
        var requested = groupNotice;
        if (requested?.Undo is not { } before) return;
        try
        {
            await projectGroupWrites.WaitAsync(lifetime.Token);
            try
            {
                if (!ReferenceEquals(requested, groupNotice)) return;
                if (requested.AppliesTo(ProjectGroups.Read(App.Services.Settings)))
                    await App.Services.SetAsync(ProjectGroups.Key, before, lifetime.Token);
                ShowGroupNotice(null);
            }
            finally { projectGroupWrites.Release(); }
            SyncProjectGroups();
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception exception) { ShowError(exception, "Project groups"); }
    }

    private async Task ChangeProjectImportsAsync(Func<List<ImportedProject>, bool> change, CancellationToken ct)
    {
        await projectGroupWrites.WaitAsync(ct);
        try
        {
            var imports = ProjectGroups.ReadImports(App.Services.Settings);
            if (change(imports)) await App.Services.SetAsync(ProjectGroups.ImportsKey, ProjectGroups.EncodeImports(imports), ct);
        }
        finally { projectGroupWrites.Release(); }
        SyncProjectGroups();
    }

    private Task RecordProjectImportAsync(Project project, string path, string folder, CancellationToken ct) =>
        ChangeProjectImportsAsync(imports =>
        {
            imports.RemoveAll(item => item.Reference.Id == project.Id);
            imports.Add(new(new(project.Id, path), project.CreatedAt, folder));
            return true;
        }, ct);

    private Task UpdateProjectImportPathAsync(string projectId, string path, CancellationToken ct) =>
        ChangeProjectImportsAsync(imports =>
        {
            var index = imports.FindIndex(item => item.Reference.Id == projectId);
            if (index < 0 || imports[index].Reference.Path == path) return false;
            imports[index] = imports[index] with { Reference = imports[index].Reference with { Path = path } };
            return true;
        }, ct);

    private async void MoveProjectImport(string projectId, string path)
    {
        try { await UpdateProjectImportPathAsync(projectId, path, lifetime.Token); }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception exception) { ShowError(exception, "Project groups"); }
    }

    private void SyncProjectGroups()
    {
        var recent = home.ViewModel.RecentProjects;
        foreach (var removed in watchedProjectGroupRecents.Except(recent).ToArray())
        {
            removed.PropertyChanged -= GroupRecentChanged;
            watchedProjectGroupRecents.Remove(removed);
        }
        foreach (var item in recent)
            if (watchedProjectGroupRecents.Add(item)) item.PropertyChanged += GroupRecentChanged;

        var current = CurrentGroupedProject;
        var imported = recent.Select(item => item.Import).OfType<ImportedProject>()
            .Where(item => current is null || !ProjectGroups.Matches(item.Reference, current.Reference)).ToList();
        if (current is not null) imported.Add(current);
        var imports = ProjectGroups.ReadImports(App.Services.Settings);
        var automatic = ProjectGroups.Automatic(ProjectGroups.AutomaticProjects(imports, imported), DateTimeOffset.Now, TimeZoneInfo.Local);
        var groups = ProjectGroups.Read(App.Services.Settings);
        if (groupNotice?.AppliesTo(groups) == false) ShowGroupNotice(null);
        var known = GroupProjectLocations();
        var repair = groups.RepairPaths(known);
        SyncProjectGroupOffer(groups);
        var settings = App.Services.Settings;
        // Needs review and the export are the open project's live state only (#150 package 1); closed projects wait for package 4.
        var reviewing = editor?.ViewModel.Chat?.NeedsYouCount > 0;
        var exporting = editor?.ViewModel.ExportStatus(null) is { State: ClipExportState.Exporting } export ? new ShelfJob(ShelfJobKind.Exporting, export.Progress) : null;
        foreach (var item in recent) MarkOpenProject(item, reviewing, exporting);
        var shelf = Shelf.Project(settings, groups, automatic, recent, current?.Reference, ShowingHome);
        Shell.RecentExpanded = ShelfExpansion.Recent(settings);
        Shell.Update(editor?.ViewModel, ShowingHome, recent, ProjectPath, shelf);
        if (renamingGroupId is not null && groups.Entries.All(group => group.Id != renamingGroupId)) renamingGroupId = null;
        var visibleNotice = groupNotice is { } notice && groupFeedback is not null ? notice with { Text = notice.Text + " " + groupFeedback } : groupNotice;
        var entries = ShelfFooter.Entries(shelf, ShelfExpansion.Groups(settings), creatingProjectGroup, activeGroupDrag?.GroupId, renamingGroupId, visibleNotice);
        var members = ShelfMembers(entries, recent, known, current, reviewing, exporting);
        validateGroupDraft?.Invoke();
        var snapshot = JsonSerializer.Serialize(new { manual = groups.Encode(), entries, current, creatingProjectGroup, groupEditGeneration,
            recents = recent.Select(item => item.Path), locations = groups.Entries.Concat(automatic)
                .SelectMany(group => group.Projects).Select(project => ProjectGroups.ResolvePath(project, known)) });
        if (snapshot == projectGroupsSnapshot) return;
        projectGroupsSnapshot = snapshot;
        // Keyed parts, never cleared: an unchanged entry keeps its view, and a changed one rebuilds in place keeping focus (R4).
        var byKey = new Dictionary<string, ShelfEntry>(StringComparer.Ordinal);
        foreach (var entry in entries) byKey.TryAdd(entry.Key, entry);
        footerParts.Sync(ProjectGroupsHost.Children, entries.Select(entry => (entry.Key, FooterSignature(entry, groups, members))).ToArray(),
            _ => new Border(), (key, part) => RebuildFooterPart((Border)part, byKey[key], members));
        if (repair) RepairProjectGroups(updated => updated.RepairPaths(known));
    }

    private void MarkOpenProject(RecentProject item, bool reviewing, ShelfJob? exporting)
    {
        var open = ProjectPath is { } openPath && item.Path.Equals(openPath, StringComparison.OrdinalIgnoreCase);
        item.NeedsReview = reviewing && open;
        item.Export = open ? exporting : null;
    }

    /// <summary>Each footer member's file and live display model: its Recent row when listed, else its own model, loaded on its
    /// own and never added to Recent (design.md §3.4).</summary>
    private Dictionary<string, ShelfMember> ShelfMembers(IReadOnlyList<ShelfEntry> entries, IReadOnlyCollection<RecentProject> recent,
        ProjectGroupReference[] known, ImportedProject? current, bool reviewing, ShelfJob? exporting)
    {
        var members = new Dictionary<string, ShelfMember>(StringComparer.Ordinal);
        var own = new List<string>();
        foreach (var entry in entries)
        {
            if (entry is not { Kind: ShelfEntryKind.Member, Project: { } reference }) continue;
            var project = new ProjectGroupReference(reference.Id, reference.Path);
            var path = ProjectGroups.ResolvePath(project, known);
            RecentProject? model = null;
            if (path is not null)
            {
                model = shelfMembers.For(path, recent).Model;
                if (!recent.Contains(model))
                {
                    own.Add(path);
                    model.IsOpen = App.Windows.Any(window => string.Equals(window.ProjectPath, path, StringComparison.OrdinalIgnoreCase));
                    model.Transcription = TranscriptionActivity.Status(path);
                    MarkOpenProject(model, reviewing, exporting);
                    home.LoadShelfMember(model);
                }
            }
            members[entry.Key] = new(project, entry.Manual ? entry.SectionId : null, path, model, current?.Reference.Id == project.Id, ShelfFooter.RowAutomationId(entry));
        }
        shelfMembers.Keep(own);
        return members;
    }

    /// <summary>What a footer part's view depends on beyond the live models it binds; a part rebuilds only when this changes.</summary>
    private string FooterSignature(ShelfEntry entry, ProjectGroups groups, IReadOnlyDictionary<string, ShelfMember> members) =>
        (entry.Kind == ShelfEntryKind.NameField || entry.Renaming ? $"edit:{groupEditGeneration}:" : "") +
        ShelfFooter.Signature(entry, groups, members.TryGetValue(entry.Key, out var member)
            ? $"{member.Path}|{member.IsOpen}|{(member.Model is { } model ? System.Runtime.CompilerServices.RuntimeHelpers.GetHashCode(model) : 0)}" : null);

    /// <summary>Rebuilds one footer part in place. Focus inside it moves to its new first control (the disclosure header), with the
    /// same focus state, so toggling from the keyboard keeps focus on that header.</summary>
    private void RebuildFooterPart(Border part, ShelfEntry entry, IReadOnlyDictionary<string, ShelfMember> members)
    {
        var focus = part.Child is { } old ? FocusWithin(old) : null;
        var owner = Root.XamlRoot is null ? null : FocusManager.GetFocusedElement(Root.XamlRoot);
        part.Child = ShelfEntryView(entry, members);
        // A rename or name field focuses itself; the others give focus back to their header.
        if (focus is { } state && entry is not { Renaming: true } && entry.Kind != ShelfEntryKind.NameField) KeepFooterFocus(part, state, owner);
    }

    private FocusState? FocusWithin(UIElement scope)
    {
        if (Root.XamlRoot is null || FocusManager.GetFocusedElement(Root.XamlRoot) is not DependencyObject focused) return null;
        for (var node = focused; node is not null; node = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(node))
            if (ReferenceEquals(node, scope)) return (focused as Control)?.FocusState is { } state && state != FocusState.Unfocused ? state : FocusState.Programmatic;
        return null;
    }

    private void KeepFooterFocus(Border part, FocusState state, object? owner)
    {
        var replacement = part.Child;
        void Focus()
        {
            // Never take focus from a control that took it on purpose (a name field, the list, the editor).
            if (FocusStillInFooter(part, replacement, owner) && FocusManager.FindFirstFocusableElement(part) is Control control) control.Focus(state);
        }
        if (part.Child is FrameworkElement { IsLoaded: false } child)
        {
            void Loaded(object sender, RoutedEventArgs args)
            {
                child.Loaded -= Loaded;
                Focus();
            }
            child.Loaded += Loaded;
        }
        else Focus();
    }

    private bool FocusStillInFooter(Border part, UIElement replacement, object? owner)
    {
        if (Root.XamlRoot is null || !ReferenceEquals(part.Child, replacement)) return false;
        var focused = FocusManager.GetFocusedElement(Root.XamlRoot);
        return focused is null || ReferenceEquals(focused, owner);
    }

    /// <summary>The footer's brushes follow its theme: a theme change redraws every part in place.</summary>
    private void FooterThemeChanged(FrameworkElement sender, object args) => RedrawFooter();

    /// <summary>High contrast doesn't change ActualTheme, so the footer redraws when the effects snapshot's high contrast flips.</summary>
    private void FooterHighContrastChanged(object? sender, EventArgs args)
    {
        if (Ui.HighContrast == footerHighContrast) return;
        footerHighContrast = Ui.HighContrast;
        RedrawFooter();
    }

    private void RedrawFooter()
    {
        footerParts.Invalidate();
        projectGroupsSnapshot = null;
        SyncProjectGroups();
    }

    private void ShelfTranscriptionChanged(object? sender, EventArgs args) => DispatcherQueue.TryEnqueue(() =>
    {
        foreach (var model in shelfMembers.Own) model.Transcription = TranscriptionActivity.Status(model.Path);
    });

    /// <summary>Saves an expanded state under its stable key and redraws the panel.</summary>
    private async void SetShelfExpanded(string key, bool expanded)
    {
        try
        {
            await App.Services.SetAsync(key, JsonSerializer.SerializeToElement(expanded), lifetime.Token);
            SyncProjectGroups();
        }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
        catch (Exception exception) { ShowError(exception, "Project groups"); }
    }

    private FrameworkElement ShelfEntryView(ShelfEntry entry, IReadOnlyDictionary<string, ShelfMember> members) => entry.Kind switch
    {
        ShelfEntryKind.GroupsHeader => GroupsHeader(entry),
        ShelfEntryKind.GroupsNotice => GroupNoticeRow(entry),
        ShelfEntryKind.NameField => GroupNameField(),
        ShelfEntryKind.Group => entry.Renaming ? GroupRenameRow(entry) : GroupSection(entry),
        ShelfEntryKind.Member => Indented(GroupProjectRow(members[entry.Key])),
        ShelfEntryKind.Note => Indented(new TextBlock { Text = entry.Title, FontSize = LabelText, TextWrapping = TextWrapping.Wrap, Foreground = ShelfBrush("VcTextSecondaryBrush") }),
        ShelfEntryKind.RemoveTarget => RemoveTarget(entry),
        ShelfEntryKind.HistoryHeader => ShelfDisclosure(entry.Title, ArchiveGlyph, entry.Count, entry.Expanded, "voxclip.explorer.history", compact: false,
            () => SetShelfExpanded(ShelfExpansion.HistoryKey, !entry.Expanded), divider: true),
        _ => ShelfDisclosure(entry.Title, entry.SectionId == "week" ? CalendarGlyph : FolderGlyph, entry.Count, entry.Expanded,
            "voxclip.explorer.history." + entry.SectionId, compact: true, () => SetShelfExpanded(ShelfExpansion.HistorySectionKey(entry.SectionId!), !entry.Expanded)),
    };

    private static readonly double RowText = 13, LabelText = 11;
    private static readonly string ChevronGlyph = ((char)0xE76C).ToString(), FolderGlyph = ((char)0xE8B7).ToString(), ArchiveGlyph = ((char)0xE7B8).ToString(),
        CalendarGlyph = ((char)0xE787).ToString(), WarningGlyph = ((char)0xE7BA).ToString(), ReviewGlyph = ((char)0xE823).ToString(),
        FileGlyph = ((char)0xE8A5).ToString(), RemoveGlyph = ((char)0xE738).ToString(), AddGlyph = ((char)0xE710).ToString(),
        CheckGlyph = ((char)0xE73E).ToString();

    /// <summary>A brush for the footer's own theme (design.md §3.4); <see cref="FooterThemeChanged"/> redraws on a theme change.</summary>
    private Microsoft.UI.Xaml.Media.Brush ShelfBrush(string key) => Ui.ThemeBrush(ProjectGroupsHost, key);

    private static FrameworkElement Indented(FrameworkElement element)
    {
        element.Margin = new Thickness(12, 0, 0, 0);
        return element;
    }

    /// <summary>GROUPS: the quiet uppercase label with its count and a chevron that turns, and + that shows the name field.</summary>
    private FrameworkElement GroupsHeader(ShelfEntry entry)
    {
        var header = ShelfDisclosure("GROUPS", null, entry.Count, entry.Expanded, "voxclip.explorer.groups", compact: true,
            () => SetShelfExpanded(ShelfExpansion.GroupsKey, !entry.Expanded));
        AutomationProperties.SetName(header, $"Groups, {entry.Count} {(entry.Count == 1 ? "item" : "items")}");
        var add = new Button { Content = new SymbolIcon(Symbol.Add), Padding = new Thickness(4), MinWidth = 24, MinHeight = 24, VerticalAlignment = VerticalAlignment.Center };
        if (Application.Current.Resources.TryGetValue("SubtleButtonStyle", out var subtle)) add.Style = subtle as Style;
        AutomationProperties.SetName(add, "New group");
        AutomationProperties.SetAutomationId(add, "voxclip.explorer.newGroup");
        ToolTipService.SetToolTip(add, "New group");
        newGroupButton = add;
        add.Click += (_, _) =>
        {
            groupEditGeneration++;
            projectGroupName = "";
            renamingGroupId = null;
            creatingProjectGroup = true;
            if (!entry.Expanded) SetShelfExpanded(ShelfExpansion.GroupsKey, true);
            else SyncProjectGroups();
        };
        var layout = new Grid { ColumnSpacing = 4, Margin = new Thickness(0, 12, 0, 0) };
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        layout.Children.Add(header);
        Grid.SetColumn(add, 1);
        layout.Children.Add(add);
        return layout;
    }

    /// <summary>The one row + inserts, focused: Enter creates, Escape reverts and returns focus to +, and so does a click elsewhere.
    /// Create stays disabled with "Enter a unique group name." until the name is nonempty and unique among the groups as they are now.</summary>
    private FrameworkElement GroupNameField()
    {
        var name = new TextBox { PlaceholderText = "Group name", Text = projectGroupName, MinWidth = 0, FontSize = RowText };
        var generation = groupEditGeneration;
        AutomationProperties.SetName(name, "Group name");
        AutomationProperties.SetAutomationId(name, "voxclip.explorer.groupName");
        var create = GroupButton("Create group", () => CreateGroup());
        var reason = GroupNameReason();
        void CreateGroup()
        {
            var submitted = name.Text;
            if (ProjectGroups.Read(App.Services.Settings).ValidName(submitted) is null) return;
            projectGroupName = "";
            creatingProjectGroup = false;
            ChangeProjectGroups(updated => updated.Create(submitted) is not null);
        }
        void CheckName()
        {
            if (generation != groupEditGeneration || !creatingProjectGroup) return;
            projectGroupName = name.Text;
            var valid = ProjectGroups.Read(App.Services.Settings).ValidName(name.Text) is not null;
            SetGroupAction(create, valid, GroupNameReasonText);
            reason.Visibility = !valid ? Visibility.Visible : Visibility.Collapsed;
        }
        void Revert(bool focusAdd)
        {
            if (!creatingProjectGroup) return;
            projectGroupName = "";
            creatingProjectGroup = false;
            SyncProjectGroups();
            if (focusAdd) newGroupButton?.Focus(FocusState.Keyboard);
        }
        name.TextChanged += (_, _) => CheckName();
        name.KeyDown += (_, args) =>
        {
            if (args.Key == Windows.System.VirtualKey.Escape)
            {
                args.Handled = true;
                Revert(focusAdd: true);
                return;
            }
            if (args.Key != Windows.System.VirtualKey.Enter) return;
            args.Handled = true;
            CreateGroup();
        };
        var layout = new Grid { ColumnSpacing = 4 };
        // A click elsewhere reverts; moving to Create keeps the row.
        layout.LostFocus += (_, _) => DispatcherQueue.TryEnqueue(() =>
        {
            if (!layout.IsLoaded || !creatingProjectGroup || generation != groupEditGeneration) return;
            if (!FocusIsWithin(layout)) Revert(focusAdd: false);
        });
        layout.Loaded += (_, _) =>
        {
            if (generation != groupEditGeneration || !creatingProjectGroup) return;
            validateGroupDraft = CheckName;
            name.Focus(FocusState.Programmatic);
        };
        layout.Unloaded += (_, _) => { if (!layout.IsLoaded && validateGroupDraft == CheckName) validateGroupDraft = null; };
        CheckName();
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        layout.Children.Add(name);
        Grid.SetColumn(create, 1);
        layout.Children.Add(create);
        Grid.SetRow(reason, 1);
        Grid.SetColumnSpan(reason, 2);
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.Children.Add(reason);
        return layout;
    }

    private const string GroupNameReasonText = "Enter a unique group name.";

    private TextBlock GroupNameReason() => new()
    {
        Text = GroupNameReasonText, FontSize = LabelText, Foreground = ShelfBrush("VcTextSecondaryBrush"), Visibility = Visibility.Collapsed,
    };

    private bool FocusIsWithin(UIElement scope)
    {
        if (Root.XamlRoot is null || FocusManager.GetFocusedElement(Root.XamlRoot) is not DependencyObject focused) return false;
        for (var node = focused; node is not null; node = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(node))
            if (ReferenceEquals(node, scope)) return true;
        return false;
    }

    /// <summary>Shown only while a member of a manual group is dragged (design.md §3.4); a drop removes it from that group only.</summary>
    private FrameworkElement RemoveTarget(ShelfEntry entry)
    {
        var secondary = ShelfBrush("VcTextSecondaryBrush");
        var copy = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        copy.Children.Add(new FontIcon { Glyph = RemoveGlyph, FontSize = LabelText, Foreground = secondary });
        copy.Children.Add(new TextBlock { Text = entry.Title, FontSize = LabelText, TextWrapping = TextWrapping.Wrap, Foreground = secondary });
        var remove = new ContentControl { Content = copy, IsTabStop = true, Padding = new Thickness(0, 4, 0, 4), MinHeight = 28,
            Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent) };
        AutomationProperties.SetAutomationId(remove, "voxclip.explorer.removeFromGroup");
        AutomationProperties.SetName(remove, entry.Title);
        var target = DropTarget(remove, target: null);
        target.Margin = new Thickness(12, 0, 0, 0);
        return target;
    }

    /// <summary>The line under GROUPS: what a delete or move did, with Undo, or why a drop changed nothing.</summary>
    private FrameworkElement GroupNoticeRow(ShelfEntry entry)
    {
        var layout = new Grid { ColumnSpacing = 8, MinHeight = 28 };
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var text = new TextBlock { Text = entry.Title, FontSize = LabelText, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center,
            Foreground = ShelfBrush("VcTextSecondaryBrush") };
        AutomationProperties.SetAutomationId(text, "voxclip.explorer.groupNotice");
        AutomationProperties.SetLiveSetting(text, Microsoft.UI.Xaml.Automation.Peers.AutomationLiveSetting.Polite);
        layout.Children.Add(text);
        if (entry.CanUndo)
        {
            var undo = new HyperlinkButton { Content = "Undo", Padding = new Thickness(6, 0, 6, 0), MinHeight = 24, VerticalAlignment = VerticalAlignment.Center };
            AutomationProperties.SetAutomationId(undo, "voxclip.explorer.groupUndo");
            AutomationProperties.SetName(undo, $"Undo: {entry.Title}");
            undo.Click += (_, _) => UndoGroupEdit();
            Grid.SetColumn(undo, 1);
            layout.Children.Add(undo);
        }
        return layout;
    }

    /// <summary>A group, Import history or an import section: chevron, glyph, the name in body type and the true count. 28 epx.</summary>
    private FrameworkElement ShelfDisclosure(string title, string? glyph, int count, bool expanded, string automationId, bool compact, Action toggle, bool divider = false, string? groupId = null)
    {
        var secondary = ShelfBrush("VcTextSecondaryBrush");
        var layout = new Grid { ColumnSpacing = 6 };
        foreach (var width in new[] { new GridLength(12), GridLength.Auto, new GridLength(1, GridUnitType.Star), GridLength.Auto })
            layout.ColumnDefinitions.Add(new ColumnDefinition { Width = width });
        var chevron = new FontIcon
        {
            Glyph = ChevronGlyph, FontSize = 9, Foreground = secondary, RenderTransformOrigin = new Windows.Foundation.Point(0.5, 0.5),
            RenderTransform = new Microsoft.UI.Xaml.Media.RotateTransform { Angle = expanded ? 90 : 0 },
        };
        if (groupId is null) layout.Children.Add(chevron);
        if (glyph is not null)
        {
            var icon = new FontIcon { Glyph = glyph, FontSize = 12, Foreground = secondary };
            Grid.SetColumn(icon, 1);
            layout.Children.Add(icon);
        }
        var name = new TextBlock
        {
            Text = title, FontSize = compact ? LabelText : RowText, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center,
            FontWeight = compact ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal,
        };
        if (compact) name.Foreground = secondary;
        Grid.SetColumn(name, 2);
        layout.Children.Add(name);
        var number = new TextBlock { Text = count.ToString(System.Globalization.CultureInfo.InvariantCulture), FontSize = LabelText, Foreground = secondary, VerticalAlignment = VerticalAlignment.Center };
        Grid.SetColumn(number, 3);
        layout.Children.Add(number);
        var button = new Button
        {
            Content = groupId is null ? layout : chevron, MinHeight = 28, Padding = new Thickness(4, 0, 4, 0),
            HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch,
        };
        if (Application.Current.Resources.TryGetValue("SubtleButtonStyle", out var subtle)) button.Style = subtle as Style;
        if (divider)
        {
            button.Margin = new Thickness(0, 12, 0, 0);
            button.BorderThickness = new Thickness(0, 1, 0, 0);
            button.BorderBrush = ShelfBrush("VcLineDefaultBrush");
        }
        AutomationProperties.SetName(button, title);
        AutomationProperties.SetItemStatus(button, $"{(expanded ? "Expanded" : "Collapsed")}, {count} {(count == 1 ? "item" : "items")}");
        AutomationProperties.SetAutomationId(button, automationId);
        button.Click += (_, _) => toggle();
        if (groupId is not null)
        {
            layout.ColumnDefinitions[0].Width = GridLength.Auto;
            button.MinWidth = 24;
            layout.Children.Insert(0, button);
            name.DoubleTapped += (_, args) => { args.Handled = true; BeginGroupRename(groupId); };
            return GroupHeader(layout, button, groupId);
        }
        return button;
    }

    private void RefreshProjectGroupOffer() => SyncProjectGroups();

    /// <summary>The connector's suggestion for the open project sits under its Project row (design.md §3.4) as a list row; it stays
    /// disabled with its reason when the project is already in that group.</summary>
    private void SyncProjectGroupOffer(ProjectGroups groups)
    {
        GroupOfferView? next = null;
        if (groupSidebar.Offer is { } offer && CurrentGroupedProject?.Reference is { } project && project.Id == offer.ProjectId
            && App.Services.Get("llm.connector", "") == offer.ConnectorId)
            next = new(offer, project, groups.Entries.Any(group => group.Name.Equals(offer.Name, StringComparison.OrdinalIgnoreCase)
                && group.Projects.Any(member => ProjectGroups.Matches(member, project))));
        shownGroupOffer = next;
        Shell.GroupOffer = next is null ? null : new(next.Offer.Name, next.IsMember);
    }

    /// <summary>The suggestion row's click: the acceptance and billing guard are unchanged.</summary>
    private void AcceptProjectGroupOffer()
    {
        if (shownGroupOffer is not { Offer: var suggestion, Project: var offeredProject, IsMember: false }) return;
        ChangeProjectGroups(updated =>
            suggestion == groupSidebar.Offer && CurrentGroupedProject?.Reference is { } active && ProjectGroups.Matches(offeredProject, active)
            && App.Services.Get("llm.connector", "") == suggestion.ConnectorId && updated.AcceptSuggestion(suggestion.Name, active));
    }

    private ProjectGroupReference[] GroupProjectLocations() =>
        new[] { CurrentGroupedProject?.Reference }.OfType<ProjectGroupReference>()
            .Concat(home.ViewModel.RecentProjects.Select(item => item.GroupReference)).ToArray();

    private void GroupRecentChanged(object? sender, PropertyChangedEventArgs args)
    {
        if (args.PropertyName != nameof(RecentProject.IsLoaded)) return;
        SyncProjectGroups();
        // A Recent row that just loaded may be the open project's, which the pane selects by its ID.
        if (!ShowingHome) SyncSelection();
    }

    private void StopWatchingProjectGroups()
    {
        groupSidebar.OfferChanged -= RefreshProjectGroupOffer;
        ProjectGroupsHost.ActualThemeChanged -= FooterThemeChanged;
        Ui.EffectsChanged -= FooterHighContrastChanged;
        TranscriptionActivity.Changed -= ShelfTranscriptionChanged;
        groupNoticeTimer?.Stop();
        projectCalendarTimer?.Stop();
        projectCalendarTimer = null;
        if (projectCalendarHook is { } hook)
            RemoveWindowSubclass(WinRT.Interop.WindowNative.GetWindowHandle(this), hook, 1);
        projectCalendarHook = null;
        ResetProjectGroupSuggestion(null);
        foreach (var item in watchedProjectGroupRecents) item.PropertyChanged -= GroupRecentChanged;
        watchedProjectGroupRecents.Clear();
    }

    /// <summary>A manual group's header (design.md §3.4): a click toggles it, F2 or a double-click renames it in place, and its context
    /// menu (also from the keyboard) holds Rename, Move Up, Move Down and Delete Group. It is a drop target that adds; nothing else
    /// shows inside an open group.</summary>
    private FrameworkElement GroupSection(ShelfEntry entry) => ShelfDisclosure(entry.Title, FolderGlyph, entry.Count, entry.Expanded,
        "voxclip.explorer.group." + entry.SectionId, compact: false,
        () => SetShelfExpanded(ShelfExpansion.GroupKey(entry.SectionId!), !entry.Expanded), groupId: entry.SectionId);

    private FrameworkElement GroupHeader(Grid layout, Button header, string id)
    {
        header.KeyDown += (_, args) =>
        {
            if (args.Key != Windows.System.VirtualKey.F2) return;
            args.Handled = true;
            BeginGroupRename(id);
        };
        layout.ContextRequested += (sender, args) =>
        {
            ShowGroupHeaderMenu((FrameworkElement)sender, id);
            args.Handled = true;
        };
        if (focusGroupHeader == id)
        {
            focusGroupHeader = null;
            header.Loaded += (_, _) => header.Focus(FocusState.Keyboard);
        }
        return DropTarget(layout, id, header);
    }

    private void BeginGroupRename(string id)
    {
        groupEditGeneration++;
        projectGroupName = "";
        creatingProjectGroup = false;
        renamingGroupId = id;
        renameDraft = ProjectGroups.Read(App.Services.Settings).Entries.FirstOrDefault(group => group.Id == id)?.Name ?? "";
        SyncProjectGroups();
    }

    /// <summary>A group's name edited in its header (frame 06): Enter saves a nonempty, unique name, Escape or a click elsewhere
    /// reverts. The check reads the groups as they are now.</summary>
    private FrameworkElement GroupRenameRow(ShelfEntry entry)
    {
        var id = entry.SectionId!;
        var name = new TextBox { Text = renameDraft, MinWidth = 0, FontSize = RowText };
        var generation = groupEditGeneration;
        AutomationProperties.SetName(name, $"Name for {entry.Title}");
        AutomationProperties.SetAutomationId(name, "voxclip.explorer.groupRename." + id);
        var save = new Button { Content = new SymbolIcon(Symbol.Accept), Padding = new Thickness(4), MinWidth = 24, MinHeight = 24, VerticalAlignment = VerticalAlignment.Center };
        if (Application.Current.Resources.TryGetValue("SubtleButtonStyle", out var subtle)) save.Style = subtle as Style;
        AutomationProperties.SetName(save, "Rename group");
        var reason = GroupNameReason();
        string? Valid() => ProjectGroups.Read(App.Services.Settings).ValidName(name.Text, id);
        void Check()
        {
            if (generation != groupEditGeneration || renamingGroupId != id) return;
            renameDraft = name.Text;
            var valid = Valid() is not null;
            SetGroupAction(save, valid, GroupNameReasonText);
            reason.Visibility = !valid && name.Text.Trim().Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        }
        void End(bool focusHeader)
        {
            if (renamingGroupId != id) return;
            renamingGroupId = null;
            if (focusHeader) focusGroupHeader = id;
            SyncProjectGroups();
        }
        void Save()
        {
            if (Valid() is not { } valid) return;
            End(focusHeader: true);
            ChangeProjectGroups(updated => updated.Rename(id, valid));
        }
        save.Click += (_, _) => Save();
        name.TextChanged += (_, _) => Check();
        name.KeyDown += (_, args) =>
        {
            if (args.Key == Windows.System.VirtualKey.Escape)
            {
                args.Handled = true;
                End(focusHeader: true);
            }
            else if (args.Key == Windows.System.VirtualKey.Enter)
            {
                args.Handled = true;
                Save();
            }
        };
        var layout = new Grid { ColumnSpacing = 4, MinHeight = 28 };
        layout.LostFocus += (_, _) => DispatcherQueue.TryEnqueue(() =>
        {
            if (!layout.IsLoaded || renamingGroupId != id || generation != groupEditGeneration) return;
            if (!FocusIsWithin(layout)) End(focusHeader: false);
        });
        void FocusName(object sender, RoutedEventArgs args)
        {
            name.Loaded -= FocusName;
            if (generation != groupEditGeneration || renamingGroupId != id) return;
            name.Focus(FocusState.Programmatic);
            name.SelectAll();
        }
        name.Loaded += FocusName;
        layout.Loaded += (_, _) => { if (generation == groupEditGeneration) validateGroupDraft = Check; };
        layout.Unloaded += (_, _) => { if (!layout.IsLoaded && validateGroupDraft == Check) validateGroupDraft = null; };
        Check();
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        layout.Children.Add(new FontIcon { Glyph = FolderGlyph, FontSize = LabelText, Foreground = ShelfBrush("VcTextSecondaryBrush"), Margin = new Thickness(18, 0, 2, 0) });
        Grid.SetColumn(name, 1);
        layout.Children.Add(name);
        Grid.SetColumn(save, 2);
        layout.Children.Add(save);
        Grid.SetRow(reason, 1);
        Grid.SetColumn(reason, 1);
        layout.Children.Add(reason);
        return layout;
    }

    /// <summary>The group header's context menu from <see cref="ProjectGroups.HeaderMenu"/>: disabled moves stay, followed by their reason.</summary>
    private void ShowGroupHeaderMenu(FrameworkElement target, string id)
    {
        var menu = new MenuFlyout();
        foreach (var item in ProjectGroups.Read(App.Services.Settings).HeaderMenu(id))
        {
            if (item.Title == "Delete Group") menu.Items.Add(new MenuFlyoutSeparator());
            var command = new MenuFlyoutItem { Text = item.Title, IsEnabled = item.Enabled };
            if (item.Reason is { } why) AutomationProperties.SetHelpText(command, why);
            command.Click += (_, _) => RunGroupMenu(item.Title, id);
            menu.Items.Add(command);
            if (item.Reason is { } reason) menu.Items.Add(new MenuFlyoutItem { Text = reason, IsEnabled = false });
        }
        menu.ShowAt(target);
    }

    private void RunGroupMenu(string title, string id)
    {
        switch (title)
        {
            case "Rename": BeginGroupRename(id); break;
            case "Move Up" or "Move Down":
                var by = title == "Move Up" ? -1 : 1;
                _ = EditGroups(groups => GroupEdits.Move(groups, id, by) is { } moved ? (true, moved, true) : (false, null, false));
                break;
            case "Delete Group":
                _ = EditGroups(groups => GroupEdits.Delete(groups, id) is { } deleted ? (true, deleted, true) : (false, null, false));
                break;
        }
    }

    /// <summary>A group or import member in the Library row template (design.md §3.4): a 36 × 20 poster or a file glyph, the title cut
    /// in the middle, one second line. A member that can't open stays focusable and says why; it never opens a wrong file.</summary>
    /// <summary>A Groups or Import history member: the same row as Recent, live from its display model (title, length, clip
    /// count, video state, job), with open, drag, the membership menu, Cancel while it transcribes and, for a missing member
    /// of a manual group, Remove. The open project's row is its Recent row's model (design.md §3.4).</summary>
    private FrameworkElement GroupProjectRow(ShelfMember member)
    {
        var (project, groupId, path, model, _, automationId) = member;
        var row = GroupButton("", async () =>
        {
            var verifiedPath = ProjectGroups.ResolvePath(project, GroupProjectLocations());
            if (verifiedPath is not null) await OpenPathAsync(verifiedPath, ShellPath.RecentRow);
            else SyncProjectGroups();
        });
        if (Application.Current.Resources.TryGetValue("SubtleButtonStyle", out var subtle)) row.Style = subtle as Style;
        row.HorizontalAlignment = HorizontalAlignment.Stretch;
        row.HorizontalContentAlignment = HorizontalAlignment.Stretch;
        row.Padding = new Thickness(4, 0, 4, 0);
        row.MinHeight = 40;
        var layout = new Grid { ColumnSpacing = 8 };
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        MediaThumbnail? poster = null;
        if (model is not null)
        {
            poster = new MediaThumbnail { Width = 36, Height = 20, CornerRadius = new CornerRadius(3), Surface = CaptionCardSurface.Sidebar };
            poster.SetBinding(MediaThumbnail.MediaProperty, new Binding { Source = model, Path = new PropertyPath(nameof(RecentProject.Media)) });
            layout.Children.Add(poster);
        }
        var glyph = new Border
        {
            Width = 36, Height = 20, CornerRadius = new CornerRadius(3), Background = ShelfBrush("VcStatusWarningBackgroundBrush"),
            Child = new FontIcon { Glyph = FileGlyph, FontSize = LabelText, Foreground = ShelfBrush("VcStatusWarningBrush") },
        };
        layout.Children.Add(glyph);
        var copy = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var title = new TextBlock { FontSize = RowText };
        var plain = new TextBlock { FontSize = LabelText, Foreground = ShelfBrush("VcTextSecondaryBrush"), TextTrimming = TextTrimming.CharacterEllipsis, TextWrapping = TextWrapping.NoWrap };
        var warningIcon = new FontIcon { FontSize = 10, Foreground = ShelfBrush("VcStatusWarningBrush") };
        var warningText = new TextBlock { FontSize = LabelText, Foreground = ShelfBrush("VcStatusWarningBrush"), TextTrimming = TextTrimming.CharacterEllipsis, TextWrapping = TextWrapping.NoWrap };
        var warning = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        warning.Children.Add(warningIcon);
        warning.Children.Add(warningText);
        copy.Children.Add(title);
        copy.Children.Add(plain);
        copy.Children.Add(warning);
        Grid.SetColumn(copy, 1);
        layout.Children.Add(copy);
        row.Content = layout;
        AutomationProperties.SetAutomationId(row, automationId);
        ToolTipService.SetToolTip(row, project.Path ?? ProjectShelf.Title(null, null));
        // Cancel sits beside the row, not inside its button; the title column narrows and the title cuts again.
        var cancel = new HyperlinkButton { Content = "Cancel", Height = 32, Padding = new Thickness(6, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center, Tag = path };
        AutomationProperties.SetAutomationId(cancel, member.AutomationId + ".cancel");
        cancel.Click += (_, _) =>
        {
            if (cancel.FocusState != FocusState.Unfocused) row.Focus(cancel.FocusState);
            if (path is not null) TranscriptionActivity.Cancel(path);
        };
        var line = new Grid();
        line.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        line.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        line.Children.Add(row);
        Grid.SetColumn(cancel, 1);
        line.Children.Add(cancel);
        var name = model?.Title ?? ProjectShelf.Title(null, project.Path);
        void Apply()
        {
            name = model?.Title ?? ProjectShelf.Title(null, project.Path);
            var status = Shelf.MemberLine(model, project, path);
            var isWarning = status.Kind is ShelfLineKind.Warning or ShelfLineKind.Review;
            ShelfTitleFit.SetText(title, name);
            plain.Text = status.Text;
            warningText.Text = status.Text;
            warningIcon.Glyph = status.Kind == ShelfLineKind.Review ? ReviewGlyph : WarningGlyph;
            plain.Visibility = !isWarning && status.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            warning.Visibility = isWarning ? Visibility.Visible : Visibility.Collapsed;
            if (poster is not null) poster.Visibility = model!.ShowsPoster ? Visibility.Visible : Visibility.Collapsed;
            glyph.Visibility = model is null || model.ShowsFileGlyph ? Visibility.Visible : Visibility.Collapsed;
            cancel.Visibility = model?.ShowsCancel == true ? Visibility.Visible : Visibility.Collapsed;
            AutomationProperties.SetName(cancel, model?.CancelName ?? "Cancel");
            // Keep the row focusable: its words say why it can't open, ahead of any media state (design.md §3.4).
            AutomationProperties.SetName(row, model?.ShelfAccessibleName ?? (status.Text.Length == 0 ? name : $"{name}, {status.Text.ToLowerInvariant()}"));
        }
        Apply();
        FrameworkElement content = line;
        if (path is null && project.Path is not null && groupId is not null)
        {
            var actions = new StackPanel();
            actions.Children.Add(line);
            var remove = GroupButton("Remove", () => ChangeProjectGroups(updated => updated.Remove(groupId, project.Id)));
            AutomationProperties.SetAutomationId(remove, automationId + ".remove");
            AutomationProperties.SetName(remove, $"Remove {name} from its group");
            actions.Children.Add(remove);
            content = actions;
        }
        var host = new Border { Child = content, CanDrag = true, Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent) };
        host.DragStarting += (_, args) => StartGroupDrag(args, project with { Path = path ?? project.Path }, groupId, model?.Title ?? ProjectShelf.Title(null, project.Path));
        host.DropCompleted += (_, args) => EndGroupDrag(row, args.DropResult);
        host.ContextRequested += (sender, args) => ShowGroupMenu((FrameworkElement)sender, args, project);
        if (model is not null)
        {
            void Changed(object? sender, PropertyChangedEventArgs args)
            {
                if (args.PropertyName is null or nameof(RecentProject.Title) or nameof(RecentProject.ShelfLine) or nameof(RecentProject.ShowsCancel)
                    or nameof(RecentProject.ShowsPoster) or nameof(RecentProject.ShelfAccessibleName)) Apply();
            }
            host.Loaded += (_, _) =>
            {
                model.PropertyChanged -= Changed;
                model.PropertyChanged += Changed;
                Apply();
            };
            // A reordered part is loaded again before the old Unloaded arrives: keep listening while it is in the tree.
            host.Unloaded += (_, _) => { if (!host.IsLoaded) model.PropertyChanged -= Changed; };
        }
        return host;
    }

    private void ProjectContainerChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        args.ItemContainer.ContextRequested -= RecentGroupMenuRequested;
        if (!args.InRecycleQueue && args.Item is SidebarRow row && ProjectGroups.MembershipTarget(row, CurrentGroupedProject?.Reference) is not null)
            args.ItemContainer.ContextRequested += RecentGroupMenuRequested;
    }

    private void RecentGroupMenuRequested(UIElement sender, ContextRequestedEventArgs args)
    {
        if (sender is ListViewItem { Content: SidebarRow item } row && ProjectGroups.MembershipTarget(item, CurrentGroupedProject?.Reference) is { } project)
            ShowGroupMenu(row, args, project);
    }

    private void OpenProjectDragStarting(UIElement sender, DragStartingEventArgs args)
    {
        if (CurrentGroupedProject is { } current) StartGroupDrag(args, current.Reference, null, editor?.ViewModel.Title);
        else args.Cancel = true;
    }

    private void RecentGroupDragStarting(UIElement sender, DragStartingEventArgs args)
    {
        if (sender is FrameworkElement { Tag: RecentProject recent }) StartGroupDrag(args, recent.GroupReference, null, recent.Title);
        else args.Cancel = true;
    }

    /// <summary>The membership menu every project row shares (Recent, Project, Full take and members): Add to or Remove from each
    /// manual group. It opens from the context menu key and Shift+F10 too.</summary>
    private void ShowGroupMenu(FrameworkElement target, ContextRequestedEventArgs args, ProjectGroupReference project)
    {
        var menu = new MenuFlyout();
        var groups = ProjectGroups.Read(App.Services.Settings).Entries;
        if (!project.Verified)
        {
            menu.Items.Add(new MenuFlyoutItem { Text = "Add to Group", IsEnabled = false });
            menu.Items.Add(new MenuFlyoutItem { Text = "Open the project to verify it.", IsEnabled = false });
            menu.ShowAt(target);
            args.Handled = true;
            return;
        }
        if (groups.Count == 0)
        {
            menu.Items.Add(new MenuFlyoutItem { Text = "Add to Group", IsEnabled = false });
            menu.Items.Add(new MenuFlyoutItem { Text = "Create a group with + next to Groups.", IsEnabled = false });
        }
        foreach (var group in groups)
        {
            var existing = group.Projects.FirstOrDefault(member => ProjectGroups.Matches(member, project));
            var item = new MenuFlyoutItem { Text = existing is null ? $"Add to {group.Name}" : $"Remove from {group.Name}" };
            item.Click += (_, _) => ChangeProjectGroups(updated => existing is null ? updated.Add(group.Id, project) : updated.Remove(group.Id, existing.Id));
            menu.Items.Add(item);
        }
        menu.ShowAt(target);
        args.Handled = true;
    }

    /// <summary>A project row's drag starts: a member's drag shows the remove target under Groups.</summary>
    private void StartGroupDrag(DragStartingEventArgs args, ProjectGroupReference project, string? groupId, string? title)
    {
        if (!project.Verified) { args.Cancel = true; return; }
        args.Data.RequestedOperation = DataPackageOperation.Copy;
        var drag = new GroupDrag(project, groupId, title);
        var payload = JsonSerializer.Serialize(drag);
        args.Data.SetData(GroupDragFormat, payload);
        args.Data.Properties[GroupDragFormat] = payload;
        if (groupId is not null) args.Data.SetData(GroupDragFormat + ".member", groupId);
        activeGroupDrag = drag;
        if (groupId is not null) DispatcherQueue.TryEnqueue(SyncProjectGroups);
    }

    /// <summary>The drag ended: the remove target goes, and a cancelled drag gives focus back to its row.</summary>
    private void EndGroupDrag(Control? source, DataPackageOperation result)
    {
        hideGroupCue?.Invoke();
        hideGroupCue = null;
        var member = activeGroupDrag?.GroupId is not null;
        activeGroupDrag = null;
        if (member) SyncProjectGroups();
        if (result == DataPackageOperation.None) source?.Focus(FocusState.Programmatic);
    }

    private void RecentGroupDropCompleted(UIElement sender, DropCompletedEventArgs args)
    {
        var item = sender is DependencyObject node ? FindAncestor<ListViewItem>(node) : null;
        EndGroupDrag(item, args.DropResult);
    }

    private static T? FindAncestor<T>(DependencyObject node) where T : DependencyObject
    {
        for (var current = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(node); current is not null; current = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(current))
            if (current is T match) return match;
        return null;
    }

    /// <summary>A manual group header, or the remove target with a null <paramref name="target"/>. While a drag is over it, it gets a
    /// tint.text outline, a tint.selection fill, a + or − glyph and what the drop does ("Add to …", "Remove from …", or
    /// "Already in …"); leaving or cancelling restores it at once. A drop that changes nothing says so in the line under GROUPS.</summary>
    private Grid DropTarget(FrameworkElement content, string? target, FrameworkElement? focusTarget = null)
    {
        var accessible = focusTarget ?? content;
        var originalName = AutomationProperties.GetName(accessible);
        var glyph = new FontIcon { FontSize = RowText, Foreground = ShelfBrush(Ui.HighContrast ? "VcTintOnBrush" : "VcTintTextBrush") };
        var label = new TextBlock { FontSize = RowText, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis, TextWrapping = TextWrapping.NoWrap };
        if (Ui.HighContrast) label.Foreground = ShelfBrush("VcTintOnBrush");
        var cue = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, Padding = new Thickness(6, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center };
        cue.Children.Add(glyph);
        cue.Children.Add(label);
        var overlay = new Border
        {
            Child = cue, CornerRadius = new CornerRadius(4), BorderThickness = new Thickness(1), Visibility = Visibility.Collapsed, IsHitTestVisible = false,
            BorderBrush = ShelfBrush("VcTintTextBrush"), Background = ShelfBrush("VcTintSelectionBrush"),
        };
        var host = new Grid { AllowDrop = true, Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent) };
        host.Children.Add(content);
        host.Children.Add(overlay);
        bool Accepts(DataPackageView data) => data.Contains(GroupDragFormat) && (target is not null || data.Contains(GroupDragFormat + ".member"));
        void Show(DragEventArgs args)
        {
            var drag = activeGroupDrag;
            if (drag is null && args.DataView.Properties.TryGetValue(GroupDragFormat, out var value) && value is string payload)
            {
                try { drag = JsonSerializer.Deserialize<GroupDrag>(payload); }
                catch (JsonException) { return; }
            }
            if (drag?.Project is not { Verified: true } project) return;
            var outcome = ProjectGroups.Read(App.Services.Settings).DropOutcome(project, drag.Title ?? "", drag.GroupId, target);
            hideGroupCue?.Invoke();
            hideGroupCue = Hide;
            glyph.Glyph = outcome.Glyph switch { "plus" => AddGlyph, "minus" => RemoveGlyph, _ => CheckGlyph };
            label.Text = outcome.Label;
            overlay.Visibility = Visibility.Visible;
            content.Opacity = 0;
            args.DragUIOverride.Caption = outcome.Label;
            args.DragUIOverride.IsCaptionVisible = true;
            AutomationProperties.SetName(accessible, outcome.Label);
        }
        void Hide()
        {
            AutomationProperties.SetName(accessible, originalName);
            overlay.Visibility = Visibility.Collapsed;
            content.Opacity = 1;
        }
        host.DragEnter += (_, args) => { if (Accepts(args.DataView)) Show(args); };
        host.DragOver += (_, args) =>
        {
            if (!Accepts(args.DataView)) return;
            args.AcceptedOperation = DataPackageOperation.Copy;
            args.Handled = true;
        };
        host.DragLeave += (_, _) => Hide();
        host.Drop += async (_, args) =>
        {
            Hide();
            if (!Accepts(args.DataView)) return;
            var deferral = args.GetDeferral();
            args.Handled = true;
            try
            {
                if (await args.DataView.GetDataAsync(GroupDragFormat) is string text
                    && JsonSerializer.Deserialize<GroupDrag>(text) is { Project: not null } drag && (target is not null || drag.GroupId is not null))
                    await EditGroups(groups => GroupEdits.Drop(groups, [new(drag.Project, drag.GroupId, drag.Title ?? ProjectShelf.Title(null, drag.Project.Path))], target)
                        is var (changed, notice) ? (changed, notice, false) : (false, null, false));
            }
            catch (Exception exception) { ShowError(exception, "Drop project"); }
            finally
            {
                try { EndGroupDrag(null, DataPackageOperation.Copy); }
                finally { deferral.Complete(); }
            }
        };
        return host;
    }

    private static Button GroupButton(string text, Action click)
    {
        var button = new Button { Content = text };
        button.Click += (_, _) => click();
        return button;
    }

    private static void SetGroupAction(Button button, bool enabled, string reason)
    {
        button.IsEnabled = enabled;
        AutomationProperties.SetHelpText(button, enabled ? "" : reason);
        ToolTipService.SetToolTip(button, enabled ? null : reason);
    }
}
