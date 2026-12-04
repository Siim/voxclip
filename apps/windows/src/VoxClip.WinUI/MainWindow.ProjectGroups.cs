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
    private readonly HashSet<string> collapsedProjectGroups = [];
    private readonly HashSet<RecentProject> watchedProjectGroupRecents = [];
    private string? projectGroupsSnapshot;
    private string projectGroupName = "";
    private readonly Dictionary<string, string> projectRenameDrafts = [];
    private readonly Dictionary<string, TextBox> projectRenameFields = [];
    private GroupRenameFocus? pendingGroupRenameFocus;
    private string? projectWaitingForGroupSuggestion;
    private CancellationTokenSource? groupSuggestionRequest;
    private GroupOffer? projectGroupOffer;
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
    private sealed record GroupOffer(string ProjectId, string ConnectorId, string Name);
    private sealed record GroupOfferView(GroupOffer Offer, ProjectGroupReference Project, bool IsMember);
    private sealed record GroupRenameFocus(string GroupId, int Start, int Length, FocusState State);

    private ImportedProject? CurrentGroupedProject => editor is { IsDemo: false } current && ProjectPath is { } path
        ? new(new(current.ViewModel.Project.Id, path), current.ViewModel.Project.CreatedAt, Path.GetDirectoryName(current.ViewModel.Project.Media.Source.AbsolutePath)) : null;

    private void ResetProjectGroupSuggestion(string? projectId)
    {
        groupSuggestionRequest?.Cancel();
        groupSuggestionRequest = null;
        projectWaitingForGroupSuggestion = projectId;
        projectGroupOffer = null;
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
            projectGroupOffer = new(project.Id, selected, name);
            SyncProjectGroupOffer(ProjectGroups.Read(App.Services.Settings));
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
        var repair = groups.RepairPaths(known, File.Exists);
        SyncProjectGroupOffer(groups);
        var snapshot = JsonSerializer.Serialize(new { manual = groups.Encode(), automatic, current, title = editor?.ViewModel.Project.Title,
            recents = recent.Select(item => item.Path), locations = groups.Entries.Concat(automatic)
                .SelectMany(group => group.Projects).Select(project => ProjectGroups.ResolvePath(project, known, File.Exists)) });
        if (snapshot == projectGroupsSnapshot) return;
        projectGroupsSnapshot = snapshot;
        foreach (var (groupId, field) in projectRenameFields)
            if (field.FocusState != FocusState.Unfocused)
                pendingGroupRenameFocus = new(groupId, field.SelectionStart, field.SelectionLength, field.FocusState);
        projectRenameFields.Clear();
        var groupIds = groups.Entries.Select(group => group.Id).ToHashSet(StringComparer.Ordinal);
        foreach (var id in projectRenameDrafts.Keys.Where(id => !groupIds.Contains(id)).ToArray()) projectRenameDrafts.Remove(id);
        ProjectGroupsHost.Children.Clear();
        var name = new TextBox { Header = "Group name", Text = projectGroupName, MinWidth = 0 };
        void CreateGroup() => ChangeProjectGroups(updated =>
        {
            if (updated.Create(name.Text) is null) return false;
            projectGroupName = "";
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
            if (args.Key != Windows.System.VirtualKey.Enter || !create.IsEnabled) return;
            CreateGroup();
            args.Handled = true;
        };
        CheckName();
        ProjectGroupsHost.Children.Add(name);
        ProjectGroupsHost.Children.Add(create);
        ProjectGroupsHost.Children.Add(GroupSection(automatic[0], -1, groups));
        for (var index = 0; index < groups.Entries.Count; index++)
            ProjectGroupsHost.Children.Add(GroupSection(groups.Entries[index], index, groups));
        foreach (var section in automatic.Skip(1)) ProjectGroupsHost.Children.Add(GroupSection(section, -1, groups));
        var remove = new Border
        {
            Child = new TextBlock { Text = "Drop here to remove from group", TextWrapping = TextWrapping.Wrap },
            Padding = new Thickness(6), Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent),
            Opacity = groups.Entries.Count > 0 ? 1 : 0.5,
        };
        ToolTipService.SetToolTip(remove, groups.Entries.Count > 0 ? "Drag a project here from its group." : "Create a group in Projects first.");
        if (groups.Entries.Count > 0) GroupDropTarget(remove, removing: true, (updated, drag) => updated.Remove(drag.GroupId!, drag.Project.Id));
        ProjectGroupsHost.Children.Add(remove);
        RestoreGroupRenameFocus();
        if (repair) ChangeProjectGroups(updated => updated.RepairPaths(GroupProjectLocations(), File.Exists));
    }

    private void SyncProjectGroupOffer(ProjectGroups groups)
    {
        GroupOfferView? next = null;
        if (projectGroupOffer is { } offer && CurrentGroupedProject?.Reference is { } project && project.Id == offer.ProjectId
            && App.Services.Get("llm.connector", "") == offer.ConnectorId)
            next = new(offer, project, groups.Entries.Any(group => group.Name.Equals(offer.Name, StringComparison.OrdinalIgnoreCase)
                && group.Projects.Any(member => ProjectGroups.Matches(member, project))));
        if (next == shownGroupOffer) return;
        shownGroupOffer = next;
        ProjectGroupOfferHost.Visibility = next is null ? Visibility.Collapsed : Visibility.Visible;
        ProjectGroupOfferHost.Content = null;
        if (next is not { Offer: var suggestion, Project: var offeredProject }) return;
        var add = GroupButton($"＋ Add to {suggestion.Name}", () => ChangeProjectGroups(updated =>
            suggestion == projectGroupOffer && CurrentGroupedProject?.Reference is { } active && ProjectGroups.Matches(offeredProject, active)
            && App.Services.Get("llm.connector", "") == suggestion.ConnectorId && updated.AcceptSuggestion(suggestion.Name, active)));
        SetGroupAction(add, !next.IsMember, "This project is already in the group.");
        ProjectGroupOfferHost.Content = add;
    }

    private void RestoreGroupRenameFocus()
    {
        if (pendingGroupRenameFocus is not { } focus) return;
        if (!projectRenameFields.TryGetValue(focus.GroupId, out var field) || collapsedProjectGroups.Contains(focus.GroupId))
        {
            pendingGroupRenameFocus = null;
            return;
        }
        void ApplyFocus()
        {
            if (pendingGroupRenameFocus != focus || projectRenameFields.GetValueOrDefault(focus.GroupId) != field) return;
            pendingGroupRenameFocus = null;
            if (!field.Focus(focus.State)) return;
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
        if (args.PropertyName == nameof(RecentProject.IsLoaded)) SyncProjectGroups();
    }

    private void StopWatchingProjectGroups()
    {
        projectCalendarTimer?.Stop();
        projectCalendarTimer = null;
        if (projectCalendarHook is { } hook)
            RemoveWindowSubclass(WinRT.Interop.WindowNative.GetWindowHandle(this), hook, 1);
        projectCalendarHook = null;
        ResetProjectGroupSuggestion(null);
        foreach (var item in watchedProjectGroupRecents) item.PropertyChanged -= GroupRecentChanged;
        watchedProjectGroupRecents.Clear();
    }

    private StackPanel GroupSection(ProjectGroup group, int index, ProjectGroups groups)
    {
        var section = new StackPanel { Spacing = 2 };
        var body = new StackPanel { Spacing = 2, Visibility = collapsedProjectGroups.Contains(group.Id) ? Visibility.Collapsed : Visibility.Visible };
        var header = GroupButton($"▸ {group.Name}", () =>
        {
            if (!collapsedProjectGroups.Remove(group.Id)) collapsedProjectGroups.Add(group.Id);
            body.Visibility = collapsedProjectGroups.Contains(group.Id) ? Visibility.Collapsed : Visibility.Visible;
        });
        header.HorizontalAlignment = HorizontalAlignment.Stretch;
        header.HorizontalContentAlignment = HorizontalAlignment.Left;
        AutomationProperties.SetName(header, group.Name);
        section.Children.Add(header);
        section.Children.Add(body);
        if (index >= 0)
        {
            GroupDropTarget(header, removing: false, (updated, drag) => updated.Add(group.Id, drag.Project));
            if (projectRenameDrafts.GetValueOrDefault(group.Id)?.Trim() == group.Name) projectRenameDrafts.Remove(group.Id);
            var name = new TextBox { Text = projectRenameDrafts.GetValueOrDefault(group.Id, group.Name), MinWidth = 0 };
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
                if (name.Text == group.Name) projectRenameDrafts.Remove(group.Id);
                else projectRenameDrafts[group.Id] = name.Text;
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
        }
        if (group.Projects.Count == 0)
            body.Children.Add(new TextBlock { Text = index >= 0 ? "Drop a project here or use its context menu." : "No projects yet.", TextWrapping = TextWrapping.Wrap });
        foreach (var project in group.Projects) body.Children.Add(GroupProjectRow(project, index >= 0 ? group.Id : null));
        return section;
    }

    private FrameworkElement GroupProjectRow(ProjectGroupReference project, string? groupId)
    {
        var path = ProjectGroups.ResolvePath(project, GroupProjectLocations(), File.Exists);
        var recent = path is null ? null : home.ViewModel.RecentProjects.FirstOrDefault(item => item.Path.Equals(path, StringComparison.OrdinalIgnoreCase));
        var current = CurrentGroupedProject is { } active && ProjectGroups.Matches(project, active.Reference);
        var title = (current ? editor?.ViewModel.Project.Title : null) ?? recent?.Title ?? Path.GetFileNameWithoutExtension(project.Path) ?? "Unsaved project";
        var missing = path is null && project.Path is not null;
        var row = GroupButton(title, async () => { if (path is not null) await OpenPathAsync(path, ShellPath.RecentRow); });
        row.HorizontalAlignment = HorizontalAlignment.Stretch;
        row.HorizontalContentAlignment = HorizontalAlignment.Left;
        row.Content = new TextBlock { Text = missing ? $"{title} · Missing project" : title, TextTrimming = TextTrimming.CharacterEllipsis };
        if (recent is not null)
        {
            var copy = new StackPanel();
            var heading = new TextBlock { TextTrimming = TextTrimming.CharacterEllipsis };
            heading.SetBinding(TextBlock.TextProperty, new Binding { Source = recent, Path = new PropertyPath(nameof(RecentProject.Title)) });
            var duration = new TextBlock { FontSize = 11 };
            duration.SetBinding(TextBlock.TextProperty, new Binding { Source = recent, Path = new PropertyPath(nameof(RecentProject.Duration)) });
            copy.Children.Add(heading);
            copy.Children.Add(duration);
            var media = new MediaThumbnail { Width = 36, Height = 20, CornerRadius = new CornerRadius(3), Surface = CaptionCardSurface.Sidebar };
            media.SetBinding(MediaThumbnail.MediaProperty, new Binding { Source = recent, Path = new PropertyPath(nameof(RecentProject.Media)) });
            var layout = new Grid { ColumnSpacing = 6 };
            layout.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            layout.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            layout.Children.Add(media);
            Grid.SetColumn(copy, 1);
            layout.Children.Add(copy);
            row.Content = layout;
        }
        SetGroupAction(row, path is not null, missing ? "The project file could not be found." : "This project has not been saved.");
        FrameworkElement content = row;
        if (missing && groupId is not null)
        {
            var actions = new StackPanel();
            actions.Children.Add(row);
            actions.Children.Add(GroupButton("Remove", () => ChangeProjectGroups(updated => updated.Remove(groupId, project.Id))));
            content = actions;
        }
        var host = new Border { Child = content, CanDrag = true, Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent) };
        host.DragStarting += (_, args) => StartGroupDrag(args, project with { Path = path ?? project.Path }, groupId);
        host.ContextRequested += (sender, args) => ShowGroupMenu((FrameworkElement)sender, args, project);
        return host;
    }

    private void ProjectContainerChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        args.ItemContainer.ContextRequested -= RecentGroupMenuRequested;
        if (!args.InRecycleQueue && args.Item is SidebarRow { Recent: not null })
            args.ItemContainer.ContextRequested += RecentGroupMenuRequested;
    }

    private void RecentGroupMenuRequested(UIElement sender, ContextRequestedEventArgs args)
    {
        if (sender is ListViewItem { Content: SidebarRow { Recent: { } recent } } row)
            ShowGroupMenu(row, args, recent.GroupReference);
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
        if (groups.Count == 0) menu.Items.Add(new MenuFlyoutItem { Text = "Add to Group — create a group in Projects first", IsEnabled = false });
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
