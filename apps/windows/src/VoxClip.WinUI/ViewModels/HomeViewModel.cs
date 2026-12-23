using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Globalization;
using CommunityToolkit.Mvvm.ComponentModel;
using VoxClip.App.Services;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
namespace VoxClip.App.ViewModels;

/// <summary>How Home orders the Recent projects grid.</summary>
public enum RecentSort { LastOpened, Name }

/// <summary>The Home AI callout: a bold first sentence, the rest of the line and its one action.</summary>
public sealed record AiCallout(string Title, string Message, string Action);

/// <summary>One step in the First run "From take to clip" strip (design §7, issue #151).</summary>
public sealed record HomeStartStep(string Number, string Title, string Detail);

/// <summary>UI-thread recent-project mirror and the Home workspace/first-run state; design §7 (ADR-R29, issue #151).</summary>
public sealed class HomeViewModel : ObservableObject
{
    private bool isImporting;
    public bool IsImporting
    {
        get => isImporting;
        set
        {
            if (!SetProperty(ref isImporting, value)) return;
            NotifyFileActions();
            OnPropertyChanged(nameof(ShowsStartImportProgress));
            NotifyDropPrompt();
        }
    }
    public bool CanChooseStartFile => !IsImporting && !HasStagedCardImport;
    public bool ShowsStartImportProgress => IsImporting && !HasStagedCardImport;
    public string StartImportMessage => IsImporting && IsFileDragOver
        ? "Importing video… Wait or cancel before dropping another video or folder."
        : "Importing video…";

    private static readonly AiCallout notConfigured = new("Find clips with AI isn't set up yet.", "You can still make clips by hand.", "Set up AI…");
    private AiCallout? connectorCallout;
    private bool connectorReady;
    public bool ShowsAiCallout => CurrentAiCallout is not null;
    public AiCallout? CurrentAiCallout => connectorCallout ?? (!HasOpenProject && !HasStagedCardImport && !connectorReady ? notConfigured : null);
    public string ClaudeStatus => connectorReady ? "Connected" : "Connect to enable";

    public void UpdateConnector(string? label, string? group, ConnectorStatus? status)
    {
        connectorCallout = Callout(label, group, status);
        connectorReady = !string.IsNullOrEmpty(label) && status is ConnectorStatus.Ready;
        OnPropertyChanged(nameof(ClaudeStatus));
        NotifyAiCallout();
    }

    private void NotifyAiCallout()
    {
        OnPropertyChanged(nameof(CurrentAiCallout));
        OnPropertyChanged(nameof(ShowsAiCallout));
    }

    public string Eyebrow => "VoxClip Home";
    public string EyebrowUpper => "VOXCLIP HOME";
    public string WorkspaceHeadline => "Your workspace";
    public string WorkspaceSubtitle => "Pick up a cut or start with a new take.";
    public string StartHeadline => "Drop a video. Get a post.";
    public string StartPromise => "Start with one take. You keep control of the cut.";
    public string BringFootageEyebrow => "01 / SOURCE VIDEO";
    public string BringFootageTitle => "Bring your footage.";
    public string BringFootageDetail => "Drop a video or folder here, or choose a movie from your computer.";
    public string StartFormats => "MP4, MOV, M4V, MKV, WEBM";
    public string StartOpenLabel => "Open project…";
    public string StartImportLabel => "Import video…";
    public string StepsTitle => "From take to clip";
    public IReadOnlyList<HomeStartStep> StartSteps { get; } =
    [
        new("01", "Import a take", "Start from the recording you already have."),
        new("02", "Review the cut", "Play through the edit and adjust the parts you want."),
        new("03", "Export a clip", "Choose a format and save your finished video."),
    ];
    public string ClaudeTitle => "Claude does it all";
    public string ClaudeDetail => "In Claude mode, Claude picks the structure and makes the first cut. Review it before you post.";

    /// <summary>First run (no projects) without a staged card import.</summary>
    public bool ShowsFirstRun => IsFirstRun && !HasStagedCardImport;
    /// <summary>Your workspace (with projects or a staged card import).</summary>
    public bool ShowsWorkspace => HasProjects || HasStagedCardImport;
    /// <summary>True while First run can accept an inline drop on its Bring your footage card (no open project, no card import, no projects).</summary>
    public bool ShowsStartScreen => ShowsFirstRun && !HasOpenProject;
    private bool isFileDragOver;
    public bool IsFileDragOver { get => isFileDragOver; set { if (SetProperty(ref isFileDragOver, value)) NotifyDropPrompt(); } }
    public bool IsSourceDropTarget => ShowsStartScreen && IsFileDragOver && !IsImporting;
    public string SourceDropTitle => IsSourceDropTarget ? "Drop your source video" : "Drop your video here";
    public string SourceDropDetail => (IsSourceDropTarget ? "Import the take" : "Drop a video or folder") + " · " + StartFormats;

    private bool hasOpenProject;
    public bool HasOpenProject { get => hasOpenProject; set { if (SetProperty(ref hasOpenProject, value)) NotifyHomeMode(); } }
    private bool hasStagedCardImport;
    public bool HasStagedCardImport
    {
        get => hasStagedCardImport;
        set
        {
            if (!SetProperty(ref hasStagedCardImport, value)) return;
            NotifyFileActions();
            NotifyHomeMode();
        }
    }

    private void NotifyFileActions()
    {
        OnPropertyChanged(nameof(CanChooseStartFile));
        foreach (var row in RecentProjects) row.CanOpen = CanChooseStartFile;
    }

    private void NotifyHomeMode()
    {
        OnPropertyChanged(nameof(ShowsFirstRun));
        OnPropertyChanged(nameof(ShowsWorkspace));
        OnPropertyChanged(nameof(ShowsStartScreen));
        OnPropertyChanged(nameof(ShowsStartImportProgress));
        NotifyDropPrompt();
        NotifyAiCallout();
        Filter();
    }

    private void NotifyDropPrompt()
    {
        OnPropertyChanged(nameof(IsSourceDropTarget));
        OnPropertyChanged(nameof(SourceDropTitle));
        OnPropertyChanged(nameof(SourceDropDetail));
        OnPropertyChanged(nameof(StartImportMessage));
    }

    /// <summary>Every recent project, newest first; the sidebar's Recent rows read this list.</summary>
    public ObservableCollection<RecentProject> RecentProjects { get; } = [];
    /// <summary>The Recent projects grid: remaining projects when idle, or every matching project when searching.</summary>
    public ObservableCollection<RecentProject> Shown { get; } = [];
    private string query = "";
    public string Query { get => query; set { if (SetProperty(ref query, value ?? "")) Filter(); } }
    public bool IsSearching => Query.Trim().Length > 0;
    public void ClearQuery() => Query = "";
    private RecentSort sort;
    public RecentSort Sort { get => sort; set { if (SetProperty(ref sort, value)) { OnPropertyChanged(nameof(SortLabel)); Filter(); } } }
    public string SortLabel => Sort == RecentSort.Name ? "Name" : "Last opened";
    /// <summary>There are no recent projects in the local list.</summary>
    private string libraryState = "firstRun";
    internal string LibraryState
    {
        get => libraryState;
        set { if (SetProperty(ref libraryState, value)) { OnPropertyChanged(nameof(NeedsRecovery)); Filter(); } }
    }
    public bool NeedsRecovery => LibraryState == "recovery";
    public bool IsFirstRun => RecentProjects.Count == 0 && LibraryState == "firstRun";
    public bool HasProjects => !IsFirstRun;

    /// <summary>The most recently opened project featured in "Continue editing", hidden while searching or staging a card import.</summary>
    public RecentProject? FeaturedProject => RecentProjects.Count > 0 && !IsSearching && !HasStagedCardImport ? RecentProjects[0] : null;
    public bool ShowsContinueEditing => FeaturedProject is not null;
    public bool ShowsRecentSection => HasProjects && (IsSearching || Shown.Count > 0);
    public string FeaturedTitle => FeaturedProject?.Title ?? "";
    public MediaTile FeaturedMedia => FeaturedProject?.Media ?? MediaTile.Empty("featured");
    public string FeaturedFullTakeTag => FeaturedProject?.FullTakeTag ?? "FULL TAKE";
    public string FeaturedSummary => FeaturedProject?.ContinueSummary ?? "";
    public string FeaturedOpenedLine => FeaturedProject?.ContinueOpenedLine ?? "";
    public bool ShowsFeaturedOpenedLine => FeaturedOpenedLine.Length > 0;
    public string FeaturedWarning => FeaturedProject?.Warning ?? "";
    public bool ShowsFeaturedWarning => FeaturedProject?.ShowsWarning ?? false;
    public bool ShowsFeaturedMeta => FeaturedProject is { ShowsWarning: false };
    public bool ShowsFeaturedCancel => FeaturedProject?.ShowsCancel ?? false;
    public string FeaturedCancelName => FeaturedProject?.CancelName ?? "";
    public string FeaturedPath => FeaturedProject?.Path ?? "";
    public string FeaturedAccessibleName => FeaturedProject?.AccessibleName ?? "";
    public string FeaturedDescription => FeaturedProject?.Description ?? "";

    /// <summary>"No projects match “{query}”." while a search hides every card.</summary>
    public string NoMatch => HasProjects && Shown.Count == 0 && IsSearching ? $"No projects match “{Query.Trim()}”." : "";
    public bool HasNoMatch => NoMatch.Length > 0;

    private readonly HashSet<RecentProject> observedProjects = [];

    public HomeViewModel() => RecentProjects.CollectionChanged += (_, _) => UpdateRecentProjects();

    private void UpdateRecentProjects()
    {
        foreach (var row in observedProjects.Except(RecentProjects).ToArray())
        {
            row.PropertyChanged -= RecentProjectChanged;
            observedProjects.Remove(row);
        }
        foreach (var row in RecentProjects)
        {
            if (!observedProjects.Add(row)) continue;
            row.CanOpen = CanChooseStartFile;
            row.PropertyChanged += RecentProjectChanged;
        }
        Filter();
    }

    private void RecentProjectChanged(object? sender, PropertyChangedEventArgs args)
    {
        if (ReferenceEquals(sender, FeaturedProject)) NotifyFeatured();
        if (args.PropertyName == nameof(RecentProject.Title)) Filter();
    }

    private void NotifyFeatured()
    {
        foreach (var name in new[]
        {
            nameof(FeaturedProject), nameof(ShowsContinueEditing), nameof(FeaturedTitle), nameof(FeaturedMedia),
            nameof(FeaturedFullTakeTag), nameof(FeaturedSummary), nameof(FeaturedOpenedLine), nameof(ShowsFeaturedOpenedLine),
            nameof(FeaturedWarning), nameof(ShowsFeaturedWarning), nameof(ShowsFeaturedMeta), nameof(ShowsFeaturedCancel),
            nameof(FeaturedCancelName), nameof(FeaturedPath), nameof(FeaturedAccessibleName), nameof(FeaturedDescription)
        }) OnPropertyChanged(name);
    }

    /// <summary>Rebuild <see cref="Shown"/> with minimal moves, so focus and the GridView's containers survive typing.</summary>
    public void Filter()
    {
        var needle = Query.Trim();
        var featured = FeaturedProject;
        IEnumerable<RecentProject> source = featured is not null ? RecentProjects.Where(project => !ReferenceEquals(project, featured)) : RecentProjects;
        IEnumerable<RecentProject> matching = source.Where(project => needle.Length == 0 || project.Title.Contains(needle, StringComparison.CurrentCultureIgnoreCase));
        if (Sort == RecentSort.Name) matching = matching.OrderBy(project => project.Title, StringComparer.CurrentCultureIgnoreCase);
        var wanted = matching.ToList();
        for (var index = Shown.Count - 1; index >= 0; index--)
            if (!wanted.Contains(Shown[index])) Shown.RemoveAt(index);
        for (var index = 0; index < wanted.Count; index++)
        {
            var current = Shown.IndexOf(wanted[index]);
            if (current < 0) Shown.Insert(index, wanted[index]);
            else if (current != index) Shown.Move(current, index);
        }
        OnPropertyChanged(nameof(IsFirstRun));
        OnPropertyChanged(nameof(HasProjects));
        OnPropertyChanged(nameof(ShowsFirstRun));
        OnPropertyChanged(nameof(ShowsWorkspace));
        OnPropertyChanged(nameof(ShowsStartScreen));
        OnPropertyChanged(nameof(IsSearching));
        OnPropertyChanged(nameof(ShowsRecentSection));
        OnPropertyChanged(nameof(NoMatch));
        OnPropertyChanged(nameof(HasNoMatch));
        NotifyFeatured();
        NotifyDropPrompt();
    }

    /// <summary>The settings Home's AI callout reads: the chosen connector and its base URL, CLI path and consent, as
    /// <paramref name="raw"/> gives them. A settings change that leaves these alone doesn't look at the connector again.</summary>
    public static string ConnectorSettings(string connector, Func<string, string?> raw) =>
        string.Join('\n', new[] { "llm.connector", "llm.baseUrl." + connector, "llm.cliPath." + connector, "llm.cloudConsent." + connector }.Select(key => key + "=" + raw(key)));

    /// <summary>Whether Home rereads the cached status on activation, when a check is owed, or after a minute.</summary>
    public static bool ConnectorCheckDue(bool owed, bool running, DateTime checkedAt, DateTime now, bool activated = false) =>
        !running && (activated || owed || now - checkedAt > TimeSpan.FromMinutes(1));

    /// <summary>The AI callout for the chosen connector (delta §7); null when Find clips with AI can run. The label is the
    /// connector's name in copy (<see cref="ClipCallouts.ConnectorName"/>).</summary>
    public static AiCallout? Callout(string? connectorLabel, string? group, ConnectorStatus? status)
    {
        const string byHand = "You can still make clips by hand.";
        if (string.IsNullOrEmpty(connectorLabel)) return notConfigured;
        return status switch
        {
            ConnectorStatus.Ready or null => null,
            ConnectorStatus.CliSignedOut => new($"{connectorLabel} isn't signed in, so Find clips with AI can't run.", byHand, "Sign-in help"),
            ConnectorStatus.NeedsKey => new($"Add your {connectorLabel} key to use Find clips with AI.", byHand, "Set up AI…"),
            ConnectorStatus.NotRunning when group == "local" => new($"{connectorLabel} isn't running, so Find clips with AI can't run.", "", "Check again"),
            _ => notConfigured
        };
    }
}

/// <summary>One recent project: the Home tile, Continue editing card, and the sidebar's Recent row; design §7 and §5.4.</summary>
public sealed class RecentProject(string path, string name) : ObservableObject
{
    public string Path { get; } = path;
    internal ImportedProject? Import { get; private set; }
    internal ProjectGroupReference GroupReference => Import?.Reference ?? new(Path, Path);
    /// <summary>A group or import member whose file name another project has now.</summary>
    internal static RecentProject MissingMember(ProjectGroupReference member)
    {
        var row = new RecentProject(member.Path!, ProjectShelf.Title(null, member.Path)) { Import = new(member, default, null) };
        row.Fail(missingFile: true);
        return row;
    }
    private bool canOpen = true;
    public bool CanOpen { get => canOpen; internal set => SetProperty(ref canOpen, value); }
    /// <summary>The file name without its extension, shown until the project's own title loads.</summary>
    public string Name { get; } = name;
    /// <summary>The GridView and NavigationView items read their accessible name from here.</summary>
    public override string ToString() => AccessibleName;
    private string title = name;
    public string Title { get => title; private set { if (SetProperty(ref title, value)) Changed(); } }
    private bool loaded;
    private bool stalled;
    private bool unavailable;
    private bool missing;
    private bool unreadable;
    private bool audioOnly;
    private double durationSeconds;
    private double? editedDurationSeconds;
    private DateTimeOffset modifiedAt;
    private DateTimeOffset? lastOpenedAt;
    private DateTimeOffset now = DateTimeOffset.Now;
    private int clipCount;
    private CaptionCard? card;
    private bool isOpen;
    public bool IsOpen { get => isOpen; set { if (SetProperty(ref isOpen, value)) Changed(); } }
    /// <summary>Local timestamp recorded when this project was last successfully opened; null when not yet recorded.</summary>
    public DateTimeOffset? LastOpenedAt { get => lastOpenedAt; set { if (SetProperty(ref lastOpenedAt, value)) Changed(); } }
    /// <summary>The project file was still unread 300 ms after Home asked for it: the tile sweeps its sheen and the meta
    /// reads "Loading…" (design §5.4.5). Before that the tile holds stage black with no text.</summary>
    public bool IsStalled { get => stalled; set { if (SetProperty(ref stalled, value)) Changed(); } }
    public bool IsLoaded => loaded;
    internal string? TranscriptLanguage { get; private set; }
    private TranscriptionStatus? transcription;
    /// <summary>The transcription any window runs for this project; null otherwise.</summary>
    public TranscriptionStatus? Transcription { get => transcription; set { if (SetProperty(ref transcription, value)) Changed(); } }
    public bool Transcribing => Transcription is not null;
    private string? framePath;
    /// <summary>The cached poster frame; null until it is made, or when every candidate frame is black.</summary>
    public string? FramePath { get => framePath; set { if (SetProperty(ref framePath, value)) Changed(); } }
    /// <summary>The video is there but VoxClip's decoder can't read it (design §5.4.4 f).</summary>
    public bool Unreadable { get => unreadable; set { if (SetProperty(ref unreadable, value)) Changed(); } }
    public bool Missing => missing;
    public int ClipCount => clipCount;
    public string Duration => loaded ? EditorViewModel.Duration(durationSeconds) : "";
    private DateTimeOffset DisplayDate => lastOpenedAt ?? modifiedAt;

    /// <summary>The tile's Core media state (design §5.4.4), checked in order: unread, missing, unreadable, transcribing,
    /// then audio only.</summary>
    public MediaStatus Status => !loaded ? (stalled && !unavailable ? new MediaStatus.Loading() : new MediaStatus.None())
        : missing ? new MediaStatus.Missing() : unreadable ? new MediaStatus.Unreadable() : Transcription is { } running ? running.Status
        : audioOnly ? new MediaStatus.AudioOnly() : new MediaStatus.None();
    /// <summary>The Home tile and sidebar thumbnail; Core picks the frame, the caption card or stage black.</summary>
    public MediaTile Media => new(Path, FramePath, card, Status);

    /// <summary>Full Take overlay tag for the Continue editing card ("FULL TAKE / 02:36").</summary>
    public string FullTakeTag => loaded ? RecentOpenHistory.FullTakeTag(editedDurationSeconds ?? durationSeconds) : "FULL TAKE";

    /// <summary>Continue editing summary line ("3 clips · 2:36 edited" or honest source-duration fallback).</summary>
    public string ContinueSummary => unavailable ? "Project unavailable · Show in Explorer or remove from list" : !loaded ? (stalled ? "Loading…" : "")
        : Transcribing ? "Transcribing on this PC"
        : RecentOpenHistory.ContinueSummary(clipCount, editedDurationSeconds, durationSeconds);

    /// <summary>Continue editing opened line ("Last opened today", "Edited Dec 12", or "Open now").</summary>
    public string ContinueOpenedLine => !loaded || unavailable || Transcribing || ShowsWarning ? ""
        : RecentOpenHistory.ContinueOpenedLine(lastOpenedAt, modifiedAt, IsOpen, now, When);

    /// <summary>Recent grid tile meta: "{n} clips · {day}", with "Open now" and "No clips yet"; "Transcribing on this PC"
    /// beside Cancel; "Loading…" once the read stalls.</summary>
    public string Meta => unavailable ? "Project unavailable · Show in Explorer or remove from list" : !loaded ? (stalled ? "Loading…" : "")
        : Transcribing ? "Transcribing on this PC"
        : RecentOpenHistory.CardMeta(clipCount, When(DisplayDate, now), IsOpen);
    /// <summary>The warning that replaces the meta beside Open: "⚠ Video not found." or "⚠ Can't read video."</summary>
    public string Warning => !loaded ? "" : missing ? "⚠ Video not found." : unreadable ? "⚠ Can't read video." : "";
    public bool ShowsWarning => Warning.Length > 0;
    public bool ShowsMeta => !ShowsWarning;
    /// <summary>Cancel sits on the meta line while this project transcribes (design §7 amendment).</summary>
    public bool ShowsCancel => loaded && Transcribing && !ShowsWarning;
    private bool shelfWorking;
    internal bool ShelfWorking { get => shelfWorking; set { if (SetProperty(ref shelfWorking, value)) Changed(); } }
    public bool ShelfCancel => ShowsCancel || Export is not null || ShelfWorking;
    public string ShelfCancelName => Transcribing ? CancelName : $"Cancel {(Export is null ? "Chat" : "export")} for {Title}";
    /// <summary>Sidebar Recent row's second line: "{duration} · {date}", the transcription stage, or a warning.</summary>
    public string Detail => unavailable ? "Project unavailable" : !loaded ? (stalled ? "Loading…" : "")
        : missing ? "⚠ Video not found" : unreadable ? "⚠ Can't read video"
        : Transcription is { } status ? status.Label + status.Percent
        : $"{Duration} · {When(DisplayDate, now)}";
    /// <summary><see cref="Detail"/> in the two runs the sidebar draws (design §3.4): the m:ss duration in Cascadia Mono, then
    /// " · {date}" in the UI font; the other states are all status.</summary>
    public string DetailTime => loaded && !missing && !unreadable && Transcription is null ? Duration : "";
    public string DetailStatus => DetailTime.Length > 0 ? Detail[DetailTime.Length..] : Detail;
    /// <summary>The sidebar draws <see cref="Detail"/> in the warning colour.</summary>
    public bool DetailIsWarning => loaded && (missing || unreadable);
    public bool DetailIsPlain => !DetailIsWarning;
    /// <summary>The Open link beside a missing or unreadable video. Design §7 calls it Locate…, but Windows has no relink flow
    /// yet, so it says what it does: open the project, whose editor names the file it can't find.</summary>
    public string OpenName => $"Open {Title}";
    public string CancelName => $"Cancel transcribing {Title}";
    /// <summary>"{title}, {state}" (design §5.4.9), with no "·".</summary>
    public string AccessibleName => unavailable ? $"{Title}, project unavailable" : Media.Name(Title);
    /// <summary>The tile's description: "{duration}, {n} clips, last opened/edited {date}".</summary>
    public string Description => !loaded ? "" : $"{Duration}, {RecentOpenHistory.ClipPhrase(clipCount)}, {(lastOpenedAt.HasValue ? "last opened" : "edited")} {When(DisplayDate, now)}";

    /// <summary>Fill the tile from a project read off the UI thread. Kept clips are manual clips plus selected AI clips.</summary>
    public void Load(Project project, bool missingVideo, DateTimeOffset today, CaptionCard? captionCard = null)
    {
        Import = new(new(project.Id, Path), project.CreatedAt, System.IO.Path.GetDirectoryName(project.Media.Source.AbsolutePath));
        loaded = true; unavailable = false; stalled = false; unreadable = false;
        TranscriptLanguage = project.Transcript?.Language;
        durationSeconds = project.Media.Source.DurationSeconds;
        editedDurationSeconds = ComputeEditedDuration(project);
        modifiedAt = project.ModifiedAt;
        now = today;
        clipCount = project.Edits.Clips.Count(clip => clip.Origin != ClipOrigin.Ai || clip.Selected);
        missing = missingVideo;
        audioOnly = project.Media.Source.Video is null;
        card = captionCard;
        SetProperty(ref title, string.IsNullOrWhiteSpace(project.Title) ? Name : project.Title.Trim(), nameof(Title));
        OnPropertyChanged(nameof(IsLoaded));
        OnPropertyChanged(nameof(Unreadable));
        Changed();
    }

    private static double? ComputeEditedDuration(Project project)
    {
        if (project.Transcript is null || EditingEngine.FromProject(project) is not { } state) return null;
        var rate = project.Media.Source.Audio?.SampleRate ?? 48_000;
        if (rate <= 0) return null;
        try { return EditingEngine.BuildPlan(state with { ActiveClipId = null }, project.Media.Source.DurationSeconds, rate).Duration; }
        catch (Exception) { return null; }
    }

    /// <summary>The project file can't be read: keep the row so the user can show it in Explorer or remove it.</summary>
    /// <paramref name="missingFile"/> separates "Project missing" (no file) from "Can't read project" (a file that doesn't read
    /// or decode); a decoder error is never proof the file is gone.
    public void Fail(bool missingFile = false) { unavailable = true; fileMissing = missingFile; loaded = false; stalled = false; TranscriptLanguage = null; Changed(); }

    private bool fileMissing;
    private bool needsReview;
    /// <summary>The open project has chat changes or questions waiting; set by the window for the open project only.</summary>
    public bool NeedsReview { get => needsReview; set { if (SetProperty(ref needsReview, value)) Changed(); } }
    /// <summary>The open project's running export (design.md §3.4), shown after Needs review and a transcription.</summary>
    public ShelfJob? Export { get => export; set { if (SetProperty(ref export, value)) Changed(); } }
    private ShelfJob? export;
    /// <summary>The Library row's spoken name: its title, then its warning, review or job words ahead of any media state.</summary>
    public string ShelfAccessibleName => ShelfLine is { Kind: not ShelfLineKind.Meta, Text.Length: > 0 } line
        ? $"{Title}, {line.Text.ToLowerInvariant()}" : AccessibleName;
    /// <summary>What the panel knows about the files: the project's, then its video's.</summary>
    public ShelfFileState ShelfFile => unavailable ? (fileMissing ? ShelfFileState.ProjectMissing : ShelfFileState.ProjectUnreadable)
        : !loaded ? ShelfFileState.Available : missing ? ShelfFileState.VideoMissing : unreadable ? ShelfFileState.VideoUnreadable : ShelfFileState.Available;
    /// <summary>"2:36 · Today · 3 clips", "Loading…" once the read stalls.</summary>
    public string ShelfMeta => !loaded ? (stalled && !unavailable ? "Loading…" : "") : ProjectShelf.Meta(Duration, IsOpen ? "Open now" : When(DisplayDate, now), clipCount);
    /// <summary>The row's one second line: a file warning, Needs review, Transcribing, or the meta (the Core's precedence).</summary>
    private string? activityStatus;
    internal string? ActivityStatus { get => activityStatus; set { if (SetProperty(ref activityStatus, value)) Changed(); } }
    public ShelfLine ShelfLine => ActivityStatus is { } failure && ShelfFile == ShelfFileState.Available && !NeedsReview
        ? new ShelfLine(ShelfLineKind.Warning, failure) : ProjectShelf.Status(ShelfFile, NeedsReview,
        Transcription is { } running ? new ShelfJob(ShelfJobKind.Transcribing, running.Fraction) : Export, ShelfMeta);
    public string ShelfLineText => ShelfWorking && ShelfLine.Kind == ShelfLineKind.Meta ? "Claude working" : ShelfLine.Text;
    public string ShelfGlyph => ShelfLine.Kind == ShelfLineKind.Review ? "\uE823" : "\uE7BA";
    /// <summary>Warnings and Needs review use status.warning with a glyph; job and meta stay secondary.</summary>
    public bool ShelfLineIsWarning => ShelfLine.Kind is ShelfLineKind.Warning or ShelfLineKind.Review;
    public bool ShelfLineIsPlain => !ShelfLineIsWarning;
    /// <summary>A project file that can't open shows a broken-file glyph, never an empty tile.</summary>
    public bool ShowsFileGlyph => unavailable;
    public bool ShowsPoster => !ShowsFileGlyph;
    public string ShelfAutomationId => "explorer.row.recent." + Path;
    public string CancelAutomationId => ShelfAutomationId + ".cancel";

    /// <summary>"Today", "Yesterday", the weekday within a week, then "Oct 19", or "Oct 19, 2025" in another year.</summary>
    public static string When(DateTimeOffset modified, DateTimeOffset now)
    {
        var day = modified.ToLocalTime().Date;
        var days = (now.ToLocalTime().Date - day).TotalDays;
        return days switch
        {
            <= 0 => "Today",
            1 => "Yesterday",
            < 7 => day.ToString("ddd", CultureInfo.InvariantCulture),
            _ => day.Year == now.ToLocalTime().Year ? day.ToString("MMM d", CultureInfo.InvariantCulture) : day.ToString("MMM d, yyyy", CultureInfo.InvariantCulture)
        };
    }

    private void Changed()
    {
        foreach (var name in new[] { nameof(Meta), nameof(FullTakeTag), nameof(ContinueSummary), nameof(ContinueOpenedLine), nameof(Detail), nameof(DetailTime), nameof(DetailStatus), nameof(Duration), nameof(ClipCount), nameof(Transcribing), nameof(Status), nameof(Media),
            nameof(Warning), nameof(ShowsWarning), nameof(ShowsMeta), nameof(ShowsCancel), nameof(DetailIsWarning), nameof(DetailIsPlain),
            nameof(OpenName), nameof(CancelName), nameof(AccessibleName), nameof(Description), nameof(ShelfAccessibleName), nameof(ShelfFile), nameof(ShelfMeta),
            nameof(ShelfLine), nameof(ShelfLineText), nameof(ShelfGlyph), nameof(ShelfLineIsWarning), nameof(ShelfLineIsPlain), nameof(ShowsFileGlyph), nameof(ShowsPoster),
            nameof(ShelfAutomationId), nameof(ShelfCancel), nameof(ShelfCancelName) }) OnPropertyChanged(name);
    }
}
