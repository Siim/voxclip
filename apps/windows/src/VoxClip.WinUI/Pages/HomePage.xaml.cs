using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
namespace VoxClip.App.Pages;

public sealed record HomeStartTool(string Glyph, string Title, string Detail);

/// <summary>Home: drop bar, AI callout and the Recent projects grid; design §7 (ADR-R29), owned by win-ui.</summary>
public sealed partial class HomePage : Page
{
    public IReadOnlyList<HomeStartTool> StartTools { get; } =
    [
        new("\uE720", "Voice Lab · Beta", "Rewrite the words in your own voice"),
        new("\uE7F0", "Captions", "Add video to enable"),
        new("\uE9E9", "Looks", "Add video to enable"),
        new("\uE8D6", "Music", "Add video to enable"),
        new("\uE7B3", "Face-following 9:16", "Add video to enable"),
        new("\uE8BD", "Timeline agent chat", "Coming · not available yet"),
    ];

    private MainWindow? window;
    private readonly DispatcherTimer cardTimer = new() { Interval = TimeSpan.FromSeconds(2) };
    private string? djiCard;
    private bool checkingCard;
    private CancellationTokenSource loads = new();
    private readonly CancellationTokenSource recentLoads = new();
    private readonly Dictionary<string, DateTime> loadedAt = new(StringComparer.OrdinalIgnoreCase);
    private DateTime aiCheckedAt;
    /// <summary>The connector check in flight; a newer check cancels it and only the newest result is shown.</summary>
    private CancellationTokenSource? aiCheck;
    /// <summary>The connector settings the last check saw, and whether it must run again when Home is next shown.</summary>
    private string aiSettings = "";
    private bool aiStale = true;
    private (bool Words, string Style) cardSettings;
    /// <summary>UI-thread view model.</summary>
    public HomeViewModel ViewModel { get; } = new();
    /// <summary>Construct empty Home controls without calling unfinished services.</summary>
    public HomePage()
    {
        InitializeComponent();
        cardTimer.Tick += async (_, _) => await CheckDjiCardAsync();
        Loaded += async (_, _) => { cardTimer.Start(); await CheckDjiCardAsync(); };
        Unloaded += (_, _) => { SetStartDragOver(false); cardTimer.Stop(); if (aiCheck is not null) aiStale = true; loads.Cancel(); loads = new(); };
    }
    internal void Attach(MainWindow owner)
    {
        window = owner;
        App.Services.SettingsChanged += SettingsChanged;
        TranscriptionActivity.Changed += TranscriptionChanged;
        cardSettings = CardSettings();
        StartupBar.Message = App.Services.StartupNotice;
        StartupBar.IsOpen = App.Services.StartupNotice.Length > 0;
        Refresh();
    }
    /// <summary>The window closed: stop reads and drop the app-wide subscriptions.</summary>
    internal void Detach()
    {
        cardTimer.Stop();
        loads.Cancel();
        recentLoads.Cancel();
        App.Services.SettingsChanged -= SettingsChanged;
        TranscriptionActivity.Changed -= TranscriptionChanged;
    }
    private void SettingsChanged(object? sender, EventArgs args)
    {
        // Only a change to the chosen connector's settings looks at it again, and not while Home is hidden.
        if (ConnectorSettings(App.Services.Get("llm.connector", "")) != aiSettings)
        {
            aiStale = true;
            if (IsLoaded) _ = RefreshAiAsync();
        }
        // "Show transcript words on placeholders" or the default caption style changed: make every card again.
        if (CardSettings() == cardSettings) return;
        cardSettings = CardSettings();
        loadedAt.Clear();
        RefreshRecents();
    }
    private static (bool Words, string Style) CardSettings() => (App.Services.ShowPlaceholderWords, App.Services.Get("captions.defaultStyleId", "vox-highlight"));
    private void TranscriptionChanged(object? sender, EventArgs args)
    {
        foreach (var row in ViewModel.RecentProjects) row.Transcription = TranscriptionActivity.Status(row.Path);
    }
    /// <summary>Home is cached per window (ADR-R29), so it re-reads the recent list, the open flags and any project file
    /// that changed since its card was made each time it is shown.</summary>
    internal void Refresh(bool activated = false)
    {
        RefreshRecents();
        RefreshCachedConnector(activated);
    }
    internal void RefreshRecents()
    {
        var paths = App.Services.Get<string[]>("general.recentProjects", []);
        foreach (var stale in ViewModel.RecentProjects.Where(row => !paths.Contains(row.Path, StringComparer.OrdinalIgnoreCase)).ToArray())
        {
            ViewModel.RecentProjects.Remove(stale);
            loadedAt.Remove(stale.Path);
        }
        for (var index = 0; index < paths.Length; index++)
        {
            var row = ViewModel.RecentProjects.FirstOrDefault(item => item.Path.Equals(paths[index], StringComparison.OrdinalIgnoreCase));
            if (row is null)
            {
                row = new RecentProject(paths[index], Path.GetFileNameWithoutExtension(paths[index]));
                ViewModel.RecentProjects.Insert(index, row);
            }
            else if (ViewModel.RecentProjects.IndexOf(row) is var current && current != index) ViewModel.RecentProjects.Move(current, index);
            row.IsOpen = App.Windows.Any(item => string.Equals(item.ProjectPath, row.Path, StringComparison.OrdinalIgnoreCase));
            row.Transcription = TranscriptionActivity.Status(row.Path);
            if (!loadedAt.TryGetValue(row.Path, out var stamp) || stamp != Stamp(row.Path)) _ = LoadRecentAsync(row, recentLoads.Token);
        }
    }
    internal void RefreshCachedConnector(bool activated)
    {
        if (HomeViewModel.ConnectorCheckDue(aiStale, aiCheck is { IsCancellationRequested: false }, aiCheckedAt, DateTime.UtcNow, activated)) _ = RefreshAiAsync();
    }
    private static DateTime Stamp(string path)
    {
        try { return File.GetLastWriteTimeUtc(path); }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException) { return DateTime.MinValue; }
    }
    /// <summary>Read the project, resolve its video, set its caption card and make the poster frame, all off the UI thread
    /// (design §5.4.5). A read still pending after 300 ms sweeps the tile's sheen; nothing is ever written back.</summary>
    private Task LoadRecentAsync(RecentProject row, CancellationToken ct)
    {
        loadedAt[row.Path] = Stamp(row.Path);
        return ReadRecentAsync(row, () => loadedAt.Remove(row.Path), ct);
    }

    /// <summary>Loads a Projects panel member's own display model (design.md §3.4): title, length, clip count and video state,
    /// read the same way as a Recent row, without adding it to Recent; again when its file changes.</summary>
    internal void LoadShelfMember(RecentProject row)
    {
        var stamp = Stamp(row.Path);
        if (shelfMemberStamps.TryGetValue(row, out var loaded) && loaded.Value == stamp) return;
        shelfMemberStamps.AddOrUpdate(row, new(stamp));
        _ = ReadRecentAsync(row, () => shelfMemberStamps.Remove(row), recentLoads.Token);
    }
    private readonly System.Runtime.CompilerServices.ConditionalWeakTable<RecentProject, System.Runtime.CompilerServices.StrongBox<DateTime>> shelfMemberStamps = new();

    private async Task ReadRecentAsync(RecentProject row, Action? canceled, CancellationToken ct)
    {
        _ = StallAsync(row, ct);
        var (wordsVisible, defaultStyle) = cardSettings;
        try
        {
            var (project, media, card) = await Task.Run(async () =>
            {
                var project = ProjectSerialization.Deserialize(await File.ReadAllTextAsync(row.Path, ct));
                var media = await App.Services.Projects.ResolveMediaAsync(project.Media.Source, row.Path, ct);
                return (project, media, Card(project, wordsVisible, defaultStyle));
            }, ct);
            row.Load(project, media is null, DateTimeOffset.Now, card);
            var source = project.Media.Source;
            if (media is null || source.Video is null) { row.FramePath = null; return; }
            try
            {
                row.FramePath = project.Media.SpokenSources is { Count: > 0 }
                    ? await App.Services.Thumbnails.GetProjectAsync(project, null,
                        await VoxClip.Media.Pipeline.RecordingRendering.AvailableAsync(project, App.Services.Projects, row.Path, ct), ct)
                    : await App.Services.Thumbnails.GetAsync(source.ContentKey, media, Thumbnails.Candidates(project, null), source.Video.RotationDegrees, ct);
            }
            catch (VoxClipException exception)
            {
                // The video is there but the decoder can't read it: the card with the warning chip, and Open (design §5.4.4 f).
                row.Unreadable = true;
                App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "home", $"action=Poster frame code={exception.WireCode}");
            }
            catch (Exception exception) when (exception is not OperationCanceledException)
            {
                // Not the video's fault: the card stands in.
                App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "home", $"action=Poster frame code={exception.GetType().Name}");
            }
        }
        catch (OperationCanceledException) { canceled?.Invoke(); }
        catch (Exception exception)
        {
            // An unreadable project keeps its tile so the user can show it in Explorer or remove it, and says why, also when
            // it loaded before (a deleted file replaces its old row). It is read again when the project file changes.
            row.Fail(missingFile: !File.Exists(row.Path));
            App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "home", $"action=Recent project code={(exception is VoxClipException known ? known.WireCode : exception.GetType().Name)}");
        }
    }
    private static async Task StallAsync(RecentProject row, CancellationToken ct)
    {
        try { await Task.Delay(300, ct); }
        catch (OperationCanceledException) { return; }
        if (!row.IsLoaded) row.IsStalled = true;
    }
    /// <summary>The take's caption card; null, and stage black, when the caption resources can't be read.</summary>
    private static CaptionCard? Card(Project project, bool wordsVisible, string defaultStyle)
    {
        try { return App.Services.Cards?.Card(project, null, wordsVisible, defaultStyle); }
        catch (Exception exception) when (exception is not OperationCanceledException)
        {
            App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "home", $"action=Caption card code={exception.GetType().Name}");
            return null;
        }
    }
    /// <summary>The AI callout (delta §7): shown only when it gives a next step, hidden when the connector is ready. One
    /// check runs at a time: a newer one cancels it, hiding Home cancels it, and only the newest result is shown.</summary>
    private async Task RefreshAiAsync(bool detect = false)
    {
        aiCheck?.Cancel();
        using var check = CancellationTokenSource.CreateLinkedTokenSource(loads.Token);
        aiCheck = check;
        var selected = App.Services.Get("llm.connector", "");
        aiSettings = ConnectorSettings(selected);
        aiStale = false;
        aiCheckedAt = DateTime.UtcNow;
        try
        {
            var next = await CheckAiAsync(selected, detect, check.Token);
            if (aiCheck != check) return;
            ViewModel.UpdateConnector(next.Label, next.Group, next.Status);
        }
        catch (OperationCanceledException) { if (aiCheck == check) aiStale = true; }
        finally { if (aiCheck == check) aiCheck = null; }
    }
    private static string ConnectorSettings(string selected) =>
        HomeViewModel.ConnectorSettings(selected, key => App.Services.Settings.Values.TryGetValue(key, out var value) ? value.GetRawText() : null);
    private static async Task<(string? Label, string? Group, ConnectorStatus? Status)> CheckAiAsync(string selected, bool detect, CancellationToken ct)
    {
        try
        {
            var entry = selected.Length == 0 ? null : (await ProviderCatalog.ReadAsync(ct)).FirstOrDefault(item => item.WireId == selected);
            ConnectorStatus? status = null;
            if (entry is not null)
            {
                try { status = detect ? await ProviderCatalog.ProbeAsync(entry, App.Services.Connector(entry.Id), ct) : ProviderCatalog.LastStatus(entry); }
                catch (Exception exception) when (exception is not OperationCanceledException) { status = new ConnectorStatus.Unavailable(exception.GetType().Name); }
            }
            return (entry?.ShortName, entry?.Group, status);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or System.Text.Json.JsonException)
        {
            App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "home", $"action=AI callout code={exception.GetType().Name}");
            return (null, null, null);
        }
    }
    private async void AiActionClicked(object sender, RoutedEventArgs args)
    {
        if (ViewModel.CurrentAiCallout?.Action == "Check again") await RefreshAiAsync(true);
        else App.OpenSettings("Providers & Keys");
    }
    private void GridSizeChanged(object sender, SizeChangedEventArgs args)
    {
        var available = args.NewSize.Width - RecentGrid.Padding.Left - RecentGrid.Padding.Right;
        var narrowStart = available < 660;
        Grid.SetRow(StartActions, narrowStart ? 1 : 0);
        Grid.SetColumn(StartActions, narrowStart ? 0 : 1);
        Grid.SetColumnSpan(SourceCard, narrowStart ? 3 : 1);
        Grid.SetRow(FlowArrow, narrowStart ? 1 : 0);
        Grid.SetColumn(FlowArrow, narrowStart ? 0 : 1);
        Grid.SetColumnSpan(FlowArrow, narrowStart ? 3 : 1);
        FlowArrow.Glyph = narrowStart ? "\uE74B" : "\uE72A";
        Grid.SetRow(ClipCard, narrowStart ? 2 : 0);
        Grid.SetColumn(ClipCard, narrowStart ? 0 : 2);
        Grid.SetColumnSpan(ClipCard, narrowStart ? 3 : 1);
        Grid.SetRow(RecentControls, narrowStart ? 1 : 0);
        Grid.SetColumn(RecentControls, narrowStart ? 0 : 1);
        RecentControls.Margin = narrowStart ? new Thickness(0, 8, 0, 0) : new Thickness(0);
        Search.Width = narrowStart ? double.NaN : 260;
        // Adaptive cards (delta §7): 200–280 wide with a 16 gap, 16:9 thumbnails; four 226 × 127 cards at 1280.
        if (RecentGrid.ItemsPanelRoot is not ItemsWrapGrid panel) return;
        var columns = Math.Max(1, (int)Math.Floor(available / 216));
        var card = Math.Floor(available / columns) - 16;
        panel.ItemWidth = card + 16;
        panel.ItemHeight = Math.Round(card * 9 / 16) + 64 + 16;
    }
    private void SourceStageSizeChanged(object sender, SizeChangedEventArgs args)
    {
        if (args.NewSize.Width <= 0) return;
        var stageHeight = args.NewSize.Width * 9 / 16;
        SourceStage.Height = stageHeight;
        CropGuide.Width = stageHeight * 9 / 16;
        PortraitArt.Width = Math.Min(128, CropGuide.Width);
    }
    internal void SetStartDragOver(bool targeted)
    {
        if (ViewModel.IsFileDragOver == targeted) return;
        ViewModel.IsFileDragOver = targeted;
        if (targeted && ViewModel.ShowsStartImportProgress)
            StartImportProgress.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false });
        else if (ViewModel.IsSourceDropTarget)
            SourceCard.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false });
    }
    internal void SetStartImporting(bool importing)
    {
        if (!importing) SetStartDragOver(false);
        ViewModel.IsImporting = importing;
        if (importing)
            DispatcherQueue.TryEnqueue(() =>
            {
                if (ViewModel.ShowsStartImportProgress)
                    StartImportProgress.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false });
            });
    }
    private void CancelStartImportClicked(object sender, RoutedEventArgs args) => window?.CancelStartImport();
    private void SearchChanged(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs args)
    {
        if (args.Reason == AutoSuggestionBoxTextChangeReason.UserInput) ViewModel.Query = sender.Text;
    }
    private void SortLastOpened(object sender, RoutedEventArgs args) => ViewModel.Sort = RecentSort.LastOpened;
    private void SortName(object sender, RoutedEventArgs args) => ViewModel.Sort = RecentSort.Name;
    private void ShowRecentInExplorer(object sender, RoutedEventArgs args)
    {
        if (sender is FrameworkElement { Tag: string path }) ShareHelpers.Reveal(path);
    }
    private async void RemoveRecent(object sender, RoutedEventArgs args)
    {
        if (sender is not FrameworkElement { Tag: string path } || window is null) return;
        try
        {
            var next = App.Services.Get<string[]>("general.recentProjects", []).Where(item => !item.Equals(path, StringComparison.OrdinalIgnoreCase)).ToArray();
            await App.Services.SetAsync("general.recentProjects", next);
            if (ViewModel.RecentProjects.FirstOrDefault(item => item.Path.Equals(path, StringComparison.OrdinalIgnoreCase)) is { } row) ViewModel.RecentProjects.Remove(row);
        }
        catch (Exception exception) { window.ShowError(exception, "Recent projects"); }
    }
    private async void OpenRecent(object sender, RoutedEventArgs args)
    {
        if (window is not null && sender is FrameworkElement { Tag: string path }) await window.OpenPathAsync(path, ShellPath.HomeTileOpen);
    }
    /// <summary>Locate opens the project through its save-before-leaving boundary, then offers the editor's video picker.</summary>
    private async void OpenMissingClicked(object sender, RoutedEventArgs args)
    {
        if (window is not null && sender is FrameworkElement { Tag: string path }) await window.LocateProjectAsync(path);
    }
    /// <summary>Cancel hides itself once the transcription stops, so focus that is on it moves to its tile first.</summary>
    private void CancelTranscriptionClicked(object sender, RoutedEventArgs args)
    {
        if (sender is not FrameworkElement { Tag: string path } link) return;
        if (link is Control focused && focused.FocusState != FocusState.Unfocused && link.DataContext is { } item && RecentGrid.ContainerFromItem(item) is Control tile)
            tile.Focus(focused.FocusState == FocusState.Keyboard ? FocusState.Keyboard : FocusState.Programmatic);
        TranscriptionActivity.Cancel(path);
    }
    private async void ImportClicked(object sender, RoutedEventArgs args) { if (window is not null) await window.ChooseAsync(false); }
    private async void ImportFolderClicked(object sender, RoutedEventArgs args) { if (window is not null) await window.ChooseRecordingFolderAsync(); }
    internal void SetRecordingPicker(UIElement? content)
    {
        RecordingPicker.Content = content;
        RecordingPicker.Visibility = content is null ? Visibility.Collapsed : Visibility.Visible;
        ViewModel.HasStagedCardImport = content is not null;
        if (content is not null) RecordingPicker.StartBringIntoView();
    }

    private async void ImportCardClicked(object sender, RoutedEventArgs args)
    {
        if (window is not { } owner || djiCard is not { } card) return;
        try { await owner.ImportRecordingFolderAsync(card); }
        catch (Exception error) { owner.ShowError(error, "Import recordings"); }
    }

    private async Task CheckDjiCardAsync()
    {
        if (checkingCard || !OperatingSystem.IsWindows()) return;
        checkingCard = true;
        var ct = loads.Token;
        try
        {
            var card = await Task.Run(() => MainWindow.FindDjiCard(ct), ct);
            if (ct.IsCancellationRequested) return;
            djiCard = card;
            DjiCardBar.IsOpen = card is not null;
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { }
        catch (IOException) { DjiCardBar.IsOpen = false; }
        finally { checkingCard = false; }
    }
    private async void OpenClicked(object sender, RoutedEventArgs args) { if (window is not null) await window.ChooseAsync(true); }
    private async void RecentClicked(object sender, ItemClickEventArgs args)
    {
        if (window is not null && args.ClickedItem is RecentProject project) await window.OpenPathAsync(project.Path, ShellPath.HomeTile);
    }
}
