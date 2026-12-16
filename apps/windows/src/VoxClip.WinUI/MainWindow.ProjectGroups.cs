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
    /// <summary>Groups + shows the name field until a group is created or Escape (design.md §3.4).</summary>
    private bool creatingProjectGroup;
    private readonly ProjectGroupSidebarState groupSidebar = new();
    private readonly Dictionary<string, TextBox> projectRenameFields = [];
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

    private sealed record GroupDrag(ProjectGroupReference Project, string? GroupId);
    /// <summary>A footer member row: its group (when manual), resolved file, live display model, and whether it is the open project.</summary>
    private sealed record ShelfMember(ProjectGroupReference Project, string? GroupId, string? Path, RecentProject? Model, bool IsOpen);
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

    private async void ChangeProjectGroups(Func<ProjectGroups, bool> change)
    {
        try
        {
            await projectGroupWrites.WaitAsync(lifetime.Token);
            try
            {
                var groups = ProjectGroups.Read(App.Services.Settings);
                if (change(groups)) await App.Services.SetAsync(ProjectGroups.Key, groups.Encode(), lifetime.Token);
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
        var entries = ShelfFooter.Entries(shelf, ShelfExpansion.Groups(settings), creatingProjectGroup);
        var members = ShelfMembers(entries, recent, known, current, reviewing, exporting);
        var snapshot = JsonSerializer.Serialize(new { manual = groups.Encode(), entries, current, creatingProjectGroup,
            recents = recent.Select(item => item.Path), locations = groups.Entries.Concat(automatic)
                .SelectMany(group => group.Projects).Select(project => ProjectGroups.ResolvePath(project, known)) });
        if (snapshot == projectGroupsSnapshot) return;
        projectGroupsSnapshot = snapshot;
        foreach (var gone in projectRenameFields.Keys.Where(id => groups.Entries.All(group => group.Id != id)).ToArray()) projectRenameFields.Remove(gone);
        groupSidebar.KeepExistingDrafts(groups.Entries);
        // Keyed parts, never cleared: an unchanged entry keeps its view, and a changed one rebuilds in place keeping focus (R4).
        var byKey = entries.ToDictionary(entry => entry.Key, StringComparer.Ordinal);
        footerParts.Sync(ProjectGroupsHost.Children, entries.Select(entry => (entry.Key, FooterSignature(entry, groups, members))).ToArray(),
            _ => new Border(), (key, part) => RebuildFooterPart((Border)part, byKey[key], groups, members));
        RestoreGroupRenameFocus();
        if (repair) ChangeProjectGroups(updated => updated.RepairPaths(GroupProjectLocations()));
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
            members[entry.Key] = new(project, entry.Manual ? entry.SectionId : null, path, model, current?.Reference.Id == project.Id);
        }
        shelfMembers.Keep(own);
        return members;
    }

    /// <summary>What a footer part's view depends on beyond the live models it binds; a part rebuilds only when this changes.</summary>
    private string FooterSignature(ShelfEntry entry, ProjectGroups groups, IReadOnlyDictionary<string, ShelfMember> members) => entry.Kind switch
    {
        ShelfEntryKind.GroupsHeader => $"{entry}|{creatingProjectGroup}",
        ShelfEntryKind.NameField => $"{entry}|{string.Join('/', groups.Entries.Select(group => group.Name))}",
        ShelfEntryKind.Group => $"{entry}|{groups.Entries.ToList().FindIndex(group => group.Id == entry.SectionId)}/{groups.Entries.Count}",
        ShelfEntryKind.Member when members.TryGetValue(entry.Key, out var member) =>
            $"{entry}|{member.Path}|{member.IsOpen}|{(member.Model is { } model ? System.Runtime.CompilerServices.RuntimeHelpers.GetHashCode(model) : 0)}",
        _ => entry.ToString(),
    };

    /// <summary>Rebuilds one footer part in place. Focus inside it moves to its new first control (the disclosure header), with the
    /// same focus state, so toggling from the keyboard keeps focus on that header.</summary>
    private void RebuildFooterPart(Border part, ShelfEntry entry, ProjectGroups groups, IReadOnlyDictionary<string, ShelfMember> members)
    {
        var renaming = false;
        if (entry is { Kind: ShelfEntryKind.Group, SectionId: { } groupId } && projectRenameFields.Remove(groupId, out var field) && field.FocusState != FocusState.Unfocused)
        {
            groupSidebar.RenameFocus = new(groupId, field.SelectionStart, field.SelectionLength);
            renaming = true;
        }
        var focus = part.Child is { } old ? FocusWithin(old) : null;
        part.Child = ShelfEntryView(entry, groups, members);
        if (focus is { } state && !renaming) KeepFooterFocus(part, state);
    }

    private FocusState? FocusWithin(UIElement scope)
    {
        if (Root.XamlRoot is null || FocusManager.GetFocusedElement(Root.XamlRoot) is not DependencyObject focused) return null;
        for (var node = focused; node is not null; node = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(node))
            if (ReferenceEquals(node, scope)) return (focused as Control)?.FocusState is { } state && state != FocusState.Unfocused ? state : FocusState.Programmatic;
        return null;
    }

    private static void KeepFooterFocus(Border part, FocusState state)
    {
        void Focus()
        {
            if (FocusManager.FindFirstFocusableElement(part) is Control control) control.Focus(state);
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

    /// <summary>The footer's brushes follow its theme: a theme change redraws every part in place.</summary>
    private void FooterThemeChanged(FrameworkElement sender, object args)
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

    private FrameworkElement ShelfEntryView(ShelfEntry entry, ProjectGroups groups, IReadOnlyDictionary<string, ShelfMember> members) => entry.Kind switch
    {
        ShelfEntryKind.GroupsHeader => GroupsHeader(entry),
        ShelfEntryKind.NameField => GroupNameField(groups),
        ShelfEntryKind.Group => GroupSection(entry, groups),
        ShelfEntryKind.Member => Indented(GroupProjectRow(members[entry.Key])),
        ShelfEntryKind.Note => Indented(new TextBlock { Text = entry.Title, FontSize = LabelText, TextWrapping = TextWrapping.Wrap, Foreground = ShelfBrush("VcTextSecondaryBrush") }),
        ShelfEntryKind.RemoveTarget => RemoveTarget(),
        ShelfEntryKind.HistoryHeader => ShelfDisclosure(entry.Title, ArchiveGlyph, entry.Count, entry.Expanded, "voxclip.explorer.history", compact: false,
            () => SetShelfExpanded(ShelfExpansion.HistoryKey, !entry.Expanded), divider: true),
        _ => ShelfDisclosure(entry.Title, entry.SectionId == "week" ? CalendarGlyph : FolderGlyph, entry.Count, entry.Expanded,
            "voxclip.explorer.history." + entry.SectionId, compact: true, () => SetShelfExpanded(ShelfExpansion.HistorySectionKey(entry.SectionId!), !entry.Expanded)),
    };

    private static readonly double RowText = 13, LabelText = 11;
    private static readonly string ChevronGlyph = ((char)0xE76C).ToString(), FolderGlyph = ((char)0xE8B7).ToString(), ArchiveGlyph = ((char)0xE7B8).ToString(),
        CalendarGlyph = ((char)0xE787).ToString(), WarningGlyph = ((char)0xE7BA).ToString(), ReviewGlyph = ((char)0xE823).ToString(),
        FileGlyph = ((char)0xE8A5).ToString(), RemoveGlyph = ((char)0xE738).ToString();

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
        add.Click += (_, _) =>
        {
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

    /// <summary>The field + inserts: Enter creates, Escape cancels, Create is disabled with its reason until the name is unique.</summary>
    private FrameworkElement GroupNameField(ProjectGroups groups)
    {
        var name = new TextBox { PlaceholderText = "Group name", Text = projectGroupName, MinWidth = 0, FontSize = RowText };
        AutomationProperties.SetName(name, "Group name");
        AutomationProperties.SetAutomationId(name, "voxclip.explorer.groupName");
        void CreateGroup() => ChangeProjectGroups(updated =>
        {
            if (updated.Create(name.Text) is null) return false;
            projectGroupName = "";
            creatingProjectGroup = false;
            return true;
        });
        var create = GroupButton("Create group", CreateGroup);
        void CheckName()
        {
            projectGroupName = name.Text;
            SetGroupAction(create, groups.ValidName(name.Text) is not null, "Enter a unique group name.");
        }
        name.TextChanged += (_, _) => CheckName();
        name.KeyDown += (_, args) =>
        {
            if (args.Key == Windows.System.VirtualKey.Escape)
            {
                projectGroupName = "";
                creatingProjectGroup = false;
                args.Handled = true;
                SyncProjectGroups();
                return;
            }
            if (args.Key != Windows.System.VirtualKey.Enter || !create.IsEnabled) return;
            CreateGroup();
            args.Handled = true;
        };
        name.Loaded += (_, _) => name.Focus(FocusState.Programmatic);
        CheckName();
        var layout = new Grid { ColumnSpacing = 4 };
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        layout.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        layout.Children.Add(name);
        Grid.SetColumn(create, 1);
        layout.Children.Add(create);
        return layout;
    }

    /// <summary>Package 2 shows it only during a member drag; until then it shows only while a manual group is open.</summary>
    private FrameworkElement RemoveTarget()
    {
        var secondary = ShelfBrush("VcTextSecondaryBrush");
        var copy = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        copy.Children.Add(new FontIcon { Glyph = RemoveGlyph, FontSize = LabelText, Foreground = secondary });
        copy.Children.Add(new TextBlock { Text = "Drop here to remove from group", FontSize = LabelText, TextWrapping = TextWrapping.Wrap, Foreground = secondary });
        var remove = new Border { Child = copy, Padding = new Thickness(0, 4, 0, 4), Margin = new Thickness(12, 0, 0, 0), MinHeight = 24,
            Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent) };
        AutomationProperties.SetAutomationId(remove, "voxclip.explorer.removeFromGroup");
        ToolTipService.SetToolTip(remove, "Drag a project here from its group.");
        GroupDropTarget(remove, removing: true, (updated, drag) => updated.Remove(drag.GroupId!, drag.Project.Id));
        return remove;
    }

    /// <summary>A group, Import history or an import section: chevron, glyph, the name in body type and the true count. 28 epx.</summary>
    private Button ShelfDisclosure(string title, string? glyph, int count, bool expanded, string automationId, bool compact, Action toggle, bool divider = false)
    {
        var secondary = ShelfBrush("VcTextSecondaryBrush");
        var layout = new Grid { ColumnSpacing = 6 };
        foreach (var width in new[] { new GridLength(12), GridLength.Auto, new GridLength(1, GridUnitType.Star), GridLength.Auto })
            layout.ColumnDefinitions.Add(new ColumnDefinition { Width = width });
        layout.Children.Add(new FontIcon
        {
            Glyph = ChevronGlyph, FontSize = 9, Foreground = secondary, RenderTransformOrigin = new Windows.Foundation.Point(0.5, 0.5),
            RenderTransform = new Microsoft.UI.Xaml.Media.RotateTransform { Angle = expanded ? 90 : 0 },
        });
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
            Content = layout, MinHeight = 28, Padding = new Thickness(4, 0, 4, 0),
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
        return button;
    }

    private void RefreshProjectGroupOffer() => SyncProjectGroupOffer(ProjectGroups.Read(App.Services.Settings));

    private void SyncProjectGroupOffer(ProjectGroups groups)
    {
        GroupOfferView? next = null;
        if (groupSidebar.Offer is { } offer && CurrentGroupedProject?.Reference is { } project && project.Id == offer.ProjectId
            && App.Services.Get("llm.connector", "") == offer.ConnectorId)
            next = new(offer, project, groups.Entries.Any(group => group.Name.Equals(offer.Name, StringComparison.OrdinalIgnoreCase)
                && group.Projects.Any(member => ProjectGroups.Matches(member, project))));
        if (next == shownGroupOffer) return;
        shownGroupOffer = next;
        ProjectGroupOfferHost.Visibility = next is null ? Visibility.Collapsed : Visibility.Visible;
        ProjectGroupOfferHost.Content = null;
        if (next is not { Offer: var suggestion, Project: var offeredProject }) return;
        var add = GroupButton($"＋ Add to {suggestion.Name}", () => ChangeProjectGroups(updated =>
            suggestion == groupSidebar.Offer && CurrentGroupedProject?.Reference is { } active && ProjectGroups.Matches(offeredProject, active)
            && App.Services.Get("llm.connector", "") == suggestion.ConnectorId && updated.AcceptSuggestion(suggestion.Name, active)));
        SetGroupAction(add, !next.IsMember, "This project is already in the group.");
        ProjectGroupOfferHost.Content = add;
    }

    private void RestoreGroupRenameFocus()
    {
        if (groupSidebar.RenameFocus is not { } focus) return;
        if (!projectRenameFields.TryGetValue(focus.GroupId, out var field) || !ShelfExpansion.Group(App.Services.Settings, focus.GroupId))
        {
            groupSidebar.RenameFocus = null;
            return;
        }
        void ApplyFocus()
        {
            if (groupSidebar.RenameFocus != focus || projectRenameFields.GetValueOrDefault(focus.GroupId) != field) return;
            groupSidebar.RenameFocus = null;
            if (!field.Focus(FocusState.Programmatic)) return;
            var start = Math.Min(focus.Start, field.Text.Length);
            field.Select(start, Math.Min(focus.Length, field.Text.Length - start));
        }
        void Restore(object sender, RoutedEventArgs args)
        {
            field.Loaded -= Restore;
            ApplyFocus();
        }
        if (field.IsLoaded) ApplyFocus();
        else field.Loaded += Restore;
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
        TranscriptionActivity.Changed -= ShelfTranscriptionChanged;
        projectCalendarTimer?.Stop();
        projectCalendarTimer = null;
        if (projectCalendarHook is { } hook)
            RemoveWindowSubclass(WinRT.Interop.WindowNative.GetWindowHandle(this), hook, 1);
        projectCalendarHook = null;
        ResetProjectGroupSuggestion(null);
        foreach (var item in watchedProjectGroupRecents) item.PropertyChanged -= GroupRecentChanged;
        watchedProjectGroupRecents.Clear();
    }

    /// <summary>A manual group: its disclosure (a drop target that adds) and, while open, the existing rename, move and delete
    /// controls, which package 2 moves into the context menu.</summary>
    private FrameworkElement GroupSection(ShelfEntry entry, ProjectGroups groups)
    {
        var index = groups.Entries.ToList().FindIndex(group => group.Id == entry.SectionId);
        var header = ShelfDisclosure(entry.Title, FolderGlyph, entry.Count, entry.Expanded, "voxclip.explorer.group." + entry.SectionId, compact: false,
            () => SetShelfExpanded(ShelfExpansion.GroupKey(entry.SectionId!), !entry.Expanded));
        GroupDropTarget(header, removing: false, (updated, drag) => updated.Add(entry.SectionId!, drag.Project));
        if (!entry.Expanded || index < 0) return header;
        var group = groups.Entries[index];
        var section = new StackPanel { Spacing = 2 };
        section.Children.Add(header);
        var body = new StackPanel { Spacing = 2, Margin = new Thickness(12, 0, 0, 0) };
        var name = new TextBox { Text = groupSidebar.RenameText(group), MinWidth = 0, FontSize = RowText };
        projectRenameFields[group.Id] = name;
        AutomationProperties.SetName(name, $"Name for {group.Name}");
        var rename = GroupButton("Rename group", () =>
        {
            var submitted = name.Text;
            ChangeProjectGroups(updated => updated.Rename(group.Id, submitted));
        });
        void CheckRename() => SetGroupAction(rename, groups.ValidName(name.Text, group.Id) is { } valid && valid != group.Name,
            "Enter a different, unique group name.");
        name.TextChanged += (_, _) =>
        {
            groupSidebar.EditRename(group, name.Text);
            CheckRename();
        };
        CheckRename();
        var earlier = GroupButton("↑", () => ChangeProjectGroups(updated => updated.Move(group.Id, -1)));
        var later = GroupButton("↓", () => ChangeProjectGroups(updated => updated.Move(group.Id, 1)));
        var delete = GroupButton("Delete", () => ChangeProjectGroups(updated => updated.Delete(group.Id)));
        AutomationProperties.SetName(earlier, $"Move {group.Name} up");
        AutomationProperties.SetName(later, $"Move {group.Name} down");
        AutomationProperties.SetName(delete, $"Delete {group.Name}");
        SetGroupAction(earlier, index > 0, "This is the first group.");
        SetGroupAction(later, index + 1 < groups.Entries.Count, "This is the last group.");
        ToolTipService.SetToolTip(delete, "Delete group only; projects are kept.");
        body.Children.Add(name);
        body.Children.Add(rename);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        actions.Children.Add(earlier);
        actions.Children.Add(later);
        actions.Children.Add(delete);
        body.Children.Add(actions);
        section.Children.Add(body);
        return section;
    }

    /// <summary>A group or import member in the Library row template (design.md §3.4): a 36 × 20 poster or a file glyph, the title cut
    /// in the middle, one second line. A member that can't open stays focusable and says why; it never opens a wrong file.</summary>
    /// <summary>A Groups or Import history member: the same row as Recent, live from its display model (title, length, clip
    /// count, video state, job), with open, drag, the membership menu, Cancel while it transcribes and, for a missing member
    /// of a manual group, Remove. The open project's row is its Recent row's model (design.md §3.4).</summary>
    private FrameworkElement GroupProjectRow(ShelfMember member)
    {
        var (project, groupId, path, model, _) = member;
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
        AutomationProperties.SetAutomationId(row, "explorer.row." + project.Id);
        ToolTipService.SetToolTip(row, project.Path ?? ProjectShelf.Title(null, null));
        // Cancel sits beside the row, not inside its button; the title column narrows and the title cuts again.
        var cancel = new HyperlinkButton { Content = "Cancel", Height = 32, Padding = new Thickness(6, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center, Tag = path };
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
            AutomationProperties.SetName(remove, $"Remove {name} from its group");
            actions.Children.Add(remove);
            content = actions;
        }
        var host = new Border { Child = content, CanDrag = true, Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent) };
        host.DragStarting += (_, args) => StartGroupDrag(args, project with { Path = path ?? project.Path }, groupId);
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
            host.Unloaded += (_, _) => model.PropertyChanged -= Changed;
        }
        return host;
    }

    private void ProjectContainerChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        args.ItemContainer.ContextRequested -= RecentGroupMenuRequested;
        if (!args.InRecycleQueue && args.Item is SidebarRow row && ProjectGroups.MembershipTarget(row) is not null)
            args.ItemContainer.ContextRequested += RecentGroupMenuRequested;
    }

    private void RecentGroupMenuRequested(UIElement sender, ContextRequestedEventArgs args)
    {
        if (sender is ListViewItem { Content: SidebarRow item } row && ProjectGroups.MembershipTarget(item) is { } project)
            ShowGroupMenu(row, args, project);
    }

    private void RecentGroupDragStarting(UIElement sender, DragStartingEventArgs args)
    {
        if (sender is FrameworkElement { Tag: RecentProject recent }) StartGroupDrag(args, recent.GroupReference, null);
        else args.Cancel = true;
    }

    private void ShowGroupMenu(FrameworkElement target, ContextRequestedEventArgs args, ProjectGroupReference project)
    {
        var menu = new MenuFlyout();
        var groups = ProjectGroups.Read(App.Services.Settings).Entries;
        if (groups.Count == 0) menu.Items.Add(new MenuFlyoutItem { Text = "Add to Group — create a group with + next to Groups", IsEnabled = false });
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

    private static void StartGroupDrag(DragStartingEventArgs args, ProjectGroupReference project, string? groupId)
    {
        args.Data.RequestedOperation = DataPackageOperation.Copy;
        args.Data.SetData(GroupDragFormat, JsonSerializer.Serialize(new GroupDrag(project, groupId)));
        if (groupId is not null) args.Data.SetData(GroupDragFormat + ".member", groupId);
    }

    private void GroupDropTarget(UIElement target, bool removing, Func<ProjectGroups, GroupDrag, bool> change)
    {
        target.AllowDrop = true;
        bool Accepts(DataPackageView data) => data.Contains(GroupDragFormat) && (!removing || data.Contains(GroupDragFormat + ".member"));
        target.DragOver += (_, args) =>
        {
            if (!Accepts(args.DataView)) return;
            args.AcceptedOperation = DataPackageOperation.Copy;
            args.Handled = true;
        };
        target.Drop += async (_, args) =>
        {
            if (!Accepts(args.DataView)) return;
            var deferral = args.GetDeferral();
            args.Handled = true;
            try
            {
                if (await args.DataView.GetDataAsync(GroupDragFormat) is string text
                    && JsonSerializer.Deserialize<GroupDrag>(text) is { Project: not null } drag && (!removing || drag.GroupId is not null))
                    ChangeProjectGroups(updated => change(updated, drag));
            }
            catch (Exception exception) { ShowError(exception, "Drop project"); }
            finally { deferral.Complete(); }
        };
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
