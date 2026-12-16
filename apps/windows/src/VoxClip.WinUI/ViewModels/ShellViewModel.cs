using System.Collections.ObjectModel;
using CommunityToolkit.Mvvm.ComponentModel;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

public enum SidebarKind { Home, Separator, Project, FullTake, Clip, SuggestedHeader, Suggestion, Action, RecentHeader, Recent, Empty, Finding, Callout, NoneFound, ClipsHeader, OutlineHeader, Outline, OmittedRecordingLine, ActivityHeader, ActivityRow }
/// <summary>The connector's group suggestion for the open project: its group name, and whether the project is already in it.</summary>
public sealed record ShelfGroupOffer(string Name, bool IsMember);
public enum ClipStripState { Pending, Kept, Exported, NotHoldingTogether }

/// <summary>A callout under the sidebar actions (design §13): no connector, or a problem finding clips. See <see cref="ClipCallouts"/>.</summary>
public sealed record SidebarCallout(string Title, string Message, string Action);

/// <summary>One NavigationView row. Rows keep their instance by <see cref="Key"/> across rebuilds so selection and focus survive; design §3.4.</summary>
public sealed class SidebarRow(SidebarKind kind, string key) : ObservableObject
{
    private string title = "";
    private string detail = "";
    private string metaTime = "";
    private string metaStatus = "";
    private ClipStripState stripState;
    private string? keepReason = "This clip is already kept.";
    private string? removeReason;
    private string action = "";
    private string number = "";
    private string accessibleName = "";
    private string toolTip = "";
    private string badge = "";
    private bool isActive;
    private bool isSelected;
    private bool isPointerOver;
    private bool canRewrite;
    private bool canMakeIt, showsMakeTop, canAskClaude;
    private string makeItName = "✦ Make it postable", makeTopName = "", recordingActionReason = "", recordingVoiceReason = "";
    private bool isEnabled = true;
    private bool isLlmBusy;
    private bool edits = true;
    private MediaTile? media;
    private bool showsKeepAll;
    private bool showsCancel;
    private IReadOnlyList<string> recordingReasons = [];
    public IReadOnlyList<string> RecordingReasons { get => recordingReasons; set { if (SetProperty(ref recordingReasons, value)) OnPropertyChanged(nameof(StripDescription)); } }
    private string cancelName = "";
    private ClipExportState exportState;
    private double? exportProgress;
    public ClipExportState ExportState
    {
        get => exportState;
        set
        {
            if (!SetProperty(ref exportState, value)) return;
            foreach (var name in new[] { nameof(IsExporting), nameof(ExportDetail), nameof(HasExportDetail), nameof(ShowsRetry), nameof(RowHeight) }) OnPropertyChanged(name);
        }
    }
    public double? ExportProgress { get => exportProgress; set => SetProperty(ref exportProgress, value); }
    public bool IsExporting => ExportState == ClipExportState.Exporting;
    public ClipStripState StripState
    {
        get => stripState;
        set { if (SetProperty(ref stripState, value)) OnPropertyChanged(nameof(StripStatus)); }
    }
    public string StripStatus => StripStateLabel(StripState);
    internal static string StripStateLabel(ClipStripState state) => state == ClipStripState.NotHoldingTogether ? "Not holding together" : state.ToString();
    public string? KeepReason { get => keepReason; set { if (SetProperty(ref keepReason, value)) OnPropertyChanged(nameof(CanKeep)); } }
    public bool CanKeep => KeepReason is null;
    public string StripDescription => RecordingReasons.Count == 0 ? ToolTip : $"{ToolTip}\n{string.Join("\n", RecordingReasons)}";
    public string ExportDetail => ExportState is ClipExportState.ChangedSinceExport or ClipExportState.Failed ? new ExportRowState(ExportState).Label : "";
    public bool HasExportDetail => ExportDetail.Length > 0;
    public bool ShowsRetry => ExportState == ClipExportState.Failed && Edits;
    public double RowHeight => HasExportDetail ? 52 : Kind == SidebarKind.Clip ? 32 : 28;
    private bool isExpanded = true;
    /// <summary>A section header's state (design.md §3.4): its chevron turns down when expanded.</summary>
    public bool IsExpanded
    {
        get => isExpanded;
        set { if (SetProperty(ref isExpanded, value)) { OnPropertyChanged(nameof(ChevronAngle)); OnPropertyChanged(nameof(ExpandState)); } }
    }
    public double ChevronAngle => IsExpanded ? 90 : 0;
    public string ExpandState => IsExpanded ? "Expanded" : "Collapsed";
    public SidebarKind Kind { get; } = kind;
    public string Key { get; } = key;
    public string ShelfId => Kind switch
    {
        SidebarKind.ActivityRow => Key,
        SidebarKind.ActivityHeader => "voxclip." + Key[3..],
        SidebarKind.RecentHeader => "voxclip.explorer.recent",
        _ => Recent?.ShelfAutomationId ?? Key
    };
    public string ShelfCancelId => ShelfId + ".cancel";
    public int WordIndex { get; set; } = -1;
    internal string? PartId { get; set; }
    public string Badge { get => badge; set { if (SetProperty(ref badge, value)) { OnPropertyChanged(nameof(HasBadge)); OnPropertyChanged(nameof(ShowsDuration)); OnPropertyChanged(nameof(ActionsColumn)); OnPropertyChanged(nameof(ShowsRewrite)); } } }
    public bool HasBadge => Badge.Length > 0;
    public int ActionsColumn => HasBadge ? 3 : 2;
    /// <summary>The clip id of a clip or suggestion row.</summary>
    public string? ClipId { get; init; }
    /// <summary>The recent project shown by a Recent row.</summary>
    public RecentProject? Recent { get; init; }
    public string Title { get => title; set => SetProperty(ref title, value); }
    /// <summary>Second header line: the project's file name, or an action's shortcut.</summary>
    public string Detail { get => detail; set => SetProperty(ref detail, value); }
    /// <summary>The meta line (design §3.4 grammar): the m:ss duration in Cascadia Mono, then " · " and the status in the UI
    /// font. Either part may be empty: "Not transcribed" and "Transcribing · 42%" have no duration.</summary>
    public string Meta => metaTime + metaStatus;
    public string MetaTime { get => metaTime; set { if (SetProperty(ref metaTime, value)) OnPropertyChanged(nameof(Meta)); } }
    public string MetaStatus
    {
        get => metaStatus;
        set
        {
            if (!SetProperty(ref metaStatus, value)) return;
            OnPropertyChanged(nameof(Meta));
            OnPropertyChanged(nameof(MetaLine));
            OnPropertyChanged(nameof(HasMetaStatus));
        }
    }
    public string MetaLine => MetaStatus.TrimStart(' ', '·');
    public bool HasMetaStatus => MetaStatus.Length > 0;
    /// <summary>A callout's one action: "Set up AI…", "Sign-in help" or "Retry"; empty for none.</summary>
    public string Action { get => action; set { if (SetProperty(ref action, value)) { OnPropertyChanged(nameof(HasAction)); OnPropertyChanged(nameof(CanContinueFind)); } } }
    /// <summary>The Full take row offers Cancel while its video transcribes (design §3.4).</summary>
    public bool ShowsCancel { get => showsCancel; set => SetProperty(ref showsCancel, value); }
    public string CancelName { get => cancelName; set => SetProperty(ref cancelName, value); }
    /// <summary>Display number of a clip or suggestion; never stored (design §2).</summary>
    public string Number { get => number; set { if (SetProperty(ref number, value)) { OnPropertyChanged(nameof(KeepName)); OnPropertyChanged(nameof(DismissName)); OnPropertyChanged(nameof(RewriteName)); OnPropertyChanged(nameof(RewriteHelp)); } } }
    /// <summary>A suggestion's Keep and Dismiss buttons: "Keep suggested clip 5", "Dismiss suggested clip 5".</summary>
    public string KeepName => $"Keep suggested clip {Number}";
    public string DismissName => $"Dismiss suggested clip {Number}";
    public string RewriteName => $"Rewrite Clip {Number}";
    public string RewriteHelp => $"{RewriteName} (Ctrl+R)";
    public bool CanRewrite { get => canRewrite; set { if (SetProperty(ref canRewrite, value)) OnPropertyChanged(nameof(ShowsRewrite)); } }
    public bool ShowsRewrite => CanRewrite || HasBadge || RecordingVoiceReason.Length > 0;
    public string RecordingVoiceReason
    {
        get => recordingVoiceReason;
        set { if (SetProperty(ref recordingVoiceReason, value)) OnPropertyChanged(nameof(ShowsRewrite)); }
    }
    /// <summary>✦ Make it postable on the row: "✦ Make it postable · up to $0.42" (design §6.7); the row ✦ and the first menu item.</summary>
    public string MakeItName { get => makeItName; set { if (SetProperty(ref makeItName, value)) OnPropertyChanged(nameof(MakeItHint)); } }
    public string MakeItHint => RecordingActionReason.Length == 0 ? MakeItName : RecordingActionReason;
    public bool CanMakeIt { get => canMakeIt; set { if (SetProperty(ref canMakeIt, value)) OnPropertyChanged(nameof(ShowsMakeIt)); } }
    public bool ShowsMakeIt => CanMakeIt || Edits && RecordingActionReason.Length > 0;
    public string RecordingActionReason
    {
        get => recordingActionReason;
        set
        {
            if (!SetProperty(ref recordingActionReason, value)) return;
            OnPropertyChanged(nameof(ShowsMakeIt));
            OnPropertyChanged(nameof(CanExportClip));
            OnPropertyChanged(nameof(MakeItHint));
        }
    }
    public bool CanExportClip => Edits && RecordingActionReason.Length == 0;
    /// <summary>A kept clip row's ⋯ "Ask Claude…" (design §6.8): asks about the whole clip.</summary>
    public bool CanAskClaude { get => canAskClaude; set => SetProperty(ref canAskClaude, value); }
    /// <summary>The Suggested header's "✦ Make top 3 postable".</summary>
    public string MakeTopName { get => makeTopName; set => SetProperty(ref makeTopName, value); }
    public bool ShowsMakeTop { get => showsMakeTop; set => SetProperty(ref showsMakeTop, value); }
    public bool IsSelected { get => isSelected; set { if (SetProperty(ref isSelected, value)) RefreshActions(); } }
    public bool IsPointerOver { get => isPointerOver; set { if (SetProperty(ref isPointerOver, value)) RefreshActions(); } }
    /// <summary>✦ Rewrite and ⋯ More: on the selected or hovered clip or suggestion row (a suggestion keeps ✓ and ✕ too).</summary>
    public bool ShowsActions => Kind is SidebarKind.Clip or SidebarKind.Suggestion && (IsSelected || IsPointerOver);
    public bool ShowsDuration => HasBadge || !ShowsActions;
    private void RefreshActions()
    {
        OnPropertyChanged(nameof(ShowsActions));
        OnPropertyChanged(nameof(ShowsDuration));
    }
    public string AccessibleName { get => accessibleName; set => SetProperty(ref accessibleName, value); }
    public string ToolTip { get => toolTip; set { if (SetProperty(ref toolTip, value)) OnPropertyChanged(nameof(StripDescription)); } }
    /// <summary>The row's clip is the active clip: its badge takes the accent fill.</summary>
    public bool IsActive { get => isActive; set { if (SetProperty(ref isActive, value)) OnPropertyChanged(nameof(IsNeutral)); } }
    public bool IsNeutral => !isActive;
    public bool IsEnabled { get => isEnabled; set => SetProperty(ref isEnabled, value); }
    public bool IsLlmBusy { get => isLlmBusy; set => SetProperty(ref isLlmBusy, value); }
    /// <summary>Whether the row's commands act on the open project: Keep, Dismiss, Rename, Remove, Export clip…, Keep all and
    /// Find clips…. False while Home shows, where the project's rows only navigate, because the editor they would act on
    /// is hidden (design §2). The window disables the commands and ignores any key that still reaches them.</summary>
    public bool Edits { get => edits; set { if (SetProperty(ref edits, value)) { OnPropertyChanged(nameof(ShowsRetry)); OnPropertyChanged(nameof(CanExportClip)); OnPropertyChanged(nameof(ShowsMakeIt)); OnPropertyChanged(nameof(CanRemove)); } } }
    /// <summary>Why Remove or Dismiss has to wait, or null: on a clip the chat still proposes, they are the chat's decisions
    /// and wait while a turn can publish (#114 K5).</summary>
    public string? RemoveReason { get => removeReason; set { if (SetProperty(ref removeReason, value)) OnPropertyChanged(nameof(CanRemove)); } }
    public bool CanRemove => Edits && RemoveReason is null;
    /// <summary>The row's thumbnail: the take's or clip's frame, else its caption card (design §5.4).</summary>
    public MediaTile? Media { get => media; set => SetProperty(ref media, value); }
    /// <summary>The Suggested header offers Keep all from two suggestions up.</summary>
    public bool ShowsKeepAll { get => showsKeepAll; set => SetProperty(ref showsKeepAll, value); }
    public bool HasAction => Action.Length > 0;
    public bool CanContinueFind => Action == ClipCallouts.TranscribeAgain;
    private string? spotAction;
    public string? SpotAction { get => spotAction; set { if (SetProperty(ref spotAction, value)) OnPropertyChanged(nameof(HasSpotAction)); } }
    public bool HasSpotAction => SpotAction is not null;
    private string? localSpotAction;
    public string? LocalSpotAction { get => localSpotAction; set { if (SetProperty(ref localSpotAction, value)) { OnPropertyChanged(nameof(HasSpotEngineChoices)); OnPropertyChanged(nameof(CanRetrySpots)); } } }
    private string? paidSpotAction;
    public string? PaidSpotAction { get => paidSpotAction; set => SetProperty(ref paidSpotAction, value); }
    public bool HasSpotEngineChoices => LocalSpotAction is not null;
    public bool CanRetrySpots => !HasSpotEngineChoices;
    public override string ToString() => AccessibleName.Length > 0 ? AccessibleName : Title;
}

/// <summary>Builds the window's sidebar: Home, the open project's section and, on Home, Recent; design §2 and §3.4.</summary>
public sealed class ShellViewModel
{
    internal WorkspaceVariant WorkspaceVariant { get; private set; }
    internal void SetWorkspaceVariant(WorkspaceVariant variant) => WorkspaceVariant = variant;

    internal IReadOnlyList<ShellCommand> LayoutCommands(Action<WorkspaceVariant> select) =>
        Enum.GetValues<WorkspaceVariant>().Select(variant => new ShellCommand("view.layout." + variant.SettingValue(),
            variant.Title(), "", () => true, () => select(variant), Checked: () => WorkspaceVariant == variant)).ToArray();

    public const int RecentLimit = 12;
    private readonly Dictionary<string, SidebarRow> known = new(StringComparer.Ordinal);
    public ObservableCollection<SidebarRow> Rows { get; } = [];
    public ObservableCollection<SidebarRow> ProjectRows { get; } = [];
    public ObservableCollection<SidebarRow> ClipStripRows { get; } = [];
    public ObservableCollection<SidebarRow> ClipToolRows { get; } = [];
    public SidebarRow Home => Row(SidebarKind.Home, "home");
    /// <summary>The connector's group suggestion row: under the Project row on Home, under the open project's Recent row in the editor.</summary>
    public const string GroupOfferKey = "action:groupOffer";
    /// <summary>Set by the window when the connector suggests a group for the open project; the next <see cref="Update"/> shows it.</summary>
    public ShelfGroupOffer? GroupOffer { get; set; }

    private SidebarRow? OfferRow()
    {
        if (GroupOffer is not { } offer) return null;
        var row = Row(SidebarKind.Action, GroupOfferKey);
        row.Title = $"Add to {offer.Name}";
        row.Detail = "";
        row.IsEnabled = !offer.IsMember;
        row.ToolTip = offer.IsMember ? "This project is already in the group." : "Suggested group";
        row.AccessibleName = row.Title;
        return row;
    }
    private string? activePath;
    internal IReadOnlyList<RecentProject> ReviewWaiting { get; private set; } = [];
    internal int ActivityCount { get; private set; }
    internal bool ActivityVisible { get; private set; }

    internal void UpdateProjects(AppSettings settings, bool showingHome, IEnumerable<RecentProject> projects,
        ProjectSummaryStore store, ProjectActivityLive? live, string query, IEnumerable<ShelfMembership> groups)
    {
        ActivityVisible = ShelfView.Read(settings) == ProjectsPanelViewMode.Activity;
        var all = projects.ToArray();
        foreach (var item in all)
        {
            var id = item.GroupReference.Id;
            var summary = live?.Summary.ProjectId == id ? live.Summary : store.Projects.GetValueOrDefault(id);
            if (summary?.LastOpenedAt is { } opened) item.LastOpenedAt = opened;
            item.NeedsReview = summary?.PendingDecisionCount > 0;
            item.ActivityStatus = !ActivityVisible ? null : summary?.LastExportState == ProjectJobState.Failed ? "Export failed"
                : summary?.LastTranscriptionState == ProjectJobState.Failed ? "Transcription failed" : null;
        }
        ReviewWaiting = !showingHome || ActivityVisible ? [] : all.Where(item => item.NeedsReview && item.ShelfFile == ShelfFileState.Available && item.IsLoaded)
            .DistinctBy(item => item.GroupReference.Id, StringComparer.Ordinal)
            .OrderByDescending(item => item.GroupReference.Id == live?.Summary.ProjectId)
            .ThenByDescending(item => item.LastOpenedAt ?? store.Projects.GetValueOrDefault(item.GroupReference.Id)?.LastModifiedAt).ToArray();
        if (!ActivityVisible) return;
        if (!string.IsNullOrWhiteSpace(query))
        {
            var candidates = all.Select(item => new ShelfCandidate(item.GroupReference.Id, item.Path, item.Title)).ToArray();
            all = ShelfSearch.Match(query, candidates, groups).Select(hit => all[hit.Index]).ToArray();
        }
        all = all.DistinctBy(item => item.GroupReference.Id, StringComparer.Ordinal).ToArray();
        var models = all.ToDictionary(item => item.GroupReference.Id, StringComparer.Ordinal);
        var references = all.Select(item => new ShelfReference(item.GroupReference.Id, item.Path)).ToArray();
        var input = new ShelfInput(references.FirstOrDefault(item => item.Id == live?.Summary.ProjectId), references, null, [], [], true);
        var snapshots = store.Projects.Values.ToList();
        foreach (var item in all.Where(item => item.Transcribing && item.GroupReference.Id != live?.Summary.ProjectId))
        {
            var id = item.GroupReference.Id;
            var saved = store.Projects.GetValueOrDefault(id) ?? new ProjectSummary(id, item.Title, 0, 0, 0, 0,
                DateTimeOffset.MinValue, ProjectJobState.None, ProjectJobState.None, false, item.LastOpenedAt);
            snapshots.Add(saved with { LastTranscriptionState = ProjectJobState.Unfinished });
        }
        var lanes = ProjectActivityProjection.Project(input, snapshots, live, models.ToDictionary(pair => pair.Key, pair => pair.Value.ShelfFile));
        ActivityCount = references.Length;
        var next = new List<SidebarRow> { Home };
        foreach (var lane in lanes)
        {
            var (key, title) = lane.Kind switch
            {
                ProjectActivityKind.NeedsYou => ("needsYou", "Needs you"),
                ProjectActivityKind.InProgress => ("inProgress", "In progress"),
                _ => ("ready", "Ready")
            };
            var header = Row(SidebarKind.ActivityHeader, "ui.explorer.activity." + key);
            header.Title = title.ToUpperInvariant();
            header.Detail = lane.Rows.Count.ToString(System.Globalization.CultureInfo.InvariantCulture);
            header.AccessibleName = $"{title}, {header.Detail}";
            header.IsExpanded = ShelfExpansion.Read(settings, header.Key, true);
            next.Add(header);
            if (!header.IsExpanded) continue;
            foreach (var reference in lane.Rows)
            {
                var model = models[reference.Id];
                var row = Row(SidebarKind.ActivityRow, $"explorer.row.activity.{key}.{reference.Id}", recent: model);
                row.Title = model.Title;
                row.AccessibleName = model.ShelfAccessibleName;
                next.Add(row);
            }
        }
        ReconcileRows(ProjectRows, next);
    }
    public SidebarRow? PaneRow(bool showingHome, string? openProjectId, string? path = null) => showingHome ? Home
        : openProjectId is null ? null
        : ActivityVisible ? ProjectRows.FirstOrDefault(row => row.Kind == SidebarKind.ActivityRow && row.Recent?.GroupReference.Id == openProjectId)
        : ProjectRows.FirstOrDefault(row => row.Kind == SidebarKind.Recent && row.Recent is { } recent
            && recent.Import?.Reference.Id == openProjectId && recent.Path.Equals(path ?? activePath, StringComparison.OrdinalIgnoreCase));
    /// <summary>The open take's thumbnail for the Full take row; the window sets it as the frame and card arrive.</summary>
    public MediaTile? TakeMedia { get; set; }
    /// <summary>Clip and suggestion thumbnails by clip id, set by the window as frames and cards arrive.</summary>
    public IReadOnlyDictionary<string, MediaTile> ClipMedia { get; set; } = new Dictionary<string, MediaTile>();
    /// <summary>While Find clips runs: the connector line for the "Finding clips…" row; null otherwise.</summary>
    public string? Finding { get; set; }
    /// <summary>The callout under the sidebar actions, or null.</summary>
    public SidebarCallout? Callout { get; set; }
    /// <summary>The last Find clips run found nothing: the prompt file's message, shown under Suggested with Find clips…
    /// (design §13 "Clips: none found"); null otherwise.</summary>
    public string? NoneFound { get; set; }
    /// <summary>The disabled actions' tooltip and help text while the take has no transcript (design §7.1).</summary>
    public const string TranscribeFirst = "Transcribe the video to select words.";

    /// <summary>The row that shows the editor's current scope: the active clip's row, or Full take.</summary>
    public SidebarRow? ScopeRow(string? activeClipId)
    {
        if (activeClipId is not null)
            foreach (var row in Rows)
                if (row.ClipId == activeClipId) return row;
        return Rows.FirstOrDefault(row => row.Kind == SidebarKind.FullTake);
    }

    /// <summary>Rebuild the rows for this window. Existing rows are updated in place; only added or removed rows change the collection.</summary>
    /// <summary>Recent's header expands and collapses its rows; kept in <c>ui.explorer.recent</c> by the window.</summary>
    public bool RecentExpanded { get; set; } = true;
    internal bool FilteringProjects { get; set; }

    public void Update(EditorViewModel? editor, bool showingHome, IEnumerable<RecentProject> recent, string? openPath, ShelfProjection? shelf = null)
    {
        activePath = openPath;
        var next = new List<SidebarRow>();
        var home = Home;
        home.Title = "Home";
        home.AccessibleName = "Home";
        next.Add(home);
        if (editor is not null)
        {
            next.Add(Row(SidebarKind.Separator, "separator:project"));
            var project = Row(SidebarKind.Project, "project");
            var media = editor.Project.Media.Source;
            project.Title = editor.Title;
            project.Detail = media.AbsolutePath[(media.AbsolutePath.LastIndexOfAny(['\\', '/']) + 1)..];
            project.ToolTip = $"{project.Detail} · {EditorViewModel.Duration(media.DurationSeconds)} source";
            project.AccessibleName = editor.Title;
            next.Add(project);
            if (showingHome && OfferRow() is { } homeOffer) next.Add(homeOffer);
            var full = Row(SidebarKind.FullTake, "full");
            full.Title = "Full take";
            // "Transcribing · 42%" with Cancel while transcribing; "Not transcribed" without a transcript; else the edited length.
            var transcribing = TakeMedia?.Transcription;
            full.MetaTime = transcribing is null && editor.HasTranscript ? EditorViewModel.Duration(editor.FullTakeDuration) : "";
            full.MetaStatus = transcribing is { } status ? status.Label + status.Percent : editor.HasTranscript ? "" : "Not transcribed";
            full.ShowsCancel = transcribing is not null;
            var fullExport = editor.ExportStatus(null);
            full.ExportState = fullExport.State; full.ExportProgress = fullExport.Progress;
            if (transcribing is null && fullExport.State is ClipExportState.Exported or ClipExportState.Exporting) full.MetaStatus += " · " + fullExport.Label;
            full.CancelName = $"Cancel transcribing {editor.Title}";
            var state = TakeMedia?.Status is MediaStatus.Missing or MediaStatus.Unreadable ? TakeMedia.Spoken
                : editor.Chat?.NeedsYouCount > 0 ? "needs review"
                : transcribing is not null ? TakeMedia?.Spoken
                : fullExport.State == ClipExportState.Exporting ? fullExport.Label : TakeMedia?.Spoken;
            full.AccessibleName = "Full take";
            if (!string.IsNullOrEmpty(state)) full.AccessibleName += ", " + state;
            if (editor.HasTranscript) full.AccessibleName += $", {Spoken(editor.FullTakeDuration)} after cuts";
            else if (transcribing is null) full.AccessibleName += ", not transcribed";
            full.Media = TakeMedia;
            if (fullExport.Label.Length > 0 && fullExport.Label != state) full.AccessibleName += ", " + fullExport.Label;
            if (editor.ContainsAiSpeech())
            {
                full.MetaStatus += " · AI modified";
                full.AccessibleName += ", AI modified";
            }
            full.Edits = !showingHome;
            next.Add(full);
            var active = editor.State?.ActiveClipId;
            var kept = editor.Clips.Where(clip => !IsSuggestion(clip)).ToArray();
            var suggested = editor.Clips.Where(IsSuggestion).ToArray();
            var clipsHeader = Row(SidebarKind.ClipsHeader, "clips");
            clipsHeader.Title = "CLIPS";
            clipsHeader.AccessibleName = "Clips";
            next.Add(clipsHeader);
            if (editor.HasTranscript && editor.Clips.Count == 0 && Finding is null)
            {
                var empty = Row(SidebarKind.Empty, "empty");
                empty.Title = "No clips yet. Select words and press Ctrl+Alt+K.";
                empty.AccessibleName = empty.Title;
                next.Add(empty);
            }
            var number = 0;
            foreach (var clip in kept.Concat(suggested))
            {
                number++;
                var suggestion = IsSuggestion(clip);
                var pending = AgentClipReference.IsPending(editor.Project, clip.Clip);
                var row = Row(suggestion ? SidebarKind.Suggestion : SidebarKind.Clip, (suggestion ? "suggested:" : "clip:") + clip.Id, clip.Id);
                row.Title = clip.Title;
                row.Number = number.ToString(System.Globalization.CultureInfo.InvariantCulture);
                row.MetaTime = EditorViewModel.Duration(clip.DurationSeconds);
                row.RecordingReasons = clip.IsSuggested ? editor.ProposalRecordingReasons(clip.Clip) : [];
                row.Badge = clip.PartsBadge;
                row.MetaStatus = suggestion ? " · Suggested" : "";
                var export = suggestion ? new ExportRowState(ClipExportState.None) : editor.ExportStatus(clip.Id);
                row.ExportState = export.State; row.ExportProgress = export.Progress;
                row.StripState = ClipState(clip.Clip, pending, export.State == ClipExportState.Exported);
                row.KeepReason = showingHome ? "This project can't be edited." : editor.WorkspaceClipKeepReason(clip.Clip);
                row.RemoveReason = showingHome ? null : editor.ChatDecisionReason(clip.Id);
                if (export.State is ClipExportState.Exported or ClipExportState.Exporting) row.MetaStatus += " · " + export.Label;
                // Claude mode's pill while it makes the clip (design §6.7): Ready, Making…, Waiting.
                var claude = editor.ClaudeClipStateFor(clip.Id);
                if (claude is { } pill) row.MetaStatus += " · " + EditorViewModel.ClaudeClipLabel(pill);
                row.AccessibleName = suggestion
                    ? $"Suggested clip {number}, {clip.Title}, {Spoken(clip.DurationSeconds)}"
                    : $"Clip {number}, {clip.Title}, {Spoken(clip.DurationSeconds)}";
                row.ToolTip = clip.ToolTip;
                if (row.HasBadge) row.AccessibleName += ", " + row.Badge;
                if (export.Label.Length > 0) row.AccessibleName += ", " + export.Label;
                if (claude is { } said) row.AccessibleName += ", " + EditorViewModel.ClaudeClipLabel(said);
                var checkLabel = clip.Clip.ListenThrough?.Label ?? "Not checked";
                row.MetaStatus += " · " + checkLabel;
                row.AccessibleName += $", {row.StripStatus}, {checkLabel}";
                if (editor.ContainsAiSpeech(clip.Id))
                {
                    row.MetaStatus += " · AI modified";
                    row.AccessibleName += ", AI modified";
                }
                row.IsActive = clip.Id == active;
                row.Media = ClipMedia.GetValueOrDefault(clip.Id);
                row.Edits = !showingHome;
                var first = editor.Index(clip.Clip.StartWordId);
                var last = editor.Index(clip.Clip.EndWordId);
                // A suggestion's Rewrite keeps it first (MainWindow.RewriteClipClicked), so it offers Rewrite like a kept clip.
                row.RecordingVoiceReason = row.Edits ? editor.RecordingVoiceReason(clip.Id, wholeScope: true) ?? "" : "";
                row.CanRewrite = !row.HasBadge && row.Edits && row.RecordingVoiceReason.Length == 0 && !editor.IsReadOnly && editor.CanFindClips && first >= 0 && last >= first
                    && editor.Words.Skip(first).Take(last - first + 1).Any(word => editor.State?.CutWordIds.Contains(word.Id) != true);
                row.RecordingActionReason = row.Edits ? editor.RecordingRenderReason(clip.Id) ?? "" : "";
                row.CanMakeIt = row.Edits && editor.CanMakeItPostable(clip.Id);
                if (row.ShowsMakeIt) row.MakeItName = editor.MakeItTitle(clip.Id);
                row.CanAskClaude = row.Edits && !suggestion && editor.CanAskClaude;
                if (suggestion && number == kept.Length + 1) next.Add(SuggestedHeader(suggested.Length, showingHome, editor));
                next.Add(row);
            }
            if (Finding is { } connector)
            {
                if (suggested.Length == 0) next.Add(SuggestedHeader(0, showingHome, editor));
                var finding = Row(SidebarKind.Finding, "finding");
                finding.Title = "Finding clips…";
                finding.Detail = connector;
                finding.AccessibleName = $"Finding clips, {connector}";
                next.Add(finding);
            }
            else if (NoneFound is { } message)
            {
                if (suggested.Length == 0) next.Add(SuggestedHeader(0, showingHome, editor));
                var none = Row(SidebarKind.NoneFound, "nonefound");
                none.Title = message;
                none.AccessibleName = message;
                none.Edits = !showingHome && editor.CanFindClips;
                next.Add(none);
            }
            if (!showingHome)
            {
                if (editor.Paragraphs.Count > 0)
                {
                    var outline = Row(SidebarKind.OutlineHeader, "outline");
                    outline.Title = "OUTLINE";
                    outline.Detail = editor.StoryRecordingHeading ?? (editor.IsStoryClip ? $"Clip {editor.Clips.FirstOrDefault(clip => clip.Id == active)?.Number} · {editor.ClipParts.Count} parts" : "");
                    outline.AccessibleName = editor.IsStoryClip ? "Outline, " + outline.Detail : "Transcript outline";
                    next.Add(outline);
                    var parts = editor.ClipParts;
                    var omitted = editor.OmittedRecordingLines.ToLookup(line =>
                        parts.FirstOrDefault(part => part.Part.EndWordId == line.AfterWordId)?.Number ??
                        (parts.FirstOrDefault(part => part.Id == line.BeforePartId)?.Number ?? parts.Count + 1) - 1);
                    void AddOmittedLines(int slot)
                    {
                        foreach (var line in omitted[slot])
                        {
                            var row = Row(SidebarKind.OmittedRecordingLine, $"omitted:{active}:{line.Take.StartWordId}");
                            row.WordIndex = editor.Index(line.Take.StartWordId);
                            var words = editor.Words.Skip(row.WordIndex).Take(editor.Index(line.Take.EndWordId) - row.WordIndex + 1);
                            row.Title = $"{line.Label} · {string.Join(" ", words.Select(editor.DisplayText))}";
                            row.Detail = editor.RecordingUnavailable(line.Take.Key) ?? (editor.CanEditParts ? "" : "Finish the current edit first.");
                            row.IsEnabled = row.Detail.Length == 0;
                            row.AccessibleName = row.Title;
                            next.Add(row);
                        }
                    }
                    if (editor.IsStoryClip)
                    {
                        foreach (var part in parts)
                        {
                            AddOmittedLines(part.Number - 1);
                            var row = Row(SidebarKind.Outline, $"outline:{active}:{part.Id}");
                            row.PartId = part.Id;
                            row.Number = part.Number.ToString(System.Globalization.CultureInfo.InvariantCulture);
                            row.WordIndex = part.First;
                            row.Title = part.Excerpt;
                            row.Detail = part.TakeTime;
                            row.IsActive = editor.SelectedPart?.Id == part.Id;
                            row.Edits = editor.CanRemovePart;
                            row.AccessibleName = $"Part {part.Number} of {editor.ClipParts.Count}, " +
                                (editor.StoryRecordingRegions.Count > 1 ? $"recording {part.Recording?.Label}, " : "") +
                                $"{part.Excerpt}, {(editor.StoryRecordingRegions.Count > 1 ? "recording" : "take")} time {part.TakeTime}" + (row.IsActive ? ", selected" : "");
                            next.Add(row);
                        }
                    }
                    else
                    {
                        if (parts.Count > 0) AddOmittedLines(0);
                        foreach (var paragraph in editor.Paragraphs)
                        {
                            var row = Row(SidebarKind.Outline, "outline:" + editor.Words[paragraph.StartIndex].Id);
                            row.WordIndex = paragraph.StartIndex;
                            row.Title = string.Join(" ", editor.Words.Skip(paragraph.StartIndex).Take(Math.Min(8, paragraph.Count)).Select(editor.DisplayText));
                            row.Detail = paragraph.Timecode;
                            row.AccessibleName = $"Paragraph at {paragraph.Timecode}, {row.Title}";
                            next.Add(row);
                        }
                    }
                    AddOmittedLines(parts.Count);
                }
                if (editor.ActiveClip is not null)
                {
                    var add = Row(SidebarKind.Action, "action:add-part");
                    add.Title = "Add Selection as Part";
                    add.IsEnabled = editor.CanAddPart;
                    add.Detail = editor.AddPartHelp;
                    add.ToolTip = add.Detail;
                    add.AccessibleName = add.Detail.Length == 0 ? add.Title : $"{add.Title}, {add.Detail}";
                    next.Add(add);
                }
                if (editor.HasSeveralRecordings || editor.RecordingCompanions.Count > 0)
                {
                    var recordings = Row(SidebarKind.Action, "action:recordings");
                    recordings.AccessibleName = "Outline recordings";
                    next.Add(recordings);
                }
                next.Add(Row(SidebarKind.Separator, "separator:actions"));
                var make = Row(SidebarKind.Action, "action:make");
                make.Title = "New clip from selection";
                make.Detail = "Ctrl+Alt+K";
                make.ToolTip = editor.HasTranscript ? "Make a clip from the selected words (Ctrl+Alt+K)" : TranscribeFirst;
                make.AccessibleName = "New clip from selection";
                make.IsEnabled = editor.HasTranscript && editor.HasSelection && !editor.Busy && !editor.IsLeaving;
                next.Add(make);
                var find = Row(SidebarKind.Action, "action:find");
                find.Title = "Find clips with AI";
                find.Detail = "Ctrl+Shift+K";
                find.ToolTip = editor.HasTranscript ? "Find clips with AI (Ctrl+Shift+K)" : TranscribeFirst;
                find.AccessibleName = "Find clips with AI";
                find.IsEnabled = editor.CanFindClips;
                find.IsLlmBusy = editor.LlmRuns.IsBusy;
                next.Add(find);
                if (Callout is { } callout)
                {
                    var row = Row(SidebarKind.Callout, "callout");
                    row.Title = callout.Title;
                    row.Detail = callout.Message;
                    row.Action = callout.Action;
                    row.SpotAction = row.CanContinueFind ? editor.TranscriptionSpotsAction() : null;
                    var showChoices = row.SpotAction is not null && editor.SpotEngineUnavailable;
                    row.LocalSpotAction = showChoices ? editor.TranscriptionSpotsAction(choice: TranscriptEngine.Whispercpp) : null;
                    row.PaidSpotAction = showChoices ? editor.TranscriptionSpotsAction(choice: TranscriptEngine.Elevenlabs) : null;
                    row.AccessibleName = $"{callout.Title} {callout.Message}".Trim();
                    row.IsEnabled = callout.Action != "Retry" || editor.CanFindClips;
                    next.Add(row);
                }
            }
        }
        var recentProjects = shelf is not null ? Listed(recent, shelf)
            : showingHome ? recent.Where(item => !item.Path.Equals(openPath, StringComparison.OrdinalIgnoreCase)).Take(RecentLimit).ToArray()
            : recent.ToArray();
        if (recentProjects.Length > 0)
        {
            next.Add(Row(SidebarKind.Separator, "separator:recent"));
            // One header system (design.md §3.4): the quiet uppercase label, its count, and a chevron that turns.
            var header = Row(SidebarKind.RecentHeader, "recent");
            header.Title = "RECENT";
            header.Detail = recentProjects.Length.ToString(System.Globalization.CultureInfo.InvariantCulture);
            header.AccessibleName = $"Recent, {recentProjects.Length} {(recentProjects.Length == 1 ? "item" : "items")}";
            header.IsExpanded = RecentExpanded;
            next.Add(header);
            var offered = showingHome;
            foreach (var item in RecentExpanded ? recentProjects : [])
            {
                var row = Row(SidebarKind.Recent, "recent:" + item.Path.ToUpperInvariant(), recent: item);
                row.Title = item.Title;
                row.AccessibleName = item.ShelfAccessibleName;
                next.Add(row);
                if (!offered && openPath is not null && item.Path.Equals(openPath, StringComparison.OrdinalIgnoreCase) && OfferRow() is { } editorOffer)
                {
                    next.Add(editorOffer);
                    offered = true;
                }
            }
            // Recent closed or without the open project: the suggestion still shows, under the Recent header.
            if (!offered && OfferRow() is { } fallback) next.Insert(next.IndexOf(header) + 1, fallback);
        }
        Reconcile(next);
        if (!ActivityVisible) ReconcileRows(ProjectRows, FilteringProjects ? [] : next.Where(row => row.Kind is SidebarKind.Home or SidebarKind.RecentHeader or SidebarKind.Recent || row.Key == GroupOfferKey
            || showingHome && row.Kind is SidebarKind.Project or SidebarKind.FullTake).ToArray());
        ReconcileRows(ClipStripRows, next.Where(row => row.Kind is SidebarKind.Clip or SidebarKind.Suggestion).ToArray());
        ReconcileRows(ClipToolRows, next.Where(row => row.Key != GroupOfferKey && row.Kind is SidebarKind.FullTake or SidebarKind.OutlineHeader or SidebarKind.Outline or SidebarKind.OmittedRecordingLine or SidebarKind.Action
            or SidebarKind.SuggestedHeader or SidebarKind.Empty or SidebarKind.Finding or SidebarKind.NoneFound or SidebarKind.Callout).ToArray());
    }

    /// <summary>Recent in the Library view's order, matched by file: every file once, only Home leaves out the open one, and
    /// groups never thin it (design.md §3.4, the Core's <see cref="ProjectShelf"/>).</summary>
    private static RecentProject[] Listed(IEnumerable<RecentProject> recent, ShelfProjection shelf)
    {
        var byPath = new Dictionary<string, RecentProject>(StringComparer.OrdinalIgnoreCase);
        foreach (var item in recent) byPath.TryAdd(item.Path, item);
        return shelf.Recent.Select(project => project.Path is { } path ? byPath.GetValueOrDefault(path) : null).OfType<RecentProject>().ToArray();
    }

    /// <summary>"Suggested", or "Suggested (N)" with Keep all from two suggestions up (design §3.4); Keep all is disabled on
    /// Home.</summary>
    private SidebarRow SuggestedHeader(int count, bool showingHome, EditorViewModel? editor)
    {
        var header = Row(SidebarKind.SuggestedHeader, "suggested");
        header.Title = count >= 2 ? $"Suggested ({count})" : "Suggested";
        header.AccessibleName = header.Title;
        header.ShowsKeepAll = count >= 2;
        // ✦ Make top N postable (design §6.7): the best suggestions, planned at once, each its own run and undo step.
        header.RecordingActionReason = !showingHome ? editor?.MakeTopRecordingReason ?? "" : "";
        header.CanMakeIt = !showingHome && editor?.CanMakeTopPostable == true;
        header.ShowsMakeTop = count >= 1 && (header.CanMakeIt || header.RecordingActionReason.Length > 0);
        var eligible = editor?.RankedSuggestions.Count(clip => editor.MakeItRecordingReason(clip.Id) is null) ?? count;
        header.MakeTopName = $"✦ Make top {Math.Min(3, eligible > 0 ? eligible : count)} postable";
        header.Edits = !showingHome;
        return header;
    }

    /// <summary>Suggestions are AI clips that are not kept (design §2); manual clips are always kept.</summary>
    internal static ClipStripState ClipState(ClipRange clip, bool pending, bool exported) => clip.ListenThrough?.HasProblems == true ? ClipStripState.NotHoldingTogether
        : pending ? ClipStripState.Pending : exported ? ClipStripState.Exported : ClipStripState.Kept;

    public static bool IsSuggestion(ClipRow clip) => clip.Clip.Origin == Core.Domain.Editing.ClipOrigin.Ai && !clip.Selected;

    /// <summary>Spoken length for accessible names: "20 seconds", "2 minutes 10 seconds".</summary>
    public static string Spoken(double seconds)
    {
        var total = (long)Math.Round(double.IsFinite(seconds) ? Math.Max(0, seconds) : 0, MidpointRounding.AwayFromZero);
        var minutes = total / 60;
        var rest = total % 60;
        var minutePart = minutes == 1 ? "1 minute" : $"{minutes} minutes";
        var secondPart = rest == 1 ? "1 second" : $"{rest} seconds";
        return minutes == 0 ? secondPart : rest == 0 ? minutePart : minutePart + " " + secondPart;
    }

    private SidebarRow Row(SidebarKind kind, string key, string? clipId = null, RecentProject? recent = null)
    {
        if (known.TryGetValue(key, out var row) && row.Kind == kind && ReferenceEquals(row.Recent, recent)) return row;
        row = new SidebarRow(kind, key) { ClipId = clipId, Recent = recent };
        known[key] = row;
        return row;
    }

    private void Reconcile(List<SidebarRow> next)
    {
        var wanted = next.ToHashSet();
        if (ActivityVisible) wanted.UnionWith(ProjectRows);
        ReconcileRows(Rows, next);
        foreach (var key in known.Keys.Where(key => !wanted.Contains(known[key])).ToArray()) known.Remove(key);
    }

    private static void ReconcileRows(ObservableCollection<SidebarRow> rows, IReadOnlyList<SidebarRow> next)
    {
        var wanted = next.ToHashSet();
        for (var index = rows.Count - 1; index >= 0; index--)
            if (!wanted.Contains(rows[index])) rows.RemoveAt(index);
        for (var index = 0; index < next.Count; index++)
        {
            if (index < rows.Count && ReferenceEquals(rows[index], next[index])) continue;
            var current = rows.IndexOf(next[index]);
            if (current >= 0) rows.Move(current, index);
            else rows.Insert(index, next[index]);
        }
    }
}
