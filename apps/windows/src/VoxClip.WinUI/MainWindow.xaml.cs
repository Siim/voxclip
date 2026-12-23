using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Media;
using VoxClip.App.Pages;
using VoxClip.App.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using System.Runtime.InteropServices;
using Windows.Storage.Pickers;
using Windows.ApplicationModel.DataTransfer;
using Windows.System;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Media.Pipeline;
namespace VoxClip.App;

/// <summary>Native title bar, Explorer, document tabs and full-window status routing.</summary>
public sealed partial class MainWindow : Window, IUpdateRestartWindow
{
    internal string? ProjectPath => editor?.ProjectPath;
    internal string VoiceEnrollmentLanguage => editor?.ViewModel?.Project.Transcript?.Language
        ?? home.ViewModel.RecentProjects.Select(project => project.TranscriptLanguage).FirstOrDefault(language => language is not null) ?? "en";
    /// <summary>The editor's open project as own-voice training audio (voice-lab.md §6.5 a), or null when this window has none.</summary>
    internal VoiceTrainingProject? VoiceTrainingProject => editor is { ViewModel: { } model } page ? new(model.Title, model.Project, page.MediaPath) : null;
    internal string CurrentScreen => ContentFrame.Content is EditorPage ? "editor" : ContentFrame.Content is HomePage ? "home" : "none";
    /// <summary>Sidebar rows for this window.</summary>
    internal ShellViewModel Shell { get; } = new();
    private readonly HomePage home = new();
    private readonly CancellationTokenSource lifetime = new();
    private readonly WindowEffects effects;
    private readonly ShellTextFocus textFocus;
    private readonly SemaphoreSlim navigation = new(1, 1);
    private CancellationTokenSource? startImportCancellation;
    private bool closingApproved;
    private bool closingInProgress;
    private bool restartPrepared;
    private EditorPage? editor;
    private bool syncingSelection;
    private DateTimeOffset? shellModifiedAt;
    private string? dropName;
    private readonly Microsoft.UI.Dispatching.DispatcherQueueTimer takeRefresh;
    private CancellationTokenSource takeLoads = new();
    private (string Path, string? Frame, CaptionCard? Card, bool Unreadable, bool Demo, bool Missing, bool AudioOnly)? take;
    private Dictionary<string, (string? Frame, CaptionCard? Card)> clipTiles = [];
#if DEBUG
    internal EditorPage? DebugEditor => editor;
    internal bool DebugNavigationPaneOpen { get => Nav.IsPaneOpen; set => Nav.IsPaneOpen = value; }
    internal bool DebugHoldNavigation() => navigation.Wait(0);
    internal void DebugReleaseNavigation() => navigation.Release();
    internal SidebarRow? DebugSelectedRow => Nav.SelectedItem as SidebarRow;
    /// <summary>Select a row as a click does: the NavigationView raises the same SelectionChanged.</summary>
    internal void DebugSelect(SidebarRow row) => Nav.SelectedItem = row;
    internal Task DebugInvokeAsync(SidebarRow row) => InvokeRowAsync(row);
    internal Task DebugRequestCloseAsync() => RequestCloseAsync(ShellPath.CloseWindow);
    internal FrameworkElement? DebugContainer(SidebarRow row) => WorkspaceRowContainer(row);
    internal bool DebugCalloutTipOpen => CalloutTip.IsOpen;
    internal Exception? DebugOpenError { get; private set; }
#endif
    private Button? updateRestart;
    /// <summary>Construct the shell on the DispatcherQueue thread; architecture §7.2.</summary>
    public MainWindow()
    {
        InitializeComponent();
        Activated += (_, args) =>
        {
            if (args.WindowActivationState == WindowActivationState.Deactivated)
            {
                EndGroupDrag(null, DataPackageOperation.None);
                return;
            }
            home.RecheckFailedRecents();
            RefreshProjectGroupCalendar();
            editor?.RefreshRecordingMedia();
            editor?.RefreshChatAvailability();
            if (editor is not null) RefreshClipStyle();
            if (ContentFrame.Content is HomePage) home.RefreshCachedConnector(activated: true);
        };
        if (Content is not FrameworkElement || Root is null || ContentFrame is null || AppTitleBar is null)
            throw new InvalidOperationException("MainWindow XAML root did not load. Check the app PRI and compiled XAML.");
        textFocus = new(Root);
        effects = new WindowEffects(AppWindow.Id, DispatcherQueue);
        Title = "VoxClip";
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        var scale = GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;
        var (width, height) = (1280, 800);
#if DEBUG
        // Captures launch at their size: the shared VM's compositor stops presenting a window after an external resize.
        var requested = Program.Arguments.FirstOrDefault(argument => argument.StartsWith("--window-size=", StringComparison.Ordinal))?["--window-size=".Length..].Split('x');
        if (requested is [var w, var h] && int.TryParse(w, out var requestedWidth) && int.TryParse(h, out var requestedHeight)) (width, height) = (requestedWidth, requestedHeight);
#endif
        AppWindow.Resize(new Windows.Graphics.SizeInt32((int)(width * scale), (int)(height * scale)));
        if (AppWindow.Presenter is Microsoft.UI.Windowing.OverlappedPresenter presenter) { presenter.PreferredMinimumWidth = (int)(760 * scale); presenter.PreferredMinimumHeight = (int)(600 * scale); }
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "VoxClip.ico"));
        App.Services.ApplyTheme(Root);
        App.Services.SettingsChanged += SettingsChanged;
        App.Services.WorkspaceLayoutChanged += WorkspaceLayoutChanged;
        InitializeWorkspaceLayoutMenu();
        App.Services.BusyChanged += BusyChanged;
        Root.KeyboardAccelerators.Add(Accelerator(VirtualKey.O, VirtualKeyModifiers.Control, async () => await ChooseAsync(false)));
        Root.KeyboardAccelerators.Add(Accelerator(VirtualKey.N, VirtualKeyModifiers.Control, () => App.NewWindow()));
        Root.KeyboardAccelerators.Add(Accelerator((VirtualKey)188, VirtualKeyModifiers.Control, App.OpenSettings));
        Root.KeyboardAccelerators.Add(Accelerator(VirtualKey.Left, VirtualKeyModifiers.Menu, () => ShowHome(ShellPath.Back)));
        Root.KeyboardAccelerators.Add(Accelerator(VirtualKey.Number1, VirtualKeyModifiers.Control, () => ShowHome(ShellPath.HomeShortcut)));
        Root.KeyboardAccelerators.Add(Accelerator(VirtualKey.Number2, VirtualKeyModifiers.Control, () => ShowScope(null, via: ShellPath.EditorShortcut)));
        Root.KeyboardAccelerators.Add(Accelerator((VirtualKey)191, VirtualKeyModifiers.Control, () => _ = ShowKeyboardHelpAsync()));
        Root.KeyboardAccelerators.Add(Accelerator(VirtualKey.W, VirtualKeyModifiers.Control, CloseShellTab));
        Root.KeyboardAccelerators.Add(Accelerator(VirtualKey.K, VirtualKeyModifiers.Control, OpenCommandPalette));
        Root.KeyboardAccelerators.Add(Accelerator(VirtualKey.B, VirtualKeyModifiers.Control, ToggleExplorer));
        Root.KeyboardAccelerators.Add(Accelerator(VirtualKey.J, VirtualKeyModifiers.Control, () => { if (!ShowingHome) editor?.ToggleShellTimeline(); }));
        Root.KeyboardAccelerators.Add(Accelerator(VirtualKey.C, VirtualKeyModifiers.Control | VirtualKeyModifiers.Menu, () => { if (!ShowingHome) editor?.ToggleShellCuts(); }));
        Root.KeyboardAccelerators.Add(Accelerator(VirtualKey.K, VirtualKeyModifiers.Control | VirtualKeyModifiers.Menu, () => { if (!ShowingHome) editor?.MakeClipFromPane(); }));
        Root.KeyboardAccelerators.Add(Accelerator(VirtualKey.Tab, VirtualKeyModifiers.Control, () => CycleShellTab(1)));
        Root.KeyboardAccelerators.Add(Accelerator(VirtualKey.Tab, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, () => CycleShellTab(-1)));
        Palette.Dismissed += (_, _) => CloseCommandPalette(true);
        Palette.CommandInvoking += (_, _) => CloseCommandPalette(true);
        RenameTitle.TextCompositionStarted += (_, _) => renameInput.CompositionStarted();
        RenameTitle.TextCompositionEnded += (_, _) => { renameInput.CompositionEnded(); renameCompositionJustEnded = true; };
        RenameTitle.KeyUp += (_, _) => renameCompositionJustEnded = false;
        AppWindow.Closing += (appWindow, args) =>
        {
            if (App.Restart.IsPreparing) { args.Cancel = true; return; }
            if (closingApproved || editor is null) return;
            args.Cancel = true;
            _ = RequestCloseAsync(ShellPath.CloseWindow);
        };
        Closed += WindowClosed;
        Closed += (_, _) => textFocus.Dispose();
        Root.SizeChanged += RootSizeChanged;
        Nav.RegisterPropertyChangedCallback(UIElement.VisibilityProperty, (_, _) =>
        {
            RefreshProjectsChrome();
            if (Nav.IsPaneOpen) RefreshClipStyle();
        });
        // F6 is the window's, wherever focus is; a page that handles the key first doesn't stop the cycle.
        Root.AddHandler(UIElement.KeyDownEvent, new KeyEventHandler(RegionKeyDown), true);
        // The editor's accelerators are scoped to its page, so the ones design §11.1 keeps working from the sidebar pane are
        // window accelerators that hand the key to the attached editor.
        foreach (var gesture in ShortcutPolicy.PaneGestures.Concat(ShortcutPolicy.RecordingGestures)) Root.KeyboardAccelerators.Add(PaneAccelerator(gesture));
        takeRefresh = DispatcherQueue.CreateTimer();
        takeRefresh.IsRepeating = false;
        takeRefresh.Interval = TimeSpan.FromMilliseconds(500);
        takeRefresh.Tick += (_, _) => _ = RefreshTakeAsync();
        TranscriptionActivity.Changed += TranscriptionChanged;
        home.Attach(this);
        home.ViewModel.RecentProjects.CollectionChanged += (_, _) => UpdateShell();
        ShowContent(home);
        StartProjectGroupCalendar();
        _ = CheckUpdatesAsync();
    }

    private void SettingsChanged(object? sender, EventArgs args)
    {
        App.Services.ApplyTheme(Root);
        SyncProjectGroups();
        SyncSelection();
        if (editor is not null) takeRefresh.Start();
    }
    private void TranscriptionChanged(object? sender, EventArgs args) => ApplyTake();
    /// <summary>Close the window through the leave boundary (design §2): a refused save keeps the project open and, from
    /// Home, brings its editor back.</summary>
    private async Task RequestCloseAsync(ShellPath via)
    {
        if (closingInProgress || App.Restart.IsPreparing) return;
        closingInProgress = true;
        try
        {
            await navigation.WaitAsync();
            try
            {
                if (App.Restart.IsPreparing) return;
                var open = editor;
                var leave = await ShellNavigation.LeaveAsync(ShellNavigation.Route(via, false, open is not null), ShowingHome, () => open!.TrySaveBeforeLeavingAsync());
                if (leave == LeaveResult.Proceed)
                {
                    closingApproved = true;
                    Close();
                }
                else if (leave == LeaveResult.ShowEditor) ShowRefusedLeave(open!);
            }
            finally { navigation.Release(); }
        }
        catch (Exception exception) { editor?.ResumeAfterFailedLeave(); ShowError(exception, "Close project"); }
        finally { closingInProgress = false; }
    }
    bool IUpdateRestartWindow.IsBusyForRestart => editor?.HasBusyWorkToLeave == true || App.Services.IsBusy;
    async Task<RestartPreparation> IUpdateRestartWindow.PrepareForRestartAsync()
    {
        if (!navigation.Wait(0)) return RestartPreparation.TransitionActive;
        try
        {
            if (closingInProgress) return RestartPreparation.TransitionActive;
            if (editor is { } current)
            {
                if (current.HasBusyWorkToLeave) return RestartPreparation.Busy;
                // Paid takes in the open Rewrite hold the leave before it starts: nothing was saved, so nothing failed to save.
                if (!await current.TrySaveBeforeLeavingAsync()) return current.LeaveHeldByPaidWork ? RestartPreparation.HeldByPaidWork : RestartPreparation.SaveFailed;
            }
            restartPrepared = true;
            return RestartPreparation.Ready;
        }
        finally { if (!restartPrepared) navigation.Release(); }
    }
    void IUpdateRestartWindow.ResumeAfterRestart()
    {
        if (!restartPrepared) return;
        restartPrepared = false;
        try { editor?.ResumeAfterFailedLeave(); }
        finally { navigation.Release(); }
    }
    private void BusyChanged(object? sender, EventArgs args)
    {
        if (Palette.Visibility == Visibility.Visible) Palette.UpdateCommands(CurrentShellCommands());
        RefreshShellStatus();
        if (updateRestart is null) return;
        updateRestart.IsEnabled = !App.Services.IsBusy;
        ToolTipService.SetToolTip(updateRestart, App.Services.IsBusy ? "Finish the current task first." : "Restart to update VoxClip.");
    }
    /// <summary>A pane gesture ("Ctrl+Shift+K") as a window accelerator that runs the attached editor's shortcut while focus is
    /// on a sidebar row and the editor is showing. Elsewhere it does nothing, so the editor's own scoped accelerator or a
    /// text field takes the key; on Home nothing acts on the hidden editor.</summary>
    private KeyboardAccelerator PaneAccelerator(string gesture)
    {
        var parts = gesture.Split('+');
        var accelerator = new KeyboardAccelerator
        {
            Key = Enum.Parse<VirtualKey>(parts[^1]),
            Modifiers = (parts.Contains("Ctrl") ? VirtualKeyModifiers.Control : VirtualKeyModifiers.None) | (parts.Contains("Shift") ? VirtualKeyModifiers.Shift : VirtualKeyModifiers.None) |
                (parts.Contains("Alt") ? VirtualKeyModifiers.Menu : VirtualKeyModifiers.None)
        };
        accelerator.Invoked += (_, args) =>
        {
            if (textFocus.OwnsComposition || FocusInDialog()) return;
            var fromAnywhere = ShortcutPolicy.ChatFromAnywhere(gesture);
            if (editor is { } page && !ShowingHome && (fromAnywhere || FocusInPane() && !InputState.IsTextFocus(FocusManager.GetFocusedElement(Root.XamlRoot)))
                && page.InvokeFromPane(gesture)) args.Handled = true;
        };
        return accelerator;
    }
    /// <summary>[ and ] on the Full take, a clip or a suggestion row step through the kept clips, and focus follows to the new
    /// scope's row.</summary>
    private void ClipListKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (sender is not ListView list || editor is not { IsEnabled: true } page || ShowingHome) return;
        var inFlyout = !ReferenceEquals(list, clipStrip);
        if (inFlyout && args.Key == VirtualKey.F6) { RegionKeyDown(sender, args); return; }
        var focused = FocusManager.GetFocusedElement(Root.XamlRoot) as DependencyObject;
        if (InputState.IsTextFocus(focused) || FocusedRow(list, focused) is not { } row) return;
        if (HandlePartKey(row, args, page.ViewModel, list)) { args.Handled = true; return; }
        if (args.Key is not ((VirtualKey)219 or (VirtualKey)221)) return;
        var modifier = InputState.Down(VirtualKey.Control) || InputState.Down(VirtualKey.Menu) || InputState.Down(VirtualKey.Shift);
        var step = ShortcutPolicy.RowClipStep(args.Key == (VirtualKey)219 ? '[' : ']', row.Kind, modifier);
        if (step == 0) return;
        args.Handled = true;
        page.ViewModel.CycleClip(step);
        if (inFlyout) clipToolsButton?.Flyout?.Hide();
        FocusClipTileOrTools(Shell.ScopeRow(page.ViewModel.State?.ActiveClipId));
    }
    private static SidebarRow? FocusedRow(ListView list, DependencyObject? focused)
    {
        for (var element = focused; element is not null && !ReferenceEquals(element, list); element = VisualTreeHelper.GetParent(element))
            if (element is ListViewItem item && list.ItemFromContainer(item) is SidebarRow row) return row;
        return null;
    }
    internal KeyboardAccelerator Accelerator(VirtualKey key, VirtualKeyModifiers modifiers, Action action)
    {
        var accelerator = new KeyboardAccelerator { Key = key, Modifiers = modifiers };
        accelerator.Invoked += (_, args) =>
        {
            if (textFocus.OwnsComposition || FocusInDialog()) return;
            if (InputState.Down(VirtualKey.Control) && InputState.Down(VirtualKey.Menu) && !modifiers.HasFlag(VirtualKeyModifiers.Menu)) return;
            if (Palette.Visibility == Visibility.Visible)
            {
                args.Handled = true;
                if (key is VirtualKey.K or VirtualKey.W && Palette.MayDismiss) CloseCommandPalette(true);
                return;
            }
            if (modifiers.HasFlag(VirtualKeyModifiers.Menu) && modifiers.HasFlag(VirtualKeyModifiers.Control)
                && InputState.IsTextFocus(FocusManager.GetFocusedElement(Root.XamlRoot))) return;
            action(); args.Handled = true;
        };
        return accelerator;
    }

    internal async Task ChooseAsync(bool projectOnly)
    {
        if (!home.ViewModel.CanChooseStartFile) return;
        try
        {
            var picker = new FileOpenPicker();
            WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
            foreach (var extension in projectOnly ? new[] { ".voxclip" } : new[] { ".mp4", ".mov", ".m4v", ".mkv", ".webm", ".voxclip" }) picker.FileTypeFilter.Add(extension);
            var file = await picker.PickSingleFileAsync();
            if (file is not null) await OpenPathAsync(file.Path, projectOnly ? ShellPath.OpenProject : ShellPath.ImportVideo);
        }
        catch (Exception exception) { ShowError(exception, "Open video"); }
    }

    internal void CancelStartImport() => startImportCancellation?.Cancel();

    /// <summary>Open a video or project in place (design §2): a window that already holds it comes forward instead, and the
    /// open project is saved through the leave boundary first. <paramref name="via"/> names the path for ShellNavigation.</summary>
#if DEBUG
    /// <summary>Launch-smoke diagnostics: each step of opening a project, so a hung open shows where it stopped.</summary>
    private static void OpenStage(string stage) => App.Services.Log.Write(Core.Services.Logging.LogLevel.Info, "startup", "open stage=" + stage);
#endif
    internal async Task OpenPathAsync(string path, ShellPath via, bool demo = false, CancellationToken click = default)
    {
#if DEBUG
        OpenStage("begin");
#endif
#if DEBUG
        DebugOpenError = null;
#endif
        if (App.Restart.IsPreparing || home.ViewModel.IsImporting) return;
        shelfOpens.Cancel(except: path);
        var fullPath = Path.GetFullPath(path);
        if (Path.GetExtension(fullPath).Equals(".lrf", StringComparison.OrdinalIgnoreCase)) return;
        var newImport = !Path.GetExtension(fullPath).Equals(".voxclip", StringComparison.OrdinalIgnoreCase);
        var importClock = newImport && !demo ? new ClaudeModeClock() : null;
        importClock?.Begin(ClaudeModeStage.Ingest);
        var existing = App.Windows.FirstOrDefault(window => string.Equals(window.ProjectPath, fullPath, StringComparison.OrdinalIgnoreCase));
        if (ShellNavigation.Route(via, existing is not null, editor is not null, fullPath) == ShellRoute.ShowHoldingWindow)
        {
            if (!demo)
            {
                try
                {
                    await App.Services.RememberOpenedAsync(fullPath, lifetime.Token);
                    if (existing?.editor is { } held) existing.RecordSummary(held.ViewModel, opened: true);
                    existing!.home.RefreshRecents();
                    if (!ReferenceEquals(existing, this)) home.RefreshRecents();
                }
                catch (Exception exception) { ShowError(exception, "Recent projects"); }
            }
            existing!.Activate();
            existing.ShowOpenProject();
            existing.FollowOpenProject();
            return;
        }
        // Another window may still be opening the file: it comes forward and the file opens once.
        if (await App.Opening.RunAsync(fullPath, this, take => OpenFileAsync(fullPath, via, demo, newImport, importClock, take, click)) is { } opening) opening.Activate();
    }

    /// <summary>Opens a file no window has. Until <paramref name="click"/>'s project is read, a later click cancels it.</summary>
    private async Task OpenFileAsync(string fullPath, ShellPath via, bool demo, bool newImport, ClaudeModeClock? importClock, Action<string> take, CancellationToken click)
    {
        await navigation.WaitAsync();
#if DEBUG
        OpenStage("navigation");
#endif
        if (App.Restart.IsPreparing || click.IsCancellationRequested || string.Equals(ProjectPath, fullPath, StringComparison.OrdinalIgnoreCase)) { navigation.Release(); return; }
        var previous = editor;
        var previousContent = ContentFrame.Content;
        EditorPage? incoming = null;
        var installed = false;
        try
        {
            var leave = await ShellNavigation.LeaveAsync(ShellNavigation.Route(via, false, previous is not null, fullPath), ShowingHome, () => previous!.TrySaveBeforeLeavingAsync());
            if (leave != LeaveResult.Proceed)
            {
                if (leave == LeaveResult.ShowEditor) ShowRefusedLeave(previous!);
                return;
            }
            Core.Domain.Shared.Project project;
            string? mediaPath;
            RecordingImportRow.SavedImport? folderImport = null;
#if DEBUG
            if (demo)
            {
                project = ProjectSerialization.Deserialize(await File.ReadAllTextAsync(fullPath, lifetime.Token));
#if DEBUG
        OpenStage("demo-read");
#endif
                mediaPath = null;
            }
            else
#else
            if (demo) throw new InvalidOperationException("Demo mode is debug-only.");
#endif
            if (Path.GetExtension(fullPath).Equals(".voxclip", StringComparison.OrdinalIgnoreCase))
            {
                using var reading = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token, click);
                // A cancelled open lets go of the window at once, also when its drive has stopped answering.
                var opened = await App.Services.Projects.LoadAsync(fullPath, reading.Token).WaitAsync(reading.Token);
                reading.Token.ThrowIfCancellationRequested();
                project = opened.Project;
                mediaPath = opened.ResolvedMediaPath;
                if (folderImports.TryGetValue(fullPath, out var savedImport))
                {
                    folderImport = savedImport.ForOpen(opened);
                    if (folderImport is null) folderImports.Remove(fullPath);
                }
            }
            else
            {
                using var startImport = ShowingHome && !home.ViewModel.HasStagedCardImport
                    ? CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token) : null;
                var importToken = startImport?.Token ?? lifetime.Token;
                if (startImport is not null)
                {
                    startImportCancellation = startImport;
                    home.SetStartImporting(true);
                }
                try
                {
                    importClock?.Begin(ClaudeModeStage.Probe);
                    var media = await App.Services.Probe.ProbeAsync(fullPath, importToken);
                    importClock?.End(ClaudeModeStage.Probe);
                    var contentKey = await App.Services.Projects.ComputeContentKeyAsync(fullPath, null, importToken);
                    project = ProjectFactory.Create(fullPath, media, contentKey);
                    mediaPath = fullPath;
                    fullPath = ProjectFactory.AvailablePath(Path.ChangeExtension(fullPath, ".voxclip"));
                    take(fullPath);
                    try { await App.Services.Projects.SaveAsync(project, fullPath, importToken); }
                    catch (UnauthorizedAccessException)
                    {
                        fullPath = Path.Combine(App.Services.Data.Autosave, project.Id + ".voxclip");
                        take(fullPath);
                        await App.Services.Projects.SaveAsync(project, fullPath, importToken);
                        WindowNotice.Message = "Saved in VoxClip's folder. Use Save project as… to keep it with the video.";
                        WindowNotice.IsOpen = true;
                    }
                }
                catch (OperationCanceledException) when (startImport?.IsCancellationRequested == true) { return; }
                finally
                {
                    if (startImport is not null)
                    {
                        startImportCancellation = null;
                        home.SetStartImporting(false);
                    }
                }
            }
            if (renaming is not null) FinishInlineRename(false, restoreFocus: false);
            incoming = new EditorPage { ProjectPath = fullPath };
#if DEBUG
        OpenStage("page");
#endif
            ContentFrame.Content = incoming;
            var newVideoImport = !demo && (newImport || folderImport is not null);
            await incoming.OpenAsync(this, project, mediaPath, demo, newVideoImport && project.Transcript is null,
                folderImport is { Preview: { } preview } ? (folderImport.SourceKey, preview) : null, lifetime.Token);
#if DEBUG
        OpenStage("opened");
#endif
            Watch(previous, incoming);
            if (previous is not null) RecordSummary(previous.ViewModel);
            editor = incoming;
            RecordSummary(incoming.ViewModel, opened: true);
            ResetProjectGroupSuggestion(newVideoImport ? project.Id : null);
            installed = true;
            if (folderImport is not null)
            {
                folderImports.Remove(fullPath);
                incoming.ViewModel.RestoreFolderImportRetakeReview(folderImport.Retakes);
            }
            UpdateShell();
            FollowOpenProject();
            _ = RefreshTakeAsync();
            if (previous is not null)
            {
                try { await previous.CloseAsync(); }
                catch (Exception cleanup) { ShowError(cleanup, "Close project"); }
            }
            if (!demo)
            {
                try
                {
                    if (newImport && Path.GetDirectoryName(project.Media.Source.AbsolutePath) is { } sourceFolder)
                        await RecordProjectImportAsync(project, fullPath, sourceFolder, lifetime.Token);
                    else await UpdateProjectImportPathAsync(project.Id, fullPath, lifetime.Token);
                    await App.Services.RememberOpenedAsync(fullPath, lifetime.Token);
                    home.RefreshRecents();
                }
                catch (Exception exception) { ShowError(exception, "Recent projects"); }
                if (newVideoImport)
                {
                    // Keep the cache under its limit after each import, once the new project's editor holds its lease (architecture §8.2).
                    App.Services.CacheUpkeep.Imported();
                    // A newly imported video: Claude mode runs on it once it is transcribed (design §6.7).
                    importClock?.End(ClaudeModeStage.Ingest);
                    incoming.ViewModel.ArmClaudeMode(importClock);
                    if (incoming.ViewModel.HasTranscript) _ = incoming.ViewModel.ClaudeModeContinueAsync();
                    else await incoming.PromptTranscriptionAsync();
                }
            }
        }
        catch (Exception exception)
        {
#if DEBUG
            DebugOpenError = exception;
#endif
            if (!installed)
            {
                try
                {
                    ContentFrame.Content = previousContent;
                    if (incoming is not null) { try { await incoming.CloseAsync(); } catch (Exception cleanup) { App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "project", cleanup.GetType().Name); } }
                }
                finally { previous?.ResumeAfterFailedLeave(); UpdateShell(); }
            }
            ShowError(exception, "Open project");
        }
        finally { navigation.Release(); }
    }

    internal void SetProjectPath(string path)
    {
        if (editor is not { } current) return;
        var previous = current.ProjectPath;
        current.ProjectPath = path;
        if (!current.IsDemo)
        {
            // Groups follow the file this window had; a member that names another copy stays with it.
            var id = current.ViewModel.Project.Id;
            RepairProjectGroups(groups => groups.RepairMembers(member =>
                member.Id == id && (member.Path is null || member.Path.Equals(previous, StringComparison.OrdinalIgnoreCase)) ? path : null));
            MoveProjectImport(current.ViewModel.Project.Id, path);
            RecordSummary(current.ViewModel);
        }
    }
    internal async Task LocateProjectAsync(string path, CancellationToken click = default)
    {
        await OpenPathAsync(path, ShellPath.HomeTileOpen, click: click);
        if (string.Equals(ProjectPath, path, StringComparison.OrdinalIgnoreCase) && editor is not null) await editor.LocateAsync();
    }
    private double? rightColumnWidth;
    /// <summary>The right column width the user chose with the splitter (delta §3.3), from ui.rightColumnWidth and kept to
    /// the column's range, or null while the column follows the window. It holds across projects.</summary>
    internal double? RightColumnWidth(double min, double max) =>
        EditorLayout.StoredRightColumnWidth(rightColumnWidth ?? App.Services.Settings.GetDouble("ui.rightColumnWidth"), min, max);
    /// <summary>The user moved the splitter: the width applies in this window at once and is then stored in
    /// ui.rightColumnWidth. Nothing else writes the key.</summary>
    internal void RememberRightColumnWidth(double width, double min, double max)
    {
        if (EditorLayout.RightColumnWidthToStore(width, min, max) is not { } stored || stored == rightColumnWidth) return;
        rightColumnWidth = stored;
        _ = SaveRightColumnWidthAsync(stored);
    }
    private static async Task SaveRightColumnWidthAsync(double width)
    {
        try { await App.Services.SetAsync("ui.rightColumnWidth", width); }
        catch (Exception exception) { App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "settings", exception.GetType().Name); }
    }
    /// <summary>Showing the viewer where the transcript has no room closes the pane (delta §3.7).</summary>
    internal void CloseNavigationPane()
    {
        var restore = FocusInPane();
        Nav.IsPaneOpen = false;
        if (restore) editor?.FocusTranscript();
    }
    /// <summary>Show Home without leaving the project: playback pauses and the editor page stays alive (ADR-R29).</summary>
    internal void ShowHome(ShellPath via)
    {
        if (ShellNavigation.Route(via, false, editor is not null) != ShellRoute.ShowHome || App.Restart.IsPreparing || !navigation.Wait(0)) { SyncSelection(); return; }
        try
        {
            editor?.PausePlayback();
            ShowContent(home);
        }
        finally { navigation.Release(); }
    }
    /// <summary>Show the editor scoped to Full take (null) or one clip; a scope change is the existing setActiveClip step.
    /// Choosing a row keeps focus on the row; Ctrl+2 from Home's content moves focus into the transcript (design C15).</summary>
    internal void ShowScope(string? clipId, bool keepSelection = false, ShellPath via = ShellPath.ScopeRow)
    {
        if (ShellNavigation.Route(via, false, editor is not null) != ShellRoute.ShowEditor || editor is not { } current || App.Restart.IsPreparing || !navigation.Wait(0)) { SyncSelection(); return; }
        var fromHome = !ReferenceEquals(ContentFrame.Content, current);
        var fromPane = FocusInPane();
        try
        {
            if (fromHome) ShowContent(current);
            current.SelectScope(clipId, keepSelection);
        }
        finally { navigation.Release(); }
        SyncSelection();
        if (fromHome && !fromPane) current.FocusTranscript();
    }
    private bool FocusInPane() => FocusManager.GetFocusedElement(Root.XamlRoot) is DependencyObject focused
        && InputState.DescendsFrom(focused, ExplorerColumn);
    /// <summary>A refused leave keeps the project open and editable. From Home its editor comes back, so the explanation it
    /// shows is seen and heard (design §2).</summary>
    private void ShowRefusedLeave(EditorPage open)
    {
        ShowContent(open);
        open.FocusTranscript();
        open.AnnounceNotice();
    }
    /// <summary>A clip just made, or the one that already covers the words, is selected and scrolled into view (design §6.2).</summary>
    internal void RevealClip(string clipId)
    {
        ShowScope(clipId, keepSelection: true);
        if (Shell.ScopeRow(clipId) is { ClipId: not null } row) clipStrip?.ScrollIntoView(row);
    }
    /// <summary>Opening the project a window already holds returns to its editor at the current scope; Home keeps it open.</summary>
    private void ShowOpenProject()
    {
        if (editor is not { } current || App.Restart.IsPreparing || !navigation.Wait(0)) return;
        try
        {
            if (ReferenceEquals(ContentFrame.Content, current)) return;
            ShowContent(current);
            current.FocusTranscript();
        }
        finally { navigation.Release(); }
    }
    private void ShowContent(Page page)
    {
        if (RenameEditor.Visibility == Visibility.Visible) FinishInlineRename(false, restoreFocus: false);
        if (page is HomePage) home.Refresh(activated: true);
        ContentFrame.Content = page;
        UpdateShell();
    }
    private bool ShowingHome => editor is null || ContentFrame.Content is HomePage;
    private void UpdateShell()
    {
        Shell.Finding = editor?.FindClips.Running;
        Shell.Callout = editor?.FindClips.Callout;
        Shell.NoneFound = editor?.FindClips.NoneFound;
        home.ViewModel.HasOpenProject = editor is not null;
        TryProjectGroupSuggestion();
        // Recent lists files; each group lists its own projects, including any also in Recent.
        SyncProjectGroups();
        ProjectsRailCurrent.DataContext = home.ViewModel.RecentProjects.FirstOrDefault(recent => recent.Path.Equals(ProjectPath, StringComparison.OrdinalIgnoreCase));
        FitProjects(Root.ActualWidth);
        if (Shell.Callout is null || ShowingHome) CalloutTip.IsOpen = false;
        SyncSelection();
        UpdateShellChrome();
        RefreshClipStyle();
    }
    /// <summary>Keep the selected row equal to the shown page and the editor's activeClipId, without re-entering selection.</summary>
    private void SyncSelection()
    {
        var target = ShowingHome ? Shell.Home : Shell.ScopeRow(editor!.ViewModel.State?.ActiveClipId);
        // The pane selects the open file, not a copy with the same project ID.
        var pane = ShowingHome ? target : Shell.PaneRow(false, editor?.ViewModel.Project.Id, ProjectPath);
        if (target is null && pane is null) return;
        syncingSelection = true;
        try
        {
            Nav.SelectedItem = pane is not null && Shell.ProjectRows.Contains(pane) ? pane : null;
            if (clipStrip is { } strip) strip.SelectedItem = target is not null && Shell.ClipStripRows.Contains(target) ? target : null;
            foreach (var row in Shell.Rows) row.IsSelected = ReferenceEquals(row, target) || ReferenceEquals(row, pane);
            if (pane is not null && Nav.ContainerFromMenuItem(pane) is ListViewItem item) item.IsSelected = true;
        }
        finally { syncingSelection = false; }
    }
    private void Watch(EditorPage? previous, EditorPage next)
    {
        shellModifiedAt = next.ViewModel.Project.ModifiedAt;
        if (previous?.ViewModel is { } old) { old.Changed -= EditorEdited; old.SelectionChanged -= EditorChanged; old.PropertyChanged -= EditorPropertyChanged; old.ExportStatesChanged -= EditorChanged; old.MakeItChanged -= EditorMakeItChanged; }
        if (previous is not null) { previous.FindClips.Changed -= EditorChanged; previous.FindClips.Found -= SuggestionsFound; previous.FindClips.CalloutShown -= CalloutShown; }
        next.FindClips.Changed += EditorChanged;
        next.FindClips.Found += SuggestionsFound;
        next.FindClips.CalloutShown += CalloutShown;
        next.ViewModel.Changed += EditorEdited;
        next.ViewModel.ExportStatesChanged += EditorChanged;
        next.ViewModel.SelectionChanged += EditorChanged;
        next.ViewModel.PropertyChanged += EditorPropertyChanged;
        next.ViewModel.MakeItChanged += EditorMakeItChanged;
    }
    private void EditorMakeItChanged(object? sender, EventArgs args) => DispatcherQueue.TryEnqueue(UpdateShell);
    private void EditorChanged(object? sender, EventArgs args) => UpdateShell();
    /// <summary>The status bar's "Style: …" item reopens the clip style card (MainWindow.ClipStyle.cs).</summary>
    private void ClipStyleStatusClicked(object sender, RoutedEventArgs args) => ReopenClipStyleCard();
    private async void RetryExportClicked(object sender, RoutedEventArgs args)
    {
        if (editor is not { } current || !ReferenceEquals(ContentFrame.Content, current)) return;
        var clipId = (sender as FrameworkElement)?.Tag as string;
        FocusStayingRow(sender, Shell.ScopeRow(clipId));
        await current.RetryExportAsync(clipId);
    }
    /// <summary>New suggestions appear under Suggested and the first takes focus without being selected (design §6.2).</summary>
    private void SuggestionsFound(object? sender, string clipId) => FocusRow(Shell.Rows.FirstOrDefault(row => row.ClipId == clipId));
    /// <summary>An edit can change the take's first kept words, so the Full take thumbnail follows once edits settle.</summary>
    private void EditorEdited(object? sender, EventArgs args)
    {
        UpdateShell();
        if (editor is { } page && !page.ViewModel.IsScopeChange)
        {
            if (shellModifiedAt != page.ViewModel.Project.ModifiedAt)
            {
                page.Tabs.PinActive();
                shellModifiedAt = page.ViewModel.Project.ModifiedAt;
            }
            takeRefresh.Start();
        }
    }
    /// <summary>The Full take row's thumbnail (design §5.4): the take's poster frame, else its caption card, with its status.
    /// Made off the UI thread when the project opens and again after edits or placeholder settings change.</summary>
    private async Task RefreshTakeAsync()
    {
        takeRefresh.Stop();
        takeLoads.Cancel();
        if (editor is not { } current || ProjectPath is not { } path) { take = null; clipTiles = []; ApplyTake(); return; }
        if (take?.Path != path) { take = null; clipTiles = []; ApplyTake(); }
        var loads = takeLoads = new CancellationTokenSource();
        var project = current.ViewModel.Project;
        var (words, style) = (App.Services.ShowPlaceholderWords, App.Services.Get("captions.defaultStyleId", "vox-highlight"));
        var clips = current.ViewModel.Clips.Select(clip => clip.Id).ToArray();
        CaptionCard? card = null;
        string? frame = null;
        var unreadable = false;
        var tiles = new Dictionary<string, (string? Frame, CaptionCard? Card)>(StringComparer.Ordinal);
        // Cards and frames fail apart: a card that can't be made never stops the poster frames, and the other way round.
        try
        {
            // Clip rows use each clip's own first kept words and frame (design §3.4), centre-cropped to 9:16 by the tile.
            (card, var clipCards) = await Task.Run(() => (App.Services.Cards?.Card(project, null, words, style),
                clips.Select(id => (Id: id, Card: App.Services.Cards?.Card(project, id, words, style))).ToArray()), loads.Token);
            foreach (var (id, clipCard) in clipCards) tiles[id] = (null, clipCard);
        }
        catch (OperationCanceledException) { return; }
        catch (Exception exception)
        {
            App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "project", $"action=Caption card code={exception.GetType().Name}");
        }
        if (current.MediaPath is { } media && project.Media.Source.Video is { } video)
        {
            var source = project.Media.Source;
            try
            {
                var recordings = project.Media.SpokenSources is { Count: > 0 }
                    ? await RecordingRendering.AvailableAsync(project, App.Services.Projects, path, loads.Token) : null;
                Task<string?> Poster(string? id) => recordings is null
                    ? App.Services.Thumbnails.GetAsync(source.ContentKey, media, Thumbnails.Candidates(project, id), video.RotationDegrees, loads.Token)
                    : App.Services.Thumbnails.GetProjectAsync(project, id, recordings, loads.Token);
                frame = await Poster(null);
                foreach (var id in clips)
                    tiles[id] = (await Poster(id),
                        tiles.TryGetValue(id, out var tile) ? tile.Card : null);
            }
            catch (OperationCanceledException) { return; }
            catch (VoxClipException exception)
            {
                // The decoder can't read the video (design §5.4.4 f).
                unreadable = true;
                App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "project", $"action=Poster frame code={exception.WireCode}");
            }
            catch (Exception exception)
            {
                App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "project", $"action=Poster frame code={exception.GetType().Name}");
            }
        }
        if (loads.IsCancellationRequested || !ReferenceEquals(editor, current)) return;
        take = (path, frame, card, unreadable, current.IsDemo, current.MediaPath is null && !current.IsDemo, project.Media.Source.Video is null);
        clipTiles = tiles;
        ApplyTake();
    }
    private void ApplyTake()
    {
        if (take is not { } current || !string.Equals(current.Path, ProjectPath, StringComparison.OrdinalIgnoreCase))
            Shell.TakeMedia = ProjectPath is { } path ? MediaTile.Empty(path) : null;
        else
        {
            var transcription = TranscriptionActivity.Status(current.Path);
            MediaStatus status = current.Demo ? new MediaStatus.Demo() : current.Missing ? new MediaStatus.Missing() : current.Unreadable ? new MediaStatus.Unreadable()
                : transcription is { } running ? running.Status : current.AudioOnly ? new MediaStatus.AudioOnly() : new MediaStatus.None();
            Shell.TakeMedia = new(current.Path, current.Frame, current.Card, status);
        }
        // Clip rows carry no chips: in the editor the InfoBar names a missing or unreadable video (design §5.4.4). A clip has
        // words, so a transcription doesn't change its tile.
        var state = Shell.TakeMedia?.Status ?? new MediaStatus.None();
        Shell.ClipMedia = clipTiles.ToDictionary(pair => pair.Key, pair => new MediaTile($"{ProjectPath}|{pair.Key}", pair.Value.Frame, pair.Value.Card,
            state is MediaStatus.Transcribing ? new MediaStatus.None() : state));
        UpdateShell();
    }
    /// <summary>A suggestion's Keep and Dismiss buttons act without selecting their row.</summary>
    private void RowButtonTapped(object sender, TappedRoutedEventArgs args) => args.Handled = true;
    private void ClipRowPointerEntered(object sender, PointerRoutedEventArgs args)
    {
        if (sender is FrameworkElement { DataContext: SidebarRow row }) row.IsPointerOver = true;
    }
    private void ClipRowPointerExited(object sender, PointerRoutedEventArgs args)
    {
        if (sender is FrameworkElement { DataContext: SidebarRow row }) row.IsPointerOver = false;
    }
    private void MoreClipClicked(object sender, RoutedEventArgs args)
    {
        if (sender is not FrameworkElement button) return;
        DependencyObject? container = button;
        while (container is not null && container is not ListViewItem) container = VisualTreeHelper.GetParent(container);
        if (container is ListViewItem { ContextFlyout: MenuFlyout menu }) menu.ShowAt(button);
    }
    private void RewriteClipClicked(object sender, RoutedEventArgs args)
    {
        if (sender is not FrameworkElement { Tag: string id } || editor is not { } page
            || !Shell.Rows.Any(row => row.ClipId == id && row.CanRewrite) || page.ViewModel.ClipRowRewriteReason(id) is not null) return;
        // A suggestion is kept first, in one undo step with no prompt, then opens exactly as a kept clip does.
        if (!page.ViewModel.KeepForRowAction(id)) return;
        ShowScope(id);
        if (page.ViewModel.State?.ActiveClipId != id) return;
        page.ViewModel.ClearSelection();
        var command = page.ShellCommands().FirstOrDefault(command => command.Id == "job.rewrite");
        if (command is not { IsEnabled: true }) return;
        page.Tabs.PinActive();
        command.TryExecute();
    }
    /// <summary>A row's keys (F2, Delete, Ctrl+Enter) act only while focus is in that row, never from the transcript.</summary>
    private void ScopeRowKeys(object sender, RoutedEventArgs args)
    {
        if (sender is FrameworkElement row)
        {
            DependencyObject? container = row;
            while (container is not null && container is not ListViewItem) container = VisualTreeHelper.GetParent(container);
            foreach (var accelerator in row.KeyboardAccelerators) accelerator.ScopeOwner = container as UIElement ?? row;
            if (container is ListViewItem item && row.ContextFlyout is { } menu)
            {
                row.ContextFlyout = null;
                item.ContextFlyout = menu;
                if (menu is MenuFlyout flyout) { flyout.Opening -= ClipMenuOpening; flyout.Opening += ClipMenuOpening; }
            }
        }
        DispatcherQueue.TryEnqueue(SyncSelection);
    }
    private void KeepClicked(object sender, RoutedEventArgs args) { if (sender is FrameworkElement { Tag: string id }) ClipCommand(id, model => model.Keep(id)); }
    private void DismissClicked(object sender, RoutedEventArgs args) { if (sender is FrameworkElement { Tag: string id }) ClipCommand(id, model => model.Dismiss(id)); }
    private void KeepSuggestionInvoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args) => args.Handled = RowCommand(args, (model, id) => model.Keep(id));
    private void DismissSuggestionInvoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args) => args.Handled = RowCommand(args, (model, id) => model.Dismiss(id));
    private void RemoveClipInvoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args) => args.Handled = RowCommand(args, (model, id) => model.Remove(id));
    private void RemoveClipClicked(object sender, RoutedEventArgs args) { if (sender is FrameworkElement { Tag: string id }) ClipCommand(id, model => model.Remove(id)); }
    /// <summary>Keep all removes its own header, so focus moves to the first clip it kept, as after Keep (design §15).</summary>
    private void KeepAllClicked(object sender, RoutedEventArgs args)
    {
        if (!RowEdits(SidebarKind.SuggestedHeader) || editor?.ViewModel is not { } model) return;
        var first = model.SuggestedClips.FirstOrDefault()?.Id;
        if (model.KeepAll()) FocusRow(Shell.Rows.FirstOrDefault(row => first is not null && row.ClipId == first) ?? Shell.Rows.FirstOrDefault(row => row.Kind == SidebarKind.FullTake));
    }
    /// <summary>✦ on a clip or suggestion row, and its menu's first item: Make it postable (design §6.7). A suggestion is kept by the run,
    /// in the run's one undo step.</summary>
    private void MakeItClipClicked(object sender, RoutedEventArgs args)
    {
        if (sender is not FrameworkElement { Tag: string id } || editor is not { } page || !Shell.Rows.Any(row => row.ClipId == id && row.CanMakeIt)) return;
        page.ViewModel.ClearSelection();
        if (page.MakeItPostable(id)) ShowScope(id);
    }
    /// <summary>A clip row's ⋯ "Ask Claude…" (design §6.8): opens the clip and focuses Agent Chat with it attached.</summary>
    private void AskClaudeClipClicked(object sender, RoutedEventArgs args)
    {
        if (sender is not FrameworkElement { Tag: string id } || editor is not { } page || !Shell.Rows.Any(row => row.ClipId == id && row.CanAskClaude)) return;
        ShowScope(id);
        page.ViewModel.OpenAskClaudeOnClip(id);
    }
    /// <summary>A clip row's "✦ Rewrite as": the strip's tones, the default first; one keeps a suggestion first and rewrites its clip.</summary>
    private void ClipMenuOpening(object? sender, object args)
    {
        if (sender is not MenuFlyout menu || menu.Items.OfType<MenuFlyoutSubItem>().FirstOrDefault() is not { Tag: string id } tones) return;
        foreach (var old in menu.Items.OfType<MenuFlyoutItem>().Where(item => item.Tag is WholeClipIntent or StoryVoiceActions).ToArray()) menu.Items.Remove(old);
        AutomationProperties.SetHelpText(tones, "");
        ToolTipService.SetToolTip(tones, null);
        if (editor is { } page && page.ViewModel.Project.Edits.Clips.Any(clip => clip.Id == id))
        {
            var rowModel = page.ViewModel;
            if (rowModel.StoryVoice(id) is { } story)
                menu.Items.Insert(menu.Items.IndexOf(tones) + 1, new MenuFlyoutItem { Text = story.RewriteReason, IsEnabled = false, Tag = story });
            AddVoice("Revoice Whole Clip, with Lip Sync", WholeClipIntent.Revoice, rowModel.ClipRowRevoiceReason(id));
            AddVoice("Redo Voice and Lip Sync", WholeClipIntent.RedoVoice, rowModel.ClipRowRevoiceReason(id, redo: true));
            if (rowModel.ClipRowRewriteReason(id) is { } rewriteReason)
            {
                tones.Items.Clear();
                tones.IsEnabled = false;
                AutomationProperties.SetHelpText(tones, rewriteReason);
                ToolTipService.SetToolTip(tones, rewriteReason);
                return;
            }
        }
        void AddVoice(string title, WholeClipIntent intent, string? reason)
        {
            if (!RowEdits(id)) reason ??= EditorViewModel.RevoiceNeedsEditableTranscript;
            var action = new MenuFlyoutItem { Text = title, Tag = intent, IsEnabled = reason is null };
            AutomationProperties.SetHelpText(action, reason ?? "");
            ToolTipService.SetToolTip(action, reason);
            action.Click += (_, _) =>
            {
                var redo = intent == WholeClipIntent.RedoVoice;
                if (editor is not { } current || !RowEdits(id) || current.ViewModel.ClipRowRevoiceReason(id, redo) is not null) return;
                ShowScope(id);
                if (current.ViewModel.State?.ActiveClipId == id) current.OpenWholeTakeVoice(redo);
            };
            menu.Items.Insert(menu.Items.IndexOf(tones) + 1, action);
        }
        tones.Items.Clear();
        if (editor is not { ViewModel: var model } activePage || !RowEdits(id)) { tones.IsEnabled = false; return; }
        if (model.UnappliedClipRewrite(id) is { } notice)
        {
            var reason = model.BringBackRewriteReason(notice);
            var bringBack = new MenuFlyoutItem { Text = EditorViewModel.BringBackClipRewriteLabel, IsEnabled = reason is null };
            AutomationProperties.SetHelpText(bringBack, reason ?? "");
            ToolTipService.SetToolTip(bringBack, reason);
            bringBack.Click += (_, _) => { ShowScope(id); activePage.OpenUnappliedRewrite(notice); };
            tones.Items.Add(bringBack);
        }
        if (!model.ShowsToneStrip) { tones.IsEnabled = tones.Items.Count > 0; return; }
        tones.IsEnabled = true;
        foreach (var item in model.RewriteStripItems)
        {
            var entry = new MenuFlyoutItem { Text = item.Label };
            ToolTipService.SetToolTip(entry, item.Detail);
            entry.Click += (_, _) => { if (model.RewriteClipAs(item, id)) ShowScope(id); };
            tones.Items.Add(entry);
        }
    }
    /// <summary>"✦ Make top 3 postable" under Suggested.</summary>
    private void MakeTopPostableClicked(object sender, RoutedEventArgs args)
    {
        if (!RowEdits(SidebarKind.SuggestedHeader) || editor is not { } page) return;
        page.MakeTopPostable();
    }
    private void CancelFindingClicked(object sender, RoutedEventArgs args) { FocusStayingRow(sender); editor?.FindClips.Cancel(); }
    private void CalloutClosed(InfoBar sender, object args) { FocusStayingRow(sender); editor?.FindClips.Dismiss(); }
    /// <summary>Retry runs the search again; Set up AI… and Sign-in help open Settings at the AI page.</summary>
    private async void CalloutActionClicked(object sender, RoutedEventArgs args)
    {
        if (editor is not { } current || Shell.Callout is not { } callout) return;
        CalloutTip.IsOpen = false;
        if (callout.Action == ClipCallouts.Retry) { FocusStayingRow(sender); await current.FindClips.RetryAsync(); }
        else if (callout.Action == ClipCallouts.TranscribeAgain) { current.FindClips.Dismiss(); await current.PromptTranscriptionAsync(); }
        else App.OpenSettings("Providers & Keys");
    }
    private void CalloutTipActionClicked(TeachingTip sender, object args) => CalloutActionClicked(sender, new RoutedEventArgs());

    private async void TranscribeSpotsClicked(object sender, RoutedEventArgs args)
    {
        if (editor is { } current) await current.RetryTranscriptionSpotsAsync();
    }

    private async void TranscribeSpotsLocallyClicked(object sender, RoutedEventArgs args)
    {
        if (editor is { } current) await current.RetryTranscriptionSpotsAsync(choice: TranscriptEngine.Whispercpp);
    }

    private async void TranscribeSpotsWithElevenLabsClicked(object sender, RoutedEventArgs args)
    {
        if (editor is { } current) await current.RetryTranscriptionSpotsAsync(choice: TranscriptEngine.Elevenlabs);
    }

    private async void ContinueFindClicked(object sender, RoutedEventArgs args)
    {
        if (editor is { } current) await current.FindClips.ContinueDespiteThinTranscriptAsync();
    }
    /// <summary>The none-found row's Find clips… opens the flyout at itself.</summary>
    private void FindClipsAgainClicked(object sender, RoutedEventArgs args) { if (RowEdits(SidebarKind.NoneFound)) editor?.ShowFindClips(sender as FrameworkElement); }
    /// <summary>A Find clips callout must be seen (design §13): the pane opens and scrolls to it, and when Find clips was
    /// asked for away from the pane, a tip points at it.</summary>
    private void CalloutShown(object? sender, FrameworkElement? anchor)
    {
        DispatcherQueue.TryEnqueue(Microsoft.UI.Dispatching.DispatcherQueuePriority.Low, () =>
        {
            if (ShowingHome || clipToolsButton is not { IsLoaded: true } button || Shell.Rows.FirstOrDefault(row => row.Kind == SidebarKind.Callout) is not { } row) return;
            CalloutTip.Target = button;
            CalloutTip.Title = row.Title.Length > 0 ? row.Title : row.Detail;
            CalloutTip.ActionButtonContent = row.HasAction ? row.Action : null;
            CalloutTip.IsOpen = true;
        });
    }
    private void CancelTakeTranscriptionClicked(object sender, RoutedEventArgs args) { if (ProjectPath is { } path) { FocusStayingRow(sender); TranscriptionActivity.Cancel(path); } }
    private void CancelRecentTranscriptionClicked(object sender, RoutedEventArgs args)
    {
        if (sender is not FrameworkElement { Tag: string path }) return;
        FocusStayingRow(sender, Shell.ProjectRows.FirstOrDefault(row => row.Recent?.Path == path));
        if (TranscriptionActivity.Status(path) is not null) TranscriptionActivity.Cancel(path);
        else if (editor is not null && string.Equals(path, ProjectPath, StringComparison.OrdinalIgnoreCase))
        {
            if (editor.ViewModel.CancelShelfExport is { } cancel) cancel();
            else editor.ViewModel.Chat?.Stop();
        }
    }
    private async void RenameClipInvoked(KeyboardAccelerator sender, KeyboardAcceleratorInvokedEventArgs args)
    {
        if ((args.Element as FrameworkElement)?.Tag is not string id || !RowEdits(id)) return;
        args.Handled = true;
        await RenameClipAsync(id);
    }
    private async void RenameClipClicked(object sender, RoutedEventArgs args) { if (sender is FrameworkElement { Tag: string id }) await RenameClipAsync(id); }
    private void CopyClipTextClicked(object sender, RoutedEventArgs args)
    {
        if (sender is FrameworkElement { Tag: string id } && editor?.ViewModel.Clips.FirstOrDefault(clip => clip.Id == id) is { } clip) ShareHelpers.Copy(clip.Excerpt);
    }
    /// <summary>Export clip…: a suggestion is kept first, as for Rewrite.</summary>
    private async void ExportClipClicked(object sender, RoutedEventArgs args)
    {
        if (editor is not null && sender is FrameworkElement { Tag: string id } && RowEdits(id) &&
            editor.ViewModel.RecordingRenderReason(id) is null && editor.ViewModel.KeepForRowAction(id)) await editor.ExportClipAsync(id);
    }
    /// <summary>Captions: shows the row's clip and its Captions panel. Changes nothing in the project.</summary>
    private void CaptionsClipClicked(object sender, RoutedEventArgs args)
    {
        if (sender is not FrameworkElement { Tag: string id } || editor is not { } page || !RowEdits(id)) return;
        ShowScope(id);
        page.ShowCaptions();
    }
    /// <summary>Find more clips: the same Find clips job as Ctrl+Shift+K; new clips land in Suggested.</summary>
    private void FindMoreClipsClicked(object sender, RoutedEventArgs args)
    {
        if (sender is FrameworkElement { Tag: string id } && RowEdits(id)
            && editor?.ShellCommands().FirstOrDefault(command => command.Id == "job.find") is { IsEnabled: true } command) command.TryExecute();
    }
    /// <summary>Make it postable's Change on the title row opens the sidebar's inline rename.</summary>
    internal Task RenameClipFromPageAsync(string id) => RenameClipAsync(id);
    private Task RenameClipAsync(string id)
    {
        if (!RowEdits(id) || editor?.ViewModel is not { } model || model.IsReadOnly || model.Busy || model.IsLeaving
            || model.Clips.FirstOrDefault(clip => clip.Id == id) is not { } clip) return Task.CompletedTask;
        renameInput.CompositionEnded();
        renameCompositionJustEnded = false;
        renaming = (model, id, clip.Title);
        RenameTitle.Text = clip.Title;
        RenameProblem.Text = "";
        RenameEditor.Visibility = Visibility.Visible;
        RenameTitle.Focus(FocusState.Keyboard);
        RenameTitle.SelectAll();
        return Task.CompletedTask;
    }
    private void RenameSaveClicked(object sender, RoutedEventArgs args) => FinishInlineRename(true);
    private void RenameCancelClicked(object sender, RoutedEventArgs args) => FinishInlineRename(false);
    private void RenameKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (!renameInput.MaySubmit(renameCompositionJustEnded)) return;
        if (args.Key is not (VirtualKey.Enter or VirtualKey.Escape)) return;
        args.Handled = true;
        FinishInlineRename(args.Key == VirtualKey.Enter);
    }
    /// <summary>Whether a row's commands may act: only rows that edit (<see cref="SidebarRow.Edits"/>). While Home shows, the
    /// project's rows only navigate, so a key or click that still reaches one is ignored and nothing changes in the hidden
    /// editor (design §2).</summary>
    private bool RowEdits(string clipId) => Shell.Rows.Any(row => row.ClipId == clipId && row.Edits);
    private bool RowEdits(SidebarKind kind) => Shell.Rows.Any(row => row.Kind == kind && row.Edits);
    private bool RowCommand(KeyboardAcceleratorInvokedEventArgs args, Func<EditorViewModel, string, bool> command)
    {
        if ((args.Element as FrameworkElement)?.Tag is not string id || !RowEdits(id)) return false;
        ClipCommand(id, model => command(model, id));
        return true;
    }
    /// <summary>Keep focus near a changed clip tile, or on Clips if the strip is empty.</summary>
    private void ClipCommand(string id, Func<EditorViewModel, bool> command)
    {
        if (editor?.ViewModel is not { IsLeaving: false } model || !RowEdits(id)) return;
        var tiles = Shell.ClipStripRows;
        var previousIndex = tiles.ToList().FindIndex(row => row.ClipId == id);
        if (!command(model)) return;
        var next = FocusCycle.ClipStripIndexAfterChange(previousIndex, tiles.Count);
        FocusClipTileOrTools(next < 0 ? null : tiles[next]);
    }
    private void FocusRow(SidebarRow? row)
    {
        if (row is null) return;
        DispatcherQueue.TryEnqueue(() =>
        {
            if (Shell.ClipStripRows.Contains(row) && clipStrip is { } strip) { strip.ScrollIntoView(row); strip.UpdateLayout(); }
            (WorkspaceRowContainer(row) as Control)?.Focus(FocusState.Keyboard);
        });
    }
    /// <summary>A link that its own command hides or removes (Cancel, a callout's Close or Retry, an export's Retry) first
    /// hands focus that is on it to a row that stays, Full take unless given, so focus is not lost with it (design §15).</summary>
    private void FocusStayingRow(object link, SidebarRow? row = null)
    {
        if (link is not DependencyObject owner || FocusManager.GetFocusedElement(Root.XamlRoot) is not Control focused || !InputState.DescendsFrom(focused, owner)
            || (row ?? Shell.Rows.FirstOrDefault(item => item.Kind == SidebarKind.FullTake)) is not { } target) return;
        (WorkspaceRowContainer(target) as Control ?? clipToolsButton)?.Focus(focused.FocusState == FocusState.Keyboard ? FocusState.Keyboard : FocusState.Programmatic);
    }
    private void EditorPropertyChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs args)
    {
        if (args.PropertyName is nameof(EditorViewModel.Busy) or nameof(EditorViewModel.CanExport) or
            nameof(EditorViewModel.RecordingMediaRevision) or nameof(EditorViewModel.AgentChatPublishReason)) UpdateShell();
        else if (args.PropertyName is nameof(EditorViewModel.TimeLabel) or nameof(EditorViewModel.Notice)) RefreshShellStatus();
    }
    private void NavSelectionChanged(object sender, SelectionChangedEventArgs args)
    {
        if (syncingSelection || Nav.SelectedItem is not SidebarRow row) return;
        switch (row.Kind)
        {
            case SidebarKind.Home: ShowHome(ShellPath.SidebarHome); break;
            case SidebarKind.FullTake: ShowScope(null); break;
            case SidebarKind.Clip or SidebarKind.Suggestion: ShowScope(row.ClipId); break;
            case SidebarKind.Outline: SelectOutlineRow(row); break;
            default: SyncSelection(); return;
        }
        shelfOpens.Cancel();
    }
    private async void NavItemInvoked(object sender, ItemClickEventArgs args)
    {
        if (args.ClickedItem is SidebarRow row) await InvokeRowAsync(row);
    }
    /// <summary>Rows that do not select: a Recent project opens in place through OpenPathAsync; actions run on the editor.</summary>
    private async Task InvokeRowAsync(SidebarRow row)
    {
        if (!row.IsEnabled) return;
        if (row.Kind == SidebarKind.Recent && row.Recent is { } recent) await InvokeRecentAsync(recent.Path, ShellPath.RecentRow);
        else if (row.Kind == SidebarKind.ActivityRow && row.Recent is { } activity) await InvokeActivityAsync(activity, row.Key);
        else if (row.Kind == SidebarKind.ActivityHeader) SetShelfExpanded(row.Key, !row.IsExpanded);
        else if (row.Kind == SidebarKind.RecentHeader) SetShelfExpanded(ShelfExpansion.RecentKey, !Shell.RecentExpanded);
        else if (row.Key == ShellViewModel.GroupOfferKey) AcceptProjectGroupOffer();
        else if (row.Key == "action:make") editor?.MakeClipFromPane();
        else if (row.Key == "action:find") editor?.ShowFindClips(clipToolsButton);
    }
    private void PaneToggleRequested(TitleBar sender, object args) => ToggleExplorer();
    private void RootSizeChanged(object sender, SizeChangedEventArgs args)
    {
        FitProjects(args.NewSize.Width);
        if (Workspace.ActualHeight > 0) Palette.MaxHeight = Math.Max(120, Workspace.ActualHeight - 32);
    }
    private void SettingsClicked(object sender, RoutedEventArgs args) => App.OpenSettings();
    private void WindowNoticeClosed(InfoBar sender, object args) => RefreshShellStatus();
    private void CommandPaletteClicked(object sender, RoutedEventArgs args) => OpenCommandPalette();
    private void ExplorerClicked(object sender, RoutedEventArgs args) => ToggleExplorer();

    private void ProjectsHomeClicked(object sender, RoutedEventArgs args) => ShowHome(ShellPath.SidebarHome);

    private async void ProjectsDropTargetClicked(object sender, RoutedEventArgs args) => await ChooseAsync(false);
    private async void ProjectsVideoDragOver(object sender, DragEventArgs args) => await RouteProjectsVideoDropAsync(args, open: false);
    private async void ProjectsVideoDropped(object sender, DragEventArgs args) => await RouteProjectsVideoDropAsync(args, open: true);
    private async Task RouteProjectsVideoDropAsync(DragEventArgs args, bool open)
    {
        args.Handled = true;
        args.AcceptedOperation = DataPackageOperation.None;
        ClearFileDrag();
        if (Palette.Visibility == Visibility.Visible || !args.DataView.Contains(StandardDataFormats.StorageItems) || RejectBusyFileDrop(args)) return;
        var deferral = args.GetDeferral();
        try
        {
            var items = await args.DataView.GetStorageItemsAsync();
            if (items.Count != 1 || items[0] is not Windows.Storage.StorageFile video || RejectBusyFileDrop(args) ||
                ShellNavigation.Route(ShellPath.ProjectsVideoDrop, false, editor is not null, video.Path) == ShellRoute.Unsupported) return;
            args.AcceptedOperation = DataPackageOperation.Copy;
            if (open) await OpenPathAsync(video.Path, ShellPath.ProjectsVideoDrop);
            else args.DragUIOverride.Caption = "Import video in this window";
        }
        catch (Exception exception) { if (open) ShowError(exception, "Import video"); }
        finally { deferral.Complete(); }
    }
    internal void ShowError(Exception exception, string action)
    {
        var message = UiError.Message(exception, action);
        if (message.Length == 0) return;
        WindowNotice.Severity = InfoBarSeverity.Warning;
        WindowNotice.Message = message;
        WindowNotice.IsOpen = true;
        RefreshShellStatus();
    }
    /// <summary>Whole-window drop target: overlay copy from design §7 and §13.</summary>
    private async void FileDragOver(object sender, DragEventArgs args)
    {
        if (Palette.Visibility == Visibility.Visible) { args.AcceptedOperation = DataPackageOperation.None; return; }
        if (!args.DataView.Contains(StandardDataFormats.StorageItems)) return;
        if (RejectBusyFileDrop(args, showDragFeedback: true)) return;
        args.AcceptedOperation = DataPackageOperation.Copy;
        args.DragUIOverride.Caption = editor is null ? "Import video in this window" : "Open in this window after saving";
        if (ContentFrame.Content is HomePage && home.ViewModel.ShowsStartScreen)
        {
            DropOverlay.Visibility = Visibility.Collapsed;
            home.SetStartDragOver(true);
            return;
        }
        DropOverlay.Visibility = Visibility.Visible;
        if (dropName is not null) return;
        dropName = "";
        var deferral = args.GetDeferral();
        try { dropName = (await args.DataView.GetStorageItemsAsync()).FirstOrDefault()?.Name ?? ""; }
        catch (Exception) { dropName = ""; }
        finally { deferral.Complete(); }
        DropDetail.Text = editor is not null ? $"{editor.ViewModel.Title} is saved first."
            : Path.GetExtension(dropName).Equals(".voxclip", StringComparison.OrdinalIgnoreCase) ? dropName
            : $"{dropName} · VoxClip makes a new project next to the video";
    }
    private void ClearFileDrag()
    {
        home.SetStartDragOver(false);
        DropOverlay.Visibility = Visibility.Collapsed;
        dropName = null;
    }
    private void FileDragLeave(object sender, DragEventArgs args) => ClearFileDrag();
    private bool RejectBusyFileDrop(DragEventArgs args, bool showDragFeedback = false)
    {
        if (!home.ViewModel.IsImporting && !importingRecordingFolder) return false;
        args.AcceptedOperation = DataPackageOperation.None;
        DropOverlay.Visibility = Visibility.Collapsed;
        if (showDragFeedback && home.ViewModel.IsImporting) home.SetStartDragOver(true);
        return true;
    }
    private async void FileDropped(object sender, DragEventArgs args)
    {
        ClearFileDrag();
        if (Palette.Visibility == Visibility.Visible) return;
        if (!args.DataView.Contains(StandardDataFormats.StorageItems) || RejectBusyFileDrop(args)) return;
        try
        {
            var deferral = args.GetDeferral();
            try
            {
                var items = await args.DataView.GetStorageItemsAsync();
                if (!RejectBusyFileDrop(args) && items.FirstOrDefault() is { } file) await OpenDroppedAsync(file.Path);
            }
            finally { deferral.Complete(); }
        }
        catch (Exception exception) { ShowError(exception, "Import video"); }
    }
    /// <summary>A dropped file replaces the open project through OpenPathAsync, which saves it first; design §7.</summary>
    internal async Task OpenDroppedAsync(string path)
    {
        if (Directory.Exists(path)) { await ImportRecordingFolderAsync(path); return; }
        if (ShellNavigation.Route(ShellPath.Drop, false, editor is not null, path) == ShellRoute.Unsupported)
        {
            WindowNotice.Severity = InfoBarSeverity.Informational;
            WindowNotice.Message = ShellNavigation.UnsupportedDrop(path) ?? "";
            WindowNotice.IsOpen = true;
            return;
        }
        await OpenPathAsync(path, ShellPath.Drop);
    }
    /// <summary>F6 and Shift+F6 move between regions in design §16 order: the sidebar, then the editor's command row,
    /// transcript, viewer, Captions and timeline, or Home's content. Focus outside every region counts as the sidebar, so
    /// F6 from the pane lands on the command row. A region that can't take focus, such as a closed pane, is skipped.</summary>
    private void RegionKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (Palette.Visibility == Visibility.Visible) return;
        if (args.Key != VirtualKey.F6 || textFocus.OwnsComposition || FocusInDialog() || InputState.Down(VirtualKey.Control) || InputState.Down(VirtualKey.Menu)) return;
        var regions = new List<(FrameworkElement[] Areas, Func<Control?> Target)>
            { ([ExplorerColumn, AppTitleBar], ProjectsFocusTarget) };
        if (ContentFrame.Content is EditorPage page) regions.AddRange(page.FocusRegions());
        else if (ContentFrame.Content is HomePage shown) regions.Add(([shown], () => FocusManager.FindFirstFocusableElement(shown) as Control));
        regions.Add(([ShellStatusBar], () => FocusManager.FindFirstFocusableElement(ShellStatusBar) as Control));
        var focused = sender is ListView && ContentFrame.Content is EditorPage clipPage
            ? clipPage.ClipStripRegion : FocusManager.GetFocusedElement(Root.XamlRoot) as DependencyObject;
        var current = Math.Max(0, regions.FindIndex(region => region.Areas.Any(area => InputState.DescendsFrom(focused, area))));
        if (sender is ListView) clipToolsButton?.Flyout?.Hide();
        foreach (var index in FocusCycle.NextIndices(current, regions.Count, InputState.Down(VirtualKey.Shift)))
            if (regions[index].Target() is { IsEnabled: true, Visibility: Visibility.Visible } target && target.Focus(FocusState.Keyboard)) break;
        args.Handled = true;
    }
    internal Task ShowKeyboardHelpAsync()
    {
        OpenCommandPalette();
        if (Palette.Visibility == Visibility.Visible) Palette.ShowKeyboardHelp(KeyboardHelp.Text(
            App.Services.Settings.GetBool("voiceLab.enabled") == true, App.Services.Settings.GetBool("voiceLab.betaNoticeAccepted") == true));
        return Task.CompletedTask;
    }
#if DEBUG
    internal string DebugNotice => WindowNotice.IsOpen ? WindowNotice.Message : "";
#endif
    internal async Task ShowOnboardingAsync()
    {
        if (!Root.IsLoaded || Root.XamlRoot is null)
        {
            var loaded = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            void Ready(object sender, RoutedEventArgs args) => loaded.TrySetResult();
            Root.Loaded += Ready;
            try
            {
                if (Root.IsLoaded && Root.XamlRoot is not null) loaded.TrySetResult();
                await loaded.Task.WaitAsync(lifetime.Token);
            }
            finally { Root.Loaded -= Ready; }
        }
        await new OnboardingDialog(this) { XamlRoot = Root.XamlRoot }.ShowAsync();
    }
    internal async Task CheckUpdatesAsync(bool manual = false)
    {
        try
        {
            if (!manual) await Task.Delay(TimeSpan.FromSeconds(10), lifetime.Token);
            var update = await App.Services.Updates.CheckAsync(manual, lifetime.Token);
            if (update is null) { if (manual) { WindowNotice.ActionButton = null; WindowNotice.Severity = InfoBarSeverity.Informational; WindowNotice.Message = App.Services.Updates is VelopackUpdates { IsInstalled: false } ? "Development builds do not self-update." : $"VoxClip {AppServices.Version} is the latest version."; WindowNotice.IsOpen = true; } return; }
            await App.Services.Updates.DownloadAsync(update, null, lifetime.Token);
            WindowNotice.Message = $"VoxClip {update.Version} is ready. Restart to update.";
            var restart = new Button { Content = "Restart now", IsEnabled = !App.Services.IsBusy };
            updateRestart = restart;
            BusyChanged(this, EventArgs.Empty);
            restart.Click += async (_, _) =>
            {
                RestartResult result;
                try
                {
                    result = await App.Restart.RunAsync(new UpdateRestartSettings(),
                        ct => App.Services.Updates.ApplyAsync(update, ct), lifetime.Token);
                }
                catch (Exception exception) { ShowError(exception, "Update"); return; }
                if (result is RestartResult.Dispatched or RestartResult.Cancelled) return;
                WindowNotice.Severity = result is RestartResult.SaveFailed or RestartResult.SettingsFailed or RestartResult.UpdateFailed
                    ? InfoBarSeverity.Error : InfoBarSeverity.Warning;
                WindowNotice.Message = result switch
                {
                    RestartResult.Busy => "Finish or cancel transcription, clip search or export before restarting. Your edits are still here.",
                    RestartResult.TransitionActive => "Finish opening or closing the project, then try restarting. Your edits are still here.",
                    RestartResult.SaveFailed => "Could not save every open project. Your projects are still open with their edits. Use Save project as… or check the folder, then try again.",
                    RestartResult.HeldByPaidWork => RestartNotice.HeldByPaidWork,
                    RestartResult.SettingsFailed => "Could not save settings. Your projects are still open. Check the settings folder, then try again.",
                    RestartResult.UpdateFailed => "Could not restart for the update. Your projects are still open with their edits. Try again when ready.",
                    _ => "An update restart is already in progress."
                };
                WindowNotice.IsOpen = true;
            };
            WindowNotice.ActionButton = restart;
            WindowNotice.IsOpen = true;
        }
        catch (OperationCanceledException) { }
        catch (HttpRequestException exception) when (manual) { UiError.WriteFailure(exception, "Update"); WindowNotice.ActionButton = null; WindowNotice.Message = "Couldn't check for updates. You're offline."; WindowNotice.Severity = InfoBarSeverity.Warning; WindowNotice.IsOpen = true; }
        catch (Exception exception) { if (manual) ShowError(exception, "Update"); else App.Services.Log.Write(Core.Services.Logging.LogLevel.Info, "update", "automatic check unavailable"); }
    }
    private async void WindowClosed(object sender, WindowEventArgs args)
    {
        App.Services.SettingsChanged -= SettingsChanged;
        App.Services.WorkspaceLayoutChanged -= WorkspaceLayoutChanged;
        StopWatchingProjectGroups();
        effects.Dispose();
        await lifetime.CancelAsync();
        takeRefresh.Stop();
        takeLoads.Cancel();
        TranscriptionActivity.Changed -= TranscriptionChanged;
        home.Detach();
        if (editor is not null)
        {
            RecordSummary(editor.ViewModel);
            await editor.CloseAsync();
        }
        App.Services.BusyChanged -= BusyChanged;
        App.Windows.Remove(this);
        if (App.Windows.Count == 0) { App.Settings?.Close(); await App.Services.DisposeAsync(); }
        lifetime.Dispose();
    }
    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr window);
}
