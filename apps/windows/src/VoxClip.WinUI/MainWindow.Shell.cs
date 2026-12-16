using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using VoxClip.App.Controls;
using VoxClip.App.ViewModels;

namespace VoxClip.App;

public sealed partial class MainWindow
{
    private ListView? clipStrip;
    private Button? clipToolsButton;
    internal Control? ClipStripFocusTarget => clipToolsButton;

    private Control? ProjectsFocusTarget()
    {
        if (Nav.IsPaneOpen) return Nav.ContainerFromMenuItem(Shell.Home) as Control ?? FocusManager.FindFirstFocusableElement(Nav) as Control ?? Nav;
        if (projectsRail) return ProjectsRailToggle;
        return FocusManager.FindFirstFocusableElement(AppTitleBar) as Control;
    }

    private void FocusClipTileOrTools(SidebarRow? row) => DispatcherQueue.TryEnqueue(() =>
    {
        if (row is not null && clipStrip is { } strip && Shell.ClipStripRows.Contains(row))
        {
            strip.ScrollIntoView(row);
            strip.UpdateLayout();
            if (strip.ContainerFromItem(row) is Control tile && tile.Focus(FocusState.Keyboard)) return;
        }
        clipToolsButton?.Focus(FocusState.Keyboard);
    });

    internal void BindClipStrip(ContentControl host)
    {
        host.ContentTemplate = (DataTemplate)Root.Resources["ClipStripTemplate"];
        host.Content = Shell;
    }

    private void ClipToolsLoaded(object sender, RoutedEventArgs args) => clipToolsButton = (Button)sender;
    private void ClipStripLoaded(object sender, RoutedEventArgs args) { clipStrip = (ListView)sender; SyncSelection(); }
    private void ClipStripUnloaded(object sender, RoutedEventArgs args) { if (ReferenceEquals(sender, clipStrip)) clipStrip = null; }
    private FrameworkElement? WorkspaceRowContainer(SidebarRow row) =>
        (Shell.ClipStripRows.Contains(row) ? clipStrip?.ContainerFromItem(row) : Nav.ContainerFromMenuItem(row)) as FrameworkElement;

    private void ClipStripSelectionChanged(object sender, SelectionChangedEventArgs args)
    {
        if (!syncingSelection && !ShowingHome && ReferenceEquals(sender, clipStrip) && clipStrip?.SelectedItem is SidebarRow { ClipId: { } id }
            && editor?.ViewModel.State?.ActiveClipId != id) ShowScope(id);
    }

    private async void ClipToolInvoked(object sender, ItemClickEventArgs args)
    {
        if (args.ClickedItem is not SidebarRow row || !row.IsEnabled) return;
        if (row.Kind == SidebarKind.FullTake)
        {
            clipToolsButton?.Flyout?.Hide();
            ShowScope(null);
        }
        else if (row.Kind == SidebarKind.Outline)
        {
            clipToolsButton?.Flyout?.Hide();
            SelectOutlineRow(row);
            editor?.FocusTranscript();
        }
        else if (row.Kind == SidebarKind.Action)
        {
            clipToolsButton?.Flyout?.Hide();
            await InvokeRowAsync(row);
        }
    }

    private void SelectOutlineRow(SidebarRow row)
    {
        if (editor is not { IsEnabled: true } page) return;
        ShowScope(page.ViewModel.State?.ActiveClipId, keepSelection: true);
        if (row.PartId is { } partId) page.ViewModel.SelectPart(partId);
        page.RevealOutline(row.WordIndex);
        SyncSelection();
    }

    private WeakReference<Control>? paletteReturnFocus;
    private (EditorViewModel Model, string Id, string Title)? renaming;
    private readonly ShellInputSession renameInput = new();
    private bool renameCompositionJustEnded;

    private void FinishInlineRename(bool save, bool restoreFocus = true)
    {
        if (renaming is not { } pending) return;
        if (save)
        {
            if (EditorViewModel.ClipTitleProblem(RenameTitle.Text) is { } problem) { RenameProblem.Text = problem; return; }
            var current = pending.Model.Clips.FirstOrDefault(clip => clip.Id == pending.Id);
            if (ShowingHome || !ReferenceEquals(editor?.ViewModel, pending.Model) || !RowEdits(pending.Id) || pending.Model.IsReadOnly
                || pending.Model.Busy || pending.Model.IsLeaving || current is null || current.Title != pending.Title)
            { RenameProblem.Text = "This clip changed or is not editable. Cancel and try again. Your edits are safe."; return; }
            if (RenameTitle.Text.Trim() != current.Title && !pending.Model.Rename(pending.Id, RenameTitle.Text))
            { RenameProblem.Text = "This clip couldn't be renamed. Your edits are still here."; return; }
        }
        renaming = null;
        RenameEditor.Visibility = Visibility.Collapsed;
        if (restoreFocus)
        {
            if (Nav.IsPaneOpen) FocusRow(Shell.Rows.FirstOrDefault(row => row.ClipId == pending.Id) ?? Shell.ScopeRow(editor?.ViewModel.State?.ActiveClipId));
            else editor?.FocusTranscript();
        }
    }

    private bool projectsRail;
    private bool restoreProjectsPane;

    private void FitProjects(double windowWidth)
    {
        var layout = EditorLayout.WorkspaceLayout(windowWidth, Shell.WorkspaceVariant);
        var useRail = !ShowingHome && windowWidth > 0 && layout.ProjectsRail;
        if (projectsRail != useRail)
        {
            projectsRail = useRail;
            if (useRail)
            {
                restoreProjectsPane = Nav.IsPaneOpen;
                Nav.IsPaneOpen = false;
            }
            else Nav.IsPaneOpen = restoreProjectsPane && (!ShowingHome || windowWidth >= 1000);
            ProjectsColumn.Width = useRail ? new(layout.ProjectsWidth) : GridLength.Auto;
            Grid.SetColumnSpan(ExplorerColumn, useRail ? 2 : 1);
            Canvas.SetZIndex(ExplorerColumn, useRail ? 1 : 0);
        }
        RefreshProjectsChrome();
    }

    private void RefreshProjectsChrome()
    {
        var rail = projectsRail || !ShowingHome && Shell.WorkspaceVariant.TimelineInCanvas() && !Nav.IsPaneOpen;
        ProjectsRailToggle.Visibility = rail ? Visibility.Visible : Visibility.Collapsed;
        ProjectsRailShortcuts.Visibility = rail && !Nav.IsPaneOpen ? Visibility.Visible : Visibility.Collapsed;
        ProjectsFooter.Visibility = !ShowingHome && Nav.IsPaneOpen ? Visibility.Visible : Visibility.Collapsed;
        // New stays in the rail's overlay too (R10); the band clears the rail toggle beside it.
        ProjectsTitleBand.Visibility = Nav.IsPaneOpen ? Visibility.Visible : Visibility.Collapsed;
        ProjectsTitleBand.Padding = new Thickness(rail ? 52 : 16, 8, 8, 4);
        if (!Nav.IsPaneOpen)
        {
            ClipStyleHost.Visibility = Visibility.Collapsed;
            ClaudeModeHost.Visibility = Visibility.Collapsed;
        }
    }

    private void ToggleExplorer()
    {
        var restore = FocusInPane();
        Nav.IsPaneOpen = !Nav.IsPaneOpen;
        if (!Nav.IsPaneOpen && restore) editor?.FocusTranscript();
        if (Nav.IsPaneOpen) FocusRow(Shell.Home);
    }

    private void CloseShellTab()
    {
        if (!ShowingHome && editor?.CorrectionOpen == true) return;
        if (!ShowingHome && editor is { } page && page.Tabs.CloseActive()) return;
        _ = RequestCloseAsync(ShellPath.CloseShortcut);
    }

    private void CycleShellTab(int direction)
    {
        if (!ShowingHome && editor is { CorrectionOpen: false } page) ShowScope(page.Tabs.Model.Adjacent(direction), keepSelection: true);
    }

    private IReadOnlyList<ShellCommand> CurrentShellCommands()
    {
        var commands = new List<ShellCommand>
        {
            new("open", "Open video or project…", "Ctrl+O", () => !App.Restart.IsPreparing && home.ViewModel.CanChooseStartFile, () => _ = ChooseAsync(false)),
            new("home", "Go to Home", "Ctrl+1", () => !App.Restart.IsPreparing, () => ShowHome(ShellPath.HomeShortcut)),
            new("explorer", "Toggle Explorer", "Ctrl+B", () => true, ToggleExplorer),
            new("settings", "Open Settings", "Ctrl+,", () => !App.Restart.IsPreparing, App.OpenSettings)
        };
        commands.AddRange(Shell.LayoutCommands(SelectWorkspaceLayout));
        commands.Add(new("help", "Keyboard shortcuts", "F1", () => true, () => _ = ShowKeyboardHelpAsync()));
        commands.Add(new("close", !ShowingHome && editor?.ViewModel.State?.ActiveClipId is not null ? "Close clip tab" : "Close project window", "Ctrl+W",
            () => !App.Restart.IsPreparing && editor?.CorrectionOpen != true, CloseShellTab, "Finish the current correction first."));
        if (ShowingHome) commands.Add(new("scope.full", "Open Full take", "Ctrl+2", () => editor is not null && !App.Restart.IsPreparing,
            () => ShowScope(null, via: ShellPath.EditorShortcut), "Open a project first."));
        if (!ShowingHome && editor is { } page) commands.AddRange(page.ShellCommands());
        return commands;
    }

    private void InitializeWorkspaceLayoutMenu()
    {
        foreach (var command in Shell.LayoutCommands(SelectWorkspaceLayout))
        {
            var item = new RadioMenuFlyoutItem { Text = command.Title, GroupName = "WorkspaceLayout", Tag = command };
            item.Click += (_, _) => { command.TryExecute(); SyncWorkspaceLayout(); };
            LayoutMenu.Items.Add(item);
        }
        SyncWorkspaceLayout();
    }

    private void SelectWorkspaceLayout(WorkspaceVariant variant)
    {
        if (Shell.WorkspaceVariant != variant) _ = SaveWorkspaceLayoutAsync(variant);
    }

    private static async Task SaveWorkspaceLayoutAsync(WorkspaceVariant variant)
    {
        try { await App.Services.SetAsync(WorkspaceLayouts.SettingKey, variant.SettingValue()); }
        catch (Exception exception) { App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "settings", exception.GetType().Name); }
    }

    private void SyncWorkspaceLayout()
    {
        var variant = WorkspaceLayouts.Read(App.Services.Settings);
        var changed = Shell.WorkspaceVariant != variant;
        Shell.SetWorkspaceVariant(variant);
        foreach (var item in LayoutMenu.Items.OfType<RadioMenuFlyoutItem>())
            item.IsChecked = item.Tag is ShellCommand command && command.IsChecked;
        if (!changed) return;
        FitProjects(Root.ActualWidth);
        editor?.ApplyWorkspaceLayout(variant);
        if (Palette.Visibility == Visibility.Visible) Palette.UpdateCommands(CurrentShellCommands());
    }

    private void WorkspaceLayoutChanged(object? sender, EventArgs args) => SyncWorkspaceLayout();

    private void OpenCommandPalette()
    {
        if (Palette.Visibility == Visibility.Visible || App.Restart.IsPreparing || textFocus.OwnsComposition || FocusInDialog()) return;
        if (!ShowingHome && editor?.CorrectionOpen == true) return;
        Control? target = null;
        for (var element = FocusManager.GetFocusedElement(Root.XamlRoot) as DependencyObject; element is not null; element = VisualTreeHelper.GetParent(element))
            if (element is Control control) { target = control; break; }
        paletteReturnFocus = target is null ? null : new(target);
        WorkspaceGate.IsEnabled = false;
        AppTitleBar.IsEnabled = false;
        StatusGate.IsEnabled = false;
        if (Workspace.ActualHeight > 0) Palette.MaxHeight = Math.Max(120, Workspace.ActualHeight - 32);
        Palette.Open(CurrentShellCommands());
    }

    private void CloseCommandPalette(bool restoreFocus)
    {
        Palette.Visibility = Visibility.Collapsed;
        WorkspaceGate.IsEnabled = true;
        AppTitleBar.IsEnabled = true;
        StatusGate.IsEnabled = true;
        var previous = paletteReturnFocus;
        paletteReturnFocus = null;
        if (!restoreFocus) return;
        if (previous?.TryGetTarget(out var target) == true && target.IsLoaded && target.IsEnabled
            && target.Visibility == Visibility.Visible && target.XamlRoot == Root.XamlRoot && target.Focus(FocusState.Keyboard)) return;
        if (!ShowingHome && editor is { } page) page.FocusTranscript();
        else CommandLauncher.Focus(FocusState.Keyboard);
    }

    private void UpdateShellChrome()
    {
        var page = ShowingHome ? null : editor;
        Title = page is null ? "VoxClip" : $"{page.ViewModel.Title} — VoxClip";
        if (!ReferenceEquals(AppTitleBar.Content, page?.Tabs)) AppTitleBar.Content = page?.Tabs;
        page?.UpdateShellChrome();
        RefreshShellStatus();
        Palette.UpdateCommands(CurrentShellCommands());
    }

    internal void RefreshShellChrome() => UpdateShellChrome();
    private bool FocusInDialog()
    {
        for (var element = FocusManager.GetFocusedElement(Root.XamlRoot) as DependencyObject; element is not null; element = VisualTreeHelper.GetParent(element))
            if (element is ContentDialog) return true;
        return false;
    }
    private void RefreshShellStatus() => ShellStatus.Text = WindowNotice.IsOpen && !string.IsNullOrEmpty(WindowNotice.Message) ? WindowNotice.Message
        : !ShowingHome && editor is { } page ? page.ShellStatus
        : editor is null ? "Open a video to start." : "Home · Project remains open";
}
