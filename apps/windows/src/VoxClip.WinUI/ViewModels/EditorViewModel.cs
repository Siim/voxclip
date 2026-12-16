using System.Collections.ObjectModel;
using System.Globalization;
using CommunityToolkit.Mvvm.ComponentModel;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Project;

namespace VoxClip.App.ViewModels;

public sealed partial class EditorViewModel : ObservableObject
{
    private readonly Func<EditState, EditOperation, EditState> reduce;
    private readonly Func<EditState, EditSummary> summarize;
    private readonly Func<DateTimeOffset> now;
    private sealed record History(EditState? State, Project Project, bool IsDirty, string? ActionName = null,
        Guid? LookSeriesId = null, IReadOnlyList<(MakeItDeferredLook Look, bool Pending)>? DeferredLooks = null, AgentThread? ReplacedThread = null,
        RewriteSession.Finish? RewriteFinish = null);
    private readonly Stack<History> undo = new();
    private readonly Stack<History> redo = new();
    private Project project;
    private (string OriginalContentKey, MediaInfo Media)? importPreview;
    private Project savedProject;
    private string savedJson;
    private readonly object voiceLabEdits = new();
    private bool applyingVoiceLab;
    private EditState? state;
    private string notice = "";
    private bool busy;
    private int selectionAnchor = -1;
    private int selectionEnd = -1;
    private double sourceTime;
    private bool isLeaving;
    private IReadOnlyList<ExportRecord> exportRecords = [];
    private VoxClip.Core.Domain.VoiceLab.VoiceLabLabelPosition voiceLabLabelPosition = VoiceLabSettingsState.LabelPosition(null);
    internal bool SetVoiceLabLabelPosition(VoxClip.Core.Domain.VoiceLab.VoiceLabLabelPosition position)
    {
        if (voiceLabLabelPosition == position) return false;
        voiceLabLabelPosition = position;
        RefreshExportRows();
        return true;
    }
    private readonly Dictionary<string, ExportRowState> exportActivity = new(StringComparer.Ordinal);
    internal event EventHandler? ExportStatesChanged;
    internal void SetExportRecords(IReadOnlyList<ExportRecord> records)
    {
        exportRecords = records;
        RefreshExportRows();
    }
    internal void SetExportActivity(ExportTarget target, ClipExportState state, double? progress = null)
    {
        var key = ExportFingerprint.TargetId(target);
        if (state == ClipExportState.None) exportActivity.Remove(key); else exportActivity[key] = new(state, progress);
        RefreshExportRows();
    }
    internal ExportRowState ExportStatus(string? clipId)
    {
        var key = clipId ?? "full";
        if (exportActivity.TryGetValue(key, out var live)) return live;
        var record = exportRecords.FirstOrDefault(record => record.ProjectId == project.Id && record.TargetId == key);
        if (record is null) return new(ClipExportState.None);
        ExportTarget target = clipId is null ? new ExportTarget.FullEdit() : new ExportTarget.Clip(clipId);
        var renderProject = record.UsesBatchAspect ? ExportDialogRouting.ForBatchAspect(project, record.Aspect) : project;
        return new(record.PlanFingerprint == ExportFingerprint.For(renderProject, target, voiceLabLabelPosition) ? ClipExportState.Exported : ClipExportState.ChangedSinceExport);
    }
    private void RefreshExportRows()
    {
        for (var index = 0; index < Clips.Count; index++)
        {
            var status = ExportStatus(Clips[index].Id);
            Clips[index] = Clips[index] with { ExportState = status.State, ExportProgress = status.Progress };
        }
        ExportStatesChanged?.Invoke(this, EventArgs.Empty);
    }
    public bool IsReadOnly { get; private set; }
    /// <summary>A relink is choosing or confirming a recording. The chat's queued rows show why their × waits (r24 D1).</summary>
    public bool IsRelinking
    {
        get => isRelinking;
        private set
        {
            if (isRelinking == value) return;
            isRelinking = value;
            Chat?.WritabilityChanged();
        }
    }

    internal const string ChatRecordingMissingReason = "Locate the recording to chat. Your edits are all here.";
    internal const string ChatLeavingReason = "This project is closing.";

    /// <summary>Why the chat can't write this project now, or null: the one question every chat action asks (r25 E1). A
    /// project closing or switching, a recording that is missing or can't be read, or a relink still choosing its file. Only
    /// a missing recording pauses the chat; a close or a relink holds new work and stops nothing at once.</summary>
    internal string? ChatWriteReason => isLeaving ? ChatLeavingReason
        : IsReadOnly ? ChatRecordingMissingReason
        : IsRelinking ? AgentChatViewModel.RelinkingQueueReason
        : null;
    private bool isRelinking;
    private bool HasAdditionalSources => project.Media.AdditionalSources is { Count: > 0 };

    public void SetMediaUnavailable(bool unavailable)
    {
        IsReadOnly = unavailable;
        OnPropertyChanged(nameof(IsReadOnly));
        OnPropertyChanged(nameof(CanExport));
        NotifySpokenRetakeUndo();
        // The chat asks the one predicate again, and its × reasons and controls refresh (r25 E1, E5).
        Chat?.WritabilityChanged();
    }

    public async Task<bool> RelinkAsync(IProjectStore store, string projectPath, Func<Task<string?>> choose,
        Func<string, Task<MediaInfo>> probe, Func<Task<bool>> confirm, CancellationToken ct)
    {
        if (Busy || isLeaving || IsRelinking) return false;
        IsRelinking = true;
        Busy = true;
        try
        {
            while (await choose() is { } selected)
            {
                var requiresOriginal = HasAdditionalSources;
                Project relinked;
                if (requiresOriginal)
                {
                    var source = project.Media.Source;
                    var (verified, stamp) = await CheckLocatedRecordingAsync(store, source, selected, ct);
                    ct.ThrowIfCancellationRequested();
                    if (isLeaving || !HasAdditionalSources || project.Media.Source != source) return false;
                    if (verified.Path is not { } original)
                    {
                        RefuseDifferentRecording(source);
                        return false;
                    }
                    await probe(original);
                    if (isLeaving || !HasAdditionalSources || project.Media.Source != source) return false;
                    relinked = project with { Media = project.Media with { Source = source with { AbsolutePath = original, RelativePath = null } } };
                    RememberLocatedRecording(source, original, stamp);
                }
                else
                {
                    var media = await probe(selected);
                    var result = await store.RelinkAsync(project, selected, media, false, ct);
                    if (result.Decision == RelinkDecision.NeedsConfirmation)
                    {
                        if (!await confirm()) continue;
                        result = await store.RelinkAsync(project, selected, media, true, ct);
                    }
                    if (result.Project is not { } replacement)
                    {
                        Notice = "This video's duration doesn't match. Your media and edits are unchanged.";
                        continue;
                    }
                    relinked = replacement;
                }
                await store.SaveAsync(relinked, projectPath, ct);
                if (relinked.Media.Source.ContentKey != project.Media.Source.ContentKey) importPreview = null;
                // The chat's writes made while the relink waited stay (r24 D1, r26 F4): its waiting rows, receipts and stop
                // rows go onto the relinked project, as the chat's own merge takes them, and the page saves the difference.
                project = ChatRowsOnto(relinked, project) ?? relinked with { AgentThread = project.AgentThread };
                MarkSaved(relinked);
                if (requiresOriginal) await RefreshRecordingMediaAsync(store, projectPath, relinked.Media.Source.AbsolutePath, ct);
                SetMediaUnavailable(false);
                Notice = "";
                Refresh();
                return true;
            }
            return false;
        }
        finally { Busy = false; IsRelinking = false; }
    }

    public EditorViewModel(Project project, Func<EditState, EditOperation, EditState>? reduce = null,
        Func<EditState, EditSummary>? summarize = null, Func<DateTimeOffset>? now = null, bool newVideoImport = false)
    {
        this.project = project;
        if (project.PendingSpokenRetakes is { } receipt)
            spokenRetakeReview = (receipt.CommandCount, receipt.CutWordIds.ToHashSet(StringComparer.Ordinal));
        awaitsImportedRetakes = (newVideoImport || project.NeedsFirstTranscription) && project.Transcript is null;
        savedProject = project;
        savedJson = DirtyIdentity(project);
        this.reduce = reduce ?? EditingEngine.Reduce;
        this.summarize = summarize ?? EditingEngine.Summarize;
        this.now = now ?? (() => DateTimeOffset.UtcNow);
        LlmRuns.Changed += (_, _) => { OnPropertyChanged(nameof(Busy)); OnPropertyChanged(nameof(CanFindClips)); OnPropertyChanged(nameof(CanExport)); };
        InitializeState();
        Refresh();
    }

    private void InitializeState()
    {
        state = EditingEngine.FromProject(project);
    }

    public Project Project => project;
    internal void SetImportPreview(string originalContentKey, MediaInfo media) =>
        importPreview = originalContentKey == project.Media.Source.ContentKey ? (originalContentKey, media) : null;
    internal MediaInfo? ImportPreviewFor(Project target) =>
        importPreview is { } preview && preview.OriginalContentKey == target.Media.Source.ContentKey ? preview.Media : null;

    private static string DirtyIdentity(Project snapshot) => System.Text.Json.JsonSerializer.Serialize(
        snapshot with { Edits = snapshot.Edits with { ActiveClipId = null } }, ProjectJsonContext.Default.Project);
    public bool IsDirty => !ReferenceEquals(project, savedProject) && DirtyIdentity(project) != savedJson;
    /// <summary>What the page saves once a relink ends (r24 D1): after a relink, writes that start from its saved file. A
    /// change made while it waited (a queue edit, or one whose autosave Locate held) is marked either way, so it is
    /// written even though the relink's own save is already on disk.</summary>
    internal PendingProjectSave WritesAfterRelink(PendingProjectSave writes, bool relinked)
    {
        if (relinked) writes = new(savedProject, MarkSaved);
        if (IsDirty) writes.Mark(project);
        return writes;
    }
    internal void MarkSaved(Project snapshot)
    {
        savedProject = snapshot;
        savedJson = DirtyIdentity(snapshot);
        OnPropertyChanged(nameof(IsDirty));
    }
    private History CaptureHistory(string? actionName = null, AgentThread? replacedThread = null) => new(state, project, IsDirty, actionName,
        seriesLookHistory?.Id, seriesLookHistory?.Active.Select(look => (look, look.After is null)).ToArray(), replacedThread);
    internal IReadOnlySet<string> VoiceLabAssetReferences(IEnumerable<Project>? otherDocuments = null)
        => new[] { project, savedProject }.Concat(undo.Select(entry => entry.Project)).Concat(redo.Select(entry => entry.Project))
            .Concat(otherDocuments ?? []).SelectMany(VoiceLabAssetRetention.References).ToHashSet(StringComparer.Ordinal);
    internal CaptionDragSession CaptionDrag { get; } = new();
    internal ProjectLlmRuns LlmRuns { get; } = new();
    private int projectWorkHolds;
    internal bool HasProjectWorkInFlight => projectWorkHolds > 0;
    internal Func<Task>? SaveProjectWork { get; set; }
    /// <summary>The project's chat: a restored snapshot keeps running only the turn it still runs (#114 round 7).</summary>
    internal AgentChatViewModel? Chat
    {
        get => chat;
        set
        {
            if (chat is not null)
            {
                chat.Changed -= ChatChanged;
                chat.TranscriptToggled -= TranscriptToggled;
            }
            chat = value;
            if (chat is not null)
            {
                chat.Changed += ChatChanged;
                chat.TranscriptToggled += TranscriptToggled;
            }
        }
    }
    private AgentChatViewModel? chat;
    // The restore warning's InfoBar follows the chat's warning and where the transcript is (r23 C1).
    // Running-turn state also gates Undo, Redo and Keep All and Export (#138).
    private void ChatChanged(object? sender, EventArgs args)
    {
        OnPropertyChanged(nameof(ShowsRestoreWarning));
        OnPropertyChanged(nameof(UndoReason));
        OnPropertyChanged(nameof(RedoReason));
        OnPropertyChanged(nameof(CanUndo));
        OnPropertyChanged(nameof(CanRedo));
        OnPropertyChanged(nameof(PendingExportPublishReason));
    }
    private void TranscriptToggled(object? sender, EventArgs args) => OnPropertyChanged(nameof(ShowsRestoreWarning));
    internal Task SaveProjectWorkAsync() => SaveProjectWork?.Invoke() ?? Task.CompletedTask;

    internal IDisposable? TryHoldProjectWork()
    {
        if (IsLeaving || IsReadOnly) return null;
        projectWorkHolds++;
        return new ProjectWorkHold(this);
    }

    private sealed class ProjectWorkHold(EditorViewModel editor) : IDisposable
    {
        private EditorViewModel? owner = editor;

        public void Dispose()
        {
            if (owner is not { } current) return;
            owner = null;
            current.projectWorkHolds--;
        }
    }

    public bool IsLeaving => isLeaving;
    internal void BeginLeaving()
    {
        CaptionDrag.Cancel();
        CancelEffectRetrack();
        // Leaving takes the focus from an open correction: save its typed text before the project is saved (design §4.2).
        EndCorrection();
        // The leave boundary (r25 E2): before the last save or a path change, while the project can still be written, the
        // chat settles every priced request sent for it from outside, so the save carries any receipt.
        Chat?.SettleCharges();
        isLeaving = true;
        Chat?.WritabilityChanged();
        OnPropertyChanged(nameof(CanFindClips));
        NotifySpokenRetakeUndo();
        Notice = "Saving this project before leaving. Editing is paused.";
        OnPropertyChanged(nameof(CanExport));
    }
    internal void ResumeEditing()
    {
        isLeaving = false;
        Chat?.WritabilityChanged();
        OnPropertyChanged(nameof(CanFindClips));
        NotifySpokenRetakeUndo();
        OnPropertyChanged(nameof(CanExport));
    }
    internal Project ScopedProject(EditState? renderState)
        => ExportRenderInput.ScopedProject(project, renderState);
    internal void RequireLegacyRendering(EditState? renderState)
    {
        var scoped = ScopedProject(renderState);
        VoiceLabProject.RequireLegacyRendering(scoped, scoped.Edits.ActiveClipId is { } id ? VoiceLabOutputScope.Clip(id) : VoiceLabOutputScope.Full);
    }
    public EditState? State => state;
    internal (IReadOnlyList<Pause> Pauses, IReadOnlySet<string> CutIds) TranscriptPauseMarkers =>
        state?.TranscriptPauseMarkers() ?? ([], System.Collections.Immutable.ImmutableHashSet<string>.Empty);
    public string Title => project.Title ?? "Untitled take";
    public IReadOnlyList<TimedWord> Words => state?.Transcript.Words ?? [];
    public int RewriteStart { get; private set; } = -1;
    public int RewriteEnd { get; private set; } = -1;
    public void SetRewriteRange(int first, int last)
    {
        RewriteStart = first;
        RewriteEnd = last;
        SelectionChanged?.Invoke(this, EventArgs.Empty);
    }
    private Project? speechProject;
    private EditState? speechState;
    private IReadOnlyList<TranscriptSpeechWord> speechWords = [];
    internal TranscriptSpeechWord PresentedWord(int index)
    {
        if (!ReferenceEquals(speechProject, project) || !ReferenceEquals(speechState, state))
        {
            speechWords = TranscriptWordDecoration.Speech(project, Words, state?.Corrections);
            speechProject = project;
            speechState = state;
        }
        return index >= 0 && index < speechWords.Count ? speechWords[index] : new("", false, false, false, index);
    }
    internal bool ContainsAiSpeech(string? clipId = null) => VoiceLabDisclosure.Contains(() => ScopedProject(State), clipId, IsReadOnly, voiceLabLabelPosition);
    public ObservableCollection<TranscriptParagraph> Paragraphs { get; } = [];
    public ObservableCollection<ClipRow> Clips { get; } = [];
    public EditSummary Summary { get; private set; } = new(0, 0, 0, 0, false, false, false, true);
    /// <summary>Edited length of the whole take, whatever clip is active; the Full take row's duration.</summary>
    public double FullTakeDuration { get; private set; }
    public bool HasEditorNotice => !string.IsNullOrEmpty(Notice) || pendingPaidSpotRetry is not null;
    public string Notice
    {
        get => notice;
        set
        {
            if (!SetProperty(ref notice, value)) return;
            OnPropertyChanged(nameof(HasEditorNotice));
        }
    }
    public bool Busy { get => busy || LlmRuns.IsBusy; set { if (SetProperty(ref busy, value)) { OnPropertyChanged(nameof(CanFindClips)); OnPropertyChanged(nameof(CanExport)); } } }
    public bool CanFindClips => HasTranscript && !Busy && !IsLeaving;
    public bool HasTranscript => state is not null;
    internal bool HasThinTranscript => TranscriptSpeechQuality.IsThin(Words);
    public bool CanExport => !Busy && !isLeaving && !IsReadOnly && Summary.CanExport && PlaybackRecordingReason is null;
    /// <summary>Why Export can't run for <paramref name="clipId"/>'s scope (null is Full take), or null when it can. The Export
    /// button, Ctrl+E and a clip row's Export clip… share it (delta §3.5).</summary>
    public string? ExportBlocked(bool demo, bool videoUnavailable, string? clipId) =>
        RecordingRenderReason(clipId) ?? EditorLayout.ExportBlocked(demo, videoUnavailable || IsReadOnly, Busy || isLeaving,
            ScopeKeepsWords(clipId), Clips.FirstOrDefault(clip => clip.Id == clipId)?.IsSuggested == true);
    /// <summary>Whether <paramref name="clipId"/>'s scope keeps a word. A clip row's Export clip… names a clip that need not
    /// be active, so a scope other than the active one is summarised on its own. With no transcript there are no clips, and
    /// the Full take exports as it is (design §7.1, §13 "No audio track").</summary>
    private bool ScopeKeepsWords(string? clipId)
    {
        if (state is null) return clipId is null && Summary.CanExport;
        if (clipId == state.ActiveClipId) return Summary.CanExport;
        try { return summarize(state with { ActiveClipId = clipId }).CanExport; }
        catch (VoxClipException) { return false; }
    }
    public string? UndoActionName => undo.TryPeek(out var entry) ? entry.ActionName : null;
    public string? RedoActionName => redo.TryPeek(out var entry) ? entry.ActionName : null;
    public string? UndoReason => Chat?.PublishReason("undo");
    public string? RedoReason => Chat?.PublishReason("redo");
    public bool CanUndo => undo.Count > 0 && UndoReason is null;
    public bool CanRedo => redo.Count > 0 && RedoReason is null;
    public int SelectionStart => Math.Min(selectionAnchor, selectionEnd);
    public int SelectionEnd => Math.Max(selectionAnchor, selectionEnd);
    /// <summary>The selection's moving end: the word the last arrow key or drag reached, which Shift+arrows extend from.</summary>
    public int SelectionCaret => selectionEnd;
    public bool HasSelection => SelectionStart >= 0 && SelectionEnd < Words.Count;
    public double SourceTime { get => sourceTime; set { if (SetProperty(ref sourceTime, value)) OnPropertyChanged(nameof(TimeLabel)); } }
    private (Project Project, TimelineSeek Seek)? pendingShowCutsSeek;
    internal bool PreviewMatchesCurrentClip(Project? previewProject) =>
        previewProject is not null && (ReferenceEquals(previewProject, Project) ||
            (previewProject.Edits.ActiveClipId == Project.Edits.ActiveClipId &&
             AgentChatSession.ClipInputsMatch(previewProject, Project, Project.Edits.ActiveClipId)));
    private TimelineSeek? PendingShowCutsSeek => pendingShowCutsSeek is { } pending && PreviewMatchesCurrentClip(pending.Project) ? pending.Seek : null;
    internal double? ShowCutsPlayhead => PendingShowCutsSeek?.ShowCutsPosition;
    internal double? TimelineEditedTime { get; private set; }
    internal double StoryPlayhead(TimelineStory story, bool edited) => story.Playhead(SourceTime, edited, TimelineEditedTime, ShowCutsPlayhead);
    internal void CancelShowCutsSeek() => pendingShowCutsSeek = null;
    internal void BeginTimelineSeek(TimelineSeek seek)
    {
        pendingShowCutsSeek = seek.ShowCutsPosition is not null ? (Project, seek) : null;
        TimelineEditedTime = seek.Edited;
        SourceTime = seek.Source;
    }
    internal double? ResolveShowCutsSeek(TimelineSeek seek, TimelineStory story, Project? previewProject) =>
        !IsStoryClip || !PreviewMatchesCurrentClip(previewProject) ? null : ResolveShowCutsSeek(seek, story);
    internal double? ResolveShowCutsSeek(TimelineSeek seek, TimelineStory story)
    {
        if (!ReferenceEquals(PendingShowCutsSeek, seek) || seek.ShowCutsPosition is not { } position || story.PreviewClock is not { } clock)
            return null;
        if (seek.Edited != double.PositiveInfinity && Math.Abs(story.SourceAt(position, false) - seek.Source) > 1 / clock.SampleRate)
            return null;
        return story.PreviewSeekTime(seek);
    }
    internal async Task RunTimelineSeekAsync(TimelineSeek seek, Func<Task> prepare, Func<Task<double?>> seekPreview)
    {
        try
        {
            await prepare();
            if (seek.ShowCutsPosition is not null && !ReferenceEquals(PendingShowCutsSeek, seek)) return;
            var edited = await seekPreview();
            if (edited is not null && ReferenceEquals(PendingShowCutsSeek, seek)) TimelineEditedTime = edited;
        }
        finally
        {
            if (ReferenceEquals(pendingShowCutsSeek?.Seek, seek)) CancelShowCutsSeek();
        }
    }
    internal bool TrySetPreviewPosition(double source, double edited)
    {
        if (PendingShowCutsSeek is not null) return false;
        TimelineEditedTime = edited;
        SourceTime = source;
        return true;
    }
    public string TimeLabel => Timecode(SourceTime);
    public string FillerLabel => $"Cut fillers ({Summary.FillerCount})";
    /// <summary>The command row's second line for the selected row (delta §3.5): "2:26 after cuts · 11 cuts",
    /// "Clip 2 · 0:20 after cuts · 2 cuts" or "Clip 3 · 0:19 · No cuts yet".</summary>
    public string SummaryLine { get; private set; } = "";
    /// <summary>"{source} source · {w} words cut in {r} places · {p} pauses cut", for the same scope.</summary>
    public string SummaryTooltip { get; private set; } = "";
    /// <summary>Manual clips and kept AI clips, numbered 1…n; Export's "Selected clips" exports these (ADR-R29).</summary>
    public IReadOnlyList<ClipRow> KeptClips => Clips.Where(clip => !clip.IsSuggested).ToArray();
    /// <summary>AI clips not kept yet, numbered after the kept ones.</summary>
    public IReadOnlyList<ClipRow> SuggestedClips => Clips.Where(clip => clip.IsSuggested).ToArray();
    public string SelectionText => HasSelection ? string.Join(" ", Words.Skip(SelectionStart).Take(SelectionEnd - SelectionStart + 1).Select(DisplayText)) : "";
    public event EventHandler? Changed;
    public event EventHandler? SaveRequested;
    public event EventHandler? SelectionChanged;
    internal long RewriteSelectionRevision { get; private set; }
    internal void RewriteCaretChanged() => RewriteSelectionRevision++;
    public event EventHandler<string>? Announcement;
    /// <summary>Tells Narrator what a Rewrite step did, as the editor's own commands do.</summary>
    internal void Announce(string text) => Announcement?.Invoke(this, text);

    public void Select(int index, bool extend = false)
    {
        if (Words.Count == 0) return;
        var previousSelection = (SelectionStart, SelectionEnd);
        index = Math.Clamp(index, 0, Words.Count - 1);
        // A word selection replaces the timeline's exact range (issue #41).
        DropExactRange();
        TimelineRangeMessage = null;
        if (!extend || selectionAnchor < 0) selectionAnchor = index;
        selectionEnd = index;
        RewriteSelectionRevision++;
        SourceTime = Words[index].Start;
        // Changing the selection ends an open inline correction, as a click elsewhere ends an inline rename (design §4.2).
        if (CorrectionWordId is not null && previousSelection != (SelectionStart, SelectionEnd)) EndCorrection();
        OnPropertyChanged(nameof(HasSelection));
        OnPropertyChanged(nameof(SelectionText));
        SelectionChanged?.Invoke(this, EventArgs.Empty);
    }

    internal void ClearSelection()
    {
        // An item selection clears the exact range too, words under it or not (issue #41).
        var hadRange = DropExactRange();
        if (!HasSelection && !hadRange) return;
        TimelineRangeMessage = null;
        selectionAnchor = -1;
        selectionEnd = -1;
        RewriteSelectionRevision++;
        if (CorrectionWordId is not null) EndCorrection();
        OnPropertyChanged(nameof(HasSelection));
        OnPropertyChanged(nameof(SelectionText));
        SelectionChanged?.Invoke(this, EventArgs.Empty);
    }
    /// <summary>← / → move the caret one word; with Shift they extend the selection from its moving end (design §11.2). With
    /// nothing selected, the first arrow selects the first word.</summary>
    public void Step(int delta, bool extend = false) => Select(HasSelection ? selectionEnd + delta : 0, extend);

    public bool Apply(EditOperation operation)
    {
        if (operation is EditOperation.SetActiveClip scope) return !IsReadOnly && SetScope(scope.Id);
        if (!ApplyBatch([operation], null, operation switch
            {
                EditOperation.Correct => "Correct spelling", EditOperation.CutSelection => "Cut selection",
                EditOperation.RestoreSelection => "Restore selection", EditOperation.RenameClip => "Rename clip",
                EditOperation.SetClipParts => "Edit clip parts", _ => "Edit transcript or clip"
            })) return false;
        Announcement?.Invoke(this, operation is EditOperation.RestoreCuts ? "Restored all cuts, corrections kept" : SummaryLine);
        return true;
    }

    internal bool IsScopeChange { get; private set; }
    internal bool PreviewUpdateNeeded { get; private set; } = true;
    internal long PreviewRequestRevision { get; private set; }

    /// <summary>Preview builds discarded in a row because the open clip's render inputs changed while they built. At the
    /// limit the run installs the latest complete build and returns; the page builds once more as its own operation
    /// (Mac <c>previewInputRetryLimit</c>).</summary>
    internal const int PreviewInputRetryLimit = 3;

    /// <summary>How a preview install run ended: cancelled or taken over by a newer request, installed, or installed a
    /// build that was already stale after the retry limit, so one more build is due.</summary>
    internal enum PreviewInstall { Cancelled, Installed, InstalledStale }

    /// <summary>Builds and installs the open clip's preview. A build goes stale only when the open clip's render inputs
    /// changed while it built (another clip's save leaves them as they were), or on any change when
    /// <paramref name="anyChangeIsStale"/> says so (the Before comparison, which also depends on the pending turns).
    /// A newer preview request takes over.</summary>
    internal async Task<PreviewInstall> RunPreviewInstallLoopAsync<TSnapshot>(
        Func<bool> cancelled,
        Func<Project, Task<TSnapshot>> buildSnapshot,
        Func<Project, TSnapshot, Task> installSnapshot,
        Func<bool>? anyChangeIsStale = null)
    {
        var retries = 0;
        while (!cancelled())
        {
            var capturedProject = project;
            var capturedRevision = PreviewRequestRevision;
            var snapshot = await buildSnapshot(capturedProject);
            if (cancelled()) return PreviewInstall.Cancelled;
            if (!ReferenceEquals(capturedProject, project))
            {
                if (capturedRevision != PreviewRequestRevision) return PreviewInstall.Cancelled;
                if (anyChangeIsStale?.Invoke() == true || !PreviewMatchesCurrentClip(capturedProject))
                {
                    if (retries < PreviewInputRetryLimit) { retries++; continue; }
                    // Bounded: install the latest complete build and return, so the caller releases the preview lock
                    // before the one extra build.
                    await installSnapshot(capturedProject, snapshot);
                    return PreviewInstall.InstalledStale;
                }
            }
            await installSnapshot(capturedProject, snapshot);
            return PreviewInstall.Installed;
        }
        return PreviewInstall.Cancelled;
    }
    public bool SetScope(string? clipId)
    {
        if (isLeaving || state is null || state.ActiveClipId == clipId || clipId is not null && !state.Clips.Any(clip => clip.Id == clipId)) return false;
        CaptionDrag.Cancel();
        selectedPartId = null;
        recordingView = null;
        partPickKey = null;
        state = state with { ActiveClipId = clipId };
        project = project with { Edits = project.Edits with { ActiveClipId = clipId } };
        IsScopeChange = true;
        try { Refresh(); }
        finally { IsScopeChange = false; }
        return true;
    }

    /// <summary>Reduce the operations one after another from the current state as one undo step, then sync and refresh once.</summary>
    public bool ApplyBatch(IEnumerable<EditOperation> operations) => ApplyBatch(operations, null);

    private bool ApplyBatch(IEnumerable<EditOperation> operations, string? actionName, string handEdit = "Edit transcript or clip", string? clipProposal = null)
    {
        if (isLeaving || IsReadOnly || state is null) return false;
        try
        {
            var next = state;
            foreach (var operation in operations)
                next = operation is EditOperation.SetClipParts
                    ? EditingEngine.Reduce(next, operation, project)
                    : reduce(next, operation);
            if (next == state) return false;
            var synced = ProjectWithEdits(next);
            if (!ReferenceEquals(next.Transcript, state.Transcript)) synced = synced with { Transcript = next.Transcript };
            var seated = CommittingCutEdges(project, synced);
            var result = LogHandEdit(seated, actionName ?? handEdit, synced.ModifiedAt);
            if (clipProposal is not null)
                result = AgentClipReference.RecordProposal(result, project, clipProposal, ClaudeModeOn ? AgentMode.Claude : AgentMode.Propose);
            CaptionDrag.Cancel();
            PushHistory(actionName, ReferenceEquals(result.AgentThread, project.AgentThread) ? null : result.AgentThread);
            state = ReferenceEquals(seated, synced) ? next : next with { CutEdges = seated.Edits.CutEdges ?? ReadOnlyDictionary<string, double>.Empty };
            project = result;
            Refresh();
            return true;
        }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            Notice = UiError.Message(exception, "Editing");
            return false;
        }
    }

    internal Project ProjectWithLocalOperations(Project snapshot, IReadOnlyList<EditOperation> operations)
    {
        var local = EditingEngine.FromProject(snapshot) ?? throw new VoiceLabProjectException(VoiceLabProjectErrorCode.InvalidScope);
        foreach (var operation in operations) local = reduce(local, operation);
        return EditingEngine.ApplyToProject(snapshot, local);
    }
    public bool ApplyVoiceLab(IReadOnlyList<VoiceLabSegment> segments, IReadOnlyList<VoiceLabAsset> assets, VoiceLabVoiceReference? voice,
        VoiceLabOutputScope scope, string actionName, Project? expectedProject = null, IReadOnlyList<EditOperation>? localOperations = null,
        IReadOnlyDictionary<string, IReadOnlyList<VoiceLabRateSample>>? speakingRateSamples = null)
        => ApplyVoiceLabCore(new VoiceLabEditCommand.AcceptAll(segments, assets, voice), expectedProject, localOperations, scope, actionName, speakingRateSamples);
    public bool ApplyVoiceLab(VoiceLabEditCommand command, Project? expectedProject = null, IReadOnlyList<EditOperation>? localOperations = null)
    {
        if (command is VoiceLabEditCommand.AcceptAll) return false;
        return ApplyVoiceLabCore(command, expectedProject, localOperations, project.Edits.ActiveClipId is { } clipId ? VoiceLabOutputScope.Clip(clipId) : VoiceLabOutputScope.Full, null);
    }
    private bool ApplyVoiceLabCore(VoiceLabEditCommand command, Project? expectedProject, IReadOnlyList<EditOperation>? localOperations,
        VoiceLabOutputScope scope, string? actionName, IReadOnlyDictionary<string, IReadOnlyList<VoiceLabRateSample>>? speakingRateSamples = null)
    {
        if (!Monitor.TryEnter(voiceLabEdits)) return false;
        try
        {
            if (applyingVoiceLab || isLeaving || IsReadOnly || Busy || state is null) return false;
            if (localOperations is { Count: > 0 } && command is not (VoiceLabEditCommand.Accept or VoiceLabEditCommand.AcceptAll or
                VoiceLabEditCommand.AcceptWholeClip or VoiceLabEditCommand.AcceptWholeClipVoice)) return false;
            var snapshot = expectedProject ?? project;
            if (!ReferenceEquals(snapshot, project)) return false;
            applyingVoiceLab = true;
            try
            {
                var acceptedAssets = command switch { VoiceLabEditCommand.Accept accept => accept.Assets, VoiceLabEditCommand.AcceptAll accept => accept.Assets,
                    VoiceLabEditCommand.AcceptWholeClip whole => whole.Voice.Assets, VoiceLabEditCommand.AcceptWholeClipVoice whole => whole.Voice.Assets, _ => [] };
                foreach (var asset in acceptedAssets)
                        if (undo.Concat(redo).SelectMany(entry => entry.Project.VoiceLab.Assets ?? [])
                            .Any(retained => retained.Id == asset.Id && retained != asset))
                            throw new VoiceLabProjectException(VoiceLabProjectErrorCode.InvalidAsset);
                var modifiedAt = now();
                if (modifiedAt <= snapshot.ModifiedAt) modifiedAt = snapshot.ModifiedAt.AddTicks(1);
                var nextState = state;
                foreach (var operation in localOperations ?? []) nextState = reduce(nextState, operation);
                var combined = nextState == state ? snapshot : EditingEngine.ApplyToProject(snapshot, nextState);
                // Speaking-rate calibration measured while reviewing takes is saved with the accepted takes.
                if (speakingRateSamples is not null && command is VoiceLabEditCommand.AcceptAll)
                    combined = combined with { VoiceLab = combined.VoiceLab with { SpeakingRateSamples = speakingRateSamples } };
                var history = new VoiceLabEditHistory(combined, IsDirty);
                var change = command is VoiceLabEditCommand.AcceptAll all
                    ? history.Apply(all.Segments, all.Assets, all.Voice, scope, actionName!, modifiedAt)
                    : history.Apply(command, modifiedAt, scope);
                if (ReferenceEquals(change.Present, combined) && nextState == state) return false;
                CaptionDrag.Cancel();
                if (!ReferenceEquals(project, snapshot) || isLeaving || IsReadOnly || Busy) return false;
                PushHistory(actionName ?? command.ActionName);
                // A local cut accepted with the takes is seated in the same step; the new segments' ranges are frozen.
                var present = CommittingCutEdges(snapshot, change.Present);
                state = ReferenceEquals(present, change.Present) ? nextState
                    : nextState with { CutEdges = present.Edits.CutEdges ?? System.Collections.ObjectModel.ReadOnlyDictionary<string, double>.Empty };
                project = present;
                Refresh();
                Announcement?.Invoke(this, actionName ?? command.ActionName);
                return true;
            }
            finally { applyingVoiceLab = false; }
        }
        catch (Exception exception) when (exception is not OutOfMemoryException)
        {
            Notice = UiError.Message(exception, "Voice Lab");
            return false;
        }
        finally { Monitor.Exit(voiceLabEdits); }
    }

    /// <summary>Whether these takes would be accepted now, without changing anything (Mac <c>EditorModel.acceptsVoiceLab</c>): the same
    /// local operations and project validation as <see cref="ApplyVoiceLab(IReadOnlyList{VoiceLabSegment}, IReadOnlyList{VoiceLabAsset}, VoiceLabVoiceReference?, VoiceLabOutputScope, string, Project?, IReadOnlyList{EditOperation}?, IReadOnlyDictionary{string, IReadOnlyList{VoiceLabRateSample}}?)"/>.</summary>
    internal bool AcceptsVoiceLab(IReadOnlyList<VoiceLabSegment> segments, IReadOnlyList<VoiceLabAsset> assets, VoiceLabVoiceReference? voice,
        VoiceLabOutputScope scope, string actionName, IReadOnlyList<EditOperation>? localOperations = null)
    {
        if (state is null) return false;
        try
        {
            var nextState = state;
            foreach (var operation in localOperations ?? []) nextState = reduce(nextState, operation);
            var combined = nextState == state ? project : EditingEngine.ApplyToProject(project, nextState);
            var modifiedAt = now();
            if (modifiedAt <= project.ModifiedAt) modifiedAt = project.ModifiedAt.AddTicks(1);
            new VoiceLabEditHistory(combined, IsDirty).Apply(segments, assets, voice, scope, actionName, modifiedAt);
            return true;
        }
        catch (Exception exception) when (exception is not OutOfMemoryException) { return false; }
    }

    public void CutSelection(bool restore = false)
    {
        if (NotesMode is not null) return;
        // An exact range cuts nothing yet: the words under it are only its highlight (issue #41).
        if (exactRange is not null) { Announce(TimelineCutRangeReason); return; }
        if (!HasSelection) return;
        var ids = Words.Skip(SelectionStart).Take(SelectionEnd - SelectionStart + 1).Select(word => word.Id).ToList();
        ids.AddRange(TranscriptPauseMarkers.Pauses.Where(pause => pause.AfterIndex >= SelectionStart && pause.AfterIndex < SelectionEnd).Select(pause => pause.Id));
        Apply(restore ? new EditOperation.RestoreSelection(ids) : new EditOperation.CutSelection(ids));
    }

    internal string? WorkspaceEditReason(AgentSuggestions.WorkspaceAction action, bool selection = false)
    {
        if (IsReadOnly || IsLeaving) return "This project isn't editable.";
        if (Busy) return "Wait for the current work to finish.";
        if (!HasTranscript || state is null) return "Transcribe the video first.";
        if (selection && ExactRange is not null) return TimelineCutRangeReason;
        if (action == AgentSuggestions.TightenScope && !selection)
            return Summary.CanCutFillers || Summary.CanTighten ? null : "No fillers or pauses to tighten here.";
        var available = selection ? WorkspaceSelectionEdit(action) is not null : action.Edit switch
        {
            EditOperation.CutFillers => Summary.CanCutFillers,
            EditOperation.TightenPauses => Summary.CanTighten,
            EditOperation.RestoreCuts => Summary.HasEdits,
            _ => false
        };
        if (available) return null;
        return action.Edit switch
        {
            EditOperation.CutFillers => "No uncut fillers here.",
            EditOperation.TightenPauses => "No pauses to tighten here.",
            _ => "No cuts to restore here."
        };
    }

    private EditOperation? WorkspaceSelectionEdit(AgentSuggestions.WorkspaceAction action)
    {
        if (!HasSelection || state is not { } current) return null;
        var words = Words.Skip(SelectionStart).Take(SelectionEnd - SelectionStart + 1);
        bool InSelection(Pause pause) => pause.AfterIndex >= SelectionStart && pause.AfterIndex < SelectionEnd;
        var markers = TranscriptPauseMarkers;
        var ids = action.Edit switch
        {
            EditOperation.CutFillers => words.Where(word => !current.CutWordIds.Contains(word.Id) &&
                EditingAlgorithms.IsFiller(word, current.Corrections.GetValueOrDefault(word.Id))).Select(word => word.Id),
            EditOperation.TightenPauses => current.Pauses.Where(pause => InSelection(pause) && !markers.CutIds.Contains(pause.Id)).Select(pause => pause.Id),
            EditOperation.RestoreCuts => words.Where(word => current.CutWordIds.Contains(word.Id)).Select(word => word.Id)
                .Concat(markers.Pauses.Where(pause => InSelection(pause) && markers.CutIds.Contains(pause.Id)).Select(pause => pause.Id)),
            _ => []
        };
        var targets = ids.ToArray();
        if (targets.Length == 0) return null;
        return action.Edit is EditOperation.RestoreCuts ? new EditOperation.RestoreSelection(targets) : new EditOperation.CutSelection(targets);
    }

    internal bool RunWorkspaceEdit(AgentSuggestions.WorkspaceAction action, bool selection = false)
    {
        if (WorkspaceEditReason(action, selection) is not null) return false;
        if (action == AgentSuggestions.TightenScope)
            return ApplyBatch([new EditOperation.CutFillers(), new EditOperation.TightenPauses()]);
        return (selection ? WorkspaceSelectionEdit(action) : action.Edit) is { } edit && Apply(edit);
    }

    /// <summary>The word whose inline correction field is open (design §4.2), or null.</summary>
    public string? CorrectionWordId { get; private set; }
    /// <summary>The text typed into the open correction field. The field reports every change, so a correction that ends
    /// in the model (a selection change, a transport action, leaving) saves what the user typed.</summary>
    public string CorrectionText { get; set; } = "";
    /// <summary>The inline correction opened or ended.</summary>
    public event EventHandler? CorrectionChanged;

    /// <summary>Open the inline correction on the first selected word, ending any other one first, with the word's text.</summary>
    public bool BeginCorrection()
    {
        EndCorrection();
        if (!HasSelection || isLeaving || IsReadOnly || state is null) return false;
        var word = Words[SelectionStart];
        CorrectionWordId = word.Id;
        CorrectionText = DisplayText(word);
        CorrectionChanged?.Invoke(this, EventArgs.Empty);
        return true;
    }

    /// <summary>Return saves valid text; Tab also opens the next word. Invalid drafts stay open, with their text.</summary>
    public bool SaveCorrection(bool advance = false)
    {
        if (CorrectionWordId is null || SavableCorrection(CorrectionText) is null) return false;
        var previous = SelectionEnd;
        EndCorrection();
        if (advance)
        {
            Select(previous + 1);
            if (SelectionEnd != previous) BeginCorrection();
        }
        return true;
    }

    /// <summary>End the inline correction the way an inline rename ends (design §4.2). Focus leaving the field, a
    /// click elsewhere, a selection change and any transport action keep the typed text when it can be saved; Esc
    /// (<paramref name="keep"/> false), or text that can't be saved, keeps the word's text. Returns whether one was open.</summary>
    public bool EndCorrection(bool keep = true)
    {
        if (CorrectionWordId is not { } id) return false;
        // Cleared first: closing the field moves focus, and the end that focus loss reports must find nothing open.
        CorrectionWordId = null;
        var text = CorrectionText;
        CorrectionText = "";
        CorrectionChanged?.Invoke(this, EventArgs.Empty);
        if (keep && SavableCorrection(text) is not null) Apply(new EditOperation.Correct(id, text));
        return true;
    }

    /// <summary>The trimmed correction, or null when it can't be saved: empty, with a line break, or longer than
    /// <see cref="EditingLimits.MaxCorrectionCodePoints"/> (project.schema.json).</summary>
    internal static string? SavableCorrection(string text)
    {
        var value = EditingAlgorithms.JsTrim(text);
        return value.Length == 0 || text.Any(character => character is '\r' or '\n' or (char)0x2028 or (char)0x2029) ||
            value.EnumerateRunes().Count() > EditingLimits.MaxCorrectionCodePoints ? null : value;
    }

    /// <summary>Make a manual clip from the selection and return its id (design §6.2). The clip is titled with the first seven
    /// words of the selection and becomes the scope in the same undo step, so revealing its row adds no second step and the
    /// announcement is "Clip N made.". When a clip already covers exactly these words, that clip becomes the scope, with no
    /// summary announcement, and the announcement says so instead of adding a duplicate.</summary>
    public string? MakeClip()
    {
        // From an exact range the clip's edges snap to the words it covers (issue #41).
        var range = exactRange is not null ? TimelineRangeClipWords : null;
        if (range is null && !HasSelection) { Notice = "Select words to make a clip. No key or account is needed."; return null; }
        if (isLeaving || IsReadOnly || Busy) return null;
        var (first, last) = range ?? (SelectionStart, SelectionEnd);
        var start = Words[first].Id;
        var end = Words[last].Id;
        if (Clips.FirstOrDefault(clip => clip.Clip.StartWordId == start && clip.Clip.EndWordId == end) is { } existing)
        {
            Notice = "";
            SetScope(existing.Id);
            Announcement?.Invoke(this, $"Clip {Number(existing.Id)} already covers these words.");
            return existing.Id;
        }
        var id = Guid.NewGuid().ToString("N");
        var named = Words.Skip(first).Take(last - first + 1);
        if (range is not null) named = named.Where(word => state?.CutWordIds.Contains(word.Id) != true);
        var title = EditingAlgorithms.ClipTitle(named.Select(DisplayText));
        return Announce(ApplyBatch([new EditOperation.AddClip(new(id, start, end, title, ClipOrigin.Manual, null, null, true)), new EditOperation.SetActiveClip(id)],
            range is null ? null : "Make clip"), () => $"Clip {Number(id)} made.") ? id : null;
    }
    private string? agentChatPublishReason;
    /// <summary>Why the chat's proposals wait: a chat turn that can still publish (#114), or null.</summary>
    internal string? AgentChatPublishReason { get => agentChatPublishReason; set => SetProperty(ref agentChatPublishReason, value); }

    /// <summary>The chat's live pinned rows (running or resuming turns). Every hand edit this editor logs into the chat
    /// history passes them to retention, which never trims them (#112).</summary>
    internal Func<IReadOnlySet<string>>? AgentChatPinnedTurnIds { get; set; }
    private IReadOnlySet<string> AgentChatPinnedTurns => AgentChatPinnedTurnIds?.Invoke() ?? new HashSet<string>(StringComparer.Ordinal);

    // A turn that can still publish holds only the chat's proposals; other suggestions stay keepable (Rewrite and Export keep
    // first) (#114).
    internal string? WorkspaceClipKeepReason(ClipRange clip) => ChatDecisionReason(clip.Id) is { } waiting ? waiting
        : IsReadOnly ? "This project can't be edited."
        : AgentClipReference.IsPending(project, clip) ? null : "This clip is already kept.";

    /// <summary>Keep a suggestion: it becomes the next numbered clip.</summary>
    public bool Keep(string id, bool fromChatCard = false)
    {
        if (project.Edits.Clips.FirstOrDefault(clip => clip.Id == id) is not { } target || RefusesChatDecision(id, fromChatCard) ||
            WorkspaceClipKeepReason(target) is not null) return false;
        if (AgentClipReference.KeepingPendingClip(project, id) is { } kept)
            return DecidingChatClip(id, fromChatCard, () => Announce(ReplaceChatProject(kept, "Keep clip"), () => $"Clip {Number(id)} kept."));
        return DecidingChatClip(id, fromChatCard, () =>
        {
            if (HasSeveralRecordings && state is { } current && current.Clips.Any(clip => clip.Id == id && !clip.Selected))
            {
                var next = reduce(current, new EditOperation.SetClipSelected(id, true));
                return Announce(next != current && ReplaceProject(EditingEngine.ApplyToProject(project, next), "Keep clip"), () => $"Clip {Number(id)} kept.");
            }
            return Announce(ApplyBatch([new EditOperation.SetClipSelected(id, true)]), () => $"Clip {Number(id)} kept.");
        });
    }
    /// <summary>A row's Rewrite or Export (design §3.4): a suggestion is kept first, as one undo step with no prompt, so the
    /// action opens on it exactly as on a kept clip. True when the clip is kept now; false for an unknown clip or a
    /// suggestion this project cannot keep.</summary>
    public bool KeepForRowAction(string id) => Clips.FirstOrDefault(clip => clip.Id == id) is { } row && (!row.IsSuggested || !IsReadOnly && Keep(id));
    /// <summary>Keep every suggestion as one undo step.</summary>
    public bool KeepAll()
    {
        var count = SuggestedClips.Count;
        return Announce(ApplyBatch(SuggestedClips.Select(clip => (EditOperation)new EditOperation.SetClipSelected(clip.Id, true)).ToArray()), () => count == 1 ? "1 clip kept." : $"{count} clips kept.");
    }
    /// <summary>Dismiss a suggestion; its AI result stays cached in the project.</summary>
    public bool Dismiss(string id, bool fromChatCard = false) =>
        DecidingChatClip(id, fromChatCard, () => Announce(ApplyBatch([new EditOperation.RemoveClip(id)]), () => "Suggestion dismissed."));
    public bool Remove(string id, bool fromChatCard = false)
    {
        var number = Number(id);
        return DecidingChatClip(id, fromChatCard, () => Announce(ApplyBatch([new EditOperation.RemoveClip(id)]), () => $"Clip {number} removed."));
    }
    /// <summary>Why a decision on this clip has to wait, or null. A clip action is the chat's decision when it comes from a chat
    /// clip card, whatever its clip, or acts on a clip the chat still proposes, wherever it is made (the sidebar, its menu or
    /// its keys). The chat's decisions wait while a turn can publish (#114 K5). Hand edits and ordinary Find Clips rows never
    /// wait.</summary>
    internal string? ChatDecisionReason(string id, bool fromChatCard = false) =>
        fromChatCard || AgentClipReference.IsPendingChatClip(project, id) ? AgentChatPublishReason : null;
    /// <summary>The chat's decision on a clip, the one place it is made: it waits while a turn can publish, and when it succeeds
    /// the chat's line from before it goes while a reset its own edit posts stays (#114 I5, J4, K4, K5, OM1). Other clip
    /// actions decide as they always did. A row action keeps only a suggestion first, never a chat clip, which is already a
    /// kept row.</summary>
    private bool DecidingChatClip(string id, bool fromChatCard, Func<bool> decision)
    {
        if (!fromChatCard && !AgentClipReference.IsPendingChatClip(project, id)) return decision();
        if (RefusesChatDecision(id, fromChatCard)) return false;
        return Chat is { } chat ? chat.Decide(decision) : decision();
    }
    /// <summary>True when the chat's decision on this clip has to wait, and the editor says why, so a refused menu command or
    /// key is never silent (#114 NW2).</summary>
    private bool RefusesChatDecision(string id, bool fromChatCard)
    {
        if (ChatDecisionReason(id, fromChatCard) is not { } reason) return false;
        Announcement?.Invoke(this, reason);
        return true;
    }
    public bool Rename(string id, string? title) => ApplyBatch([new EditOperation.RenameClip(id, string.IsNullOrWhiteSpace(title) ? null : title.Trim())]);
    /// <summary>Why <see cref="Rename"/> can't take this title, or null: a title is at most 120 code points once trimmed
    /// (project.schema.json), and the reducer would drop a longer one. The rename dialog shows it inline.</summary>
    public static string? ClipTitleProblem(string? title) =>
        title is not null && title.Trim().EnumerateRunes().Count() > EditingLimits.MaxClipTitleCodePoints
            ? $"Use {EditingLimits.MaxClipTitleCodePoints} characters or fewer." : null;
    /// <summary>The clip's display number, never stored (design §2).</summary>
    private string Number(string id) => Clips.FirstOrDefault(clip => clip.Id == id)?.Number.ToString(CultureInfo.InvariantCulture) ?? "";
    /// <summary>Clip commands announce what they did (design §13) instead of the edit summary.</summary>
    private bool Announce(bool applied, Func<string> text)
    {
        if (applied) Announcement?.Invoke(this, text());
        return applied;
    }

    public void Nudge(ClipRow clip, bool start, int delta)
    {
        if (clip.Clip.Parts is not null)
        {
            if (clip.Id == state?.ActiveClipId && SelectedPart is { } part)
                TrimPart(part, start, (start ? part.First : part.Last) + delta);
            return;
        }
        var first = Index(clip.Clip.StartWordId);
        var last = Index(clip.Clip.EndWordId);
        if (start) first = Math.Clamp(first + delta, 0, last);
        else last = Math.Clamp(last + delta, first, Words.Count - 1);
        Apply(new EditOperation.UpdateClip(clip.Id, first, last));
    }

    public void SelectSentence(int index, bool extend = false)
    {
        if (Words.Count == 0) return;
        index = Math.Clamp(index, 0, Words.Count - 1);
        var first = index;
        while (first > 0 && !DisplayText(Words[first - 1]).EndsWithAny(".!?…")) first--;
        var last = index;
        while (last < Words.Count - 1 && !DisplayText(Words[last]).EndsWithAny(".!?…")) last++;
        Select(first, extend); Select(last, true);
    }
    public void MoveSentence(int delta)
    {
        if (Words.Count == 0) return;
        var index = HasSelection ? SelectionStart : 0;
        if (delta < 0)
        {
            index = Math.Max(0, index - 1);
            while (index > 0 && !DisplayText(Words[index - 1]).EndsWithAny(".!?…")) index--;
        }
        else
        {
            while (index < Words.Count - 1 && !DisplayText(Words[index]).EndsWithAny(".!?…")) index++;
            index = Math.Min(Words.Count - 1, index + 1);
        }
        Select(index);
    }
    public void SetClipEdgeAtCaret(bool start)
    {
        if (NotesMode is not null) return;
        if (!HasSelection || state?.ActiveClipId is not { } active || Clips.FirstOrDefault(clip => clip.Id == active) is not { } row) return;
        if (row.Clip.Parts is not null)
        {
            if (SelectedPart is { } part) TrimPart(part, start, start ? SelectionStart : SelectionEnd);
            return;
        }
        var first = start ? SelectionStart : Index(row.Clip.StartWordId);
        var last = start ? Index(row.Clip.EndWordId) : SelectionEnd;
        if (first <= last) Apply(new EditOperation.UpdateClip(row.Id, first, last));
    }
    /// <summary>[ and ] walk the kept clips; suggestions are skipped until kept.</summary>
    public void CycleClip(int delta)
    {
        var kept = KeptClips;
        if (kept.Count == 0) return;
        var active = kept.ToList().FindIndex(clip => clip.Id == state?.ActiveClipId);
        var next = Math.Clamp(active + delta, 0, kept.Count - 1);
        SetScope(kept[next].Id); Select(Index(kept[next].Clip.PlayParts[0].StartWordId));
    }
    public void SetShareCaption(string targetId, string text)
    {
        if (isLeaving) return;
        var captions = new Dictionary<string, string>(project.Share.Captions) { [targetId] = text };
        project = project with { Share = new(captions), ModifiedAt = DateTimeOffset.UtcNow };
        // A post caption changes the project without a model change: the chat's copy follows it, so an answer sees it and a
        // chat update never writes the old caption back (#114 R4).
        Chat?.UpdateProject();
        SaveRequested?.Invoke(this, EventArgs.Empty);
    }

    public void Undo() => MoveHistory(undo, redo);
    internal bool CanUndoTo(Project previous) => undo.TryPeek(out var entry) && ReferenceEquals(entry.Project.Edits, previous.Edits);
    public void Redo() => MoveHistory(redo, undo);
    /// <summary>Why Undo or Redo changed nothing (r17 R4): the chat's history from then, with its queue, can't fit.</summary>
    internal const string RestoreRoomNotice = "There isn’t room to restore this proposal’s undo history. Your chat and edits are unchanged.";

    /// <summary>Whether the chat column is shown, so a chat line that must be seen goes where the creator is looking (r19 W5).
    /// The page sets it.</summary>
    internal bool ChatShown
    {
        get => chatShown;
        set
        {
            if (chatShown == value) return;
            chatShown = value;
            OnPropertyChanged(nameof(ShowsRestoreWarning));
        }
    }
    private bool chatShown = true;

    /// <summary>Undo or Redo changed nothing because the chat from then can't fit (r17 R4). The warning has elements of its
    /// own (r23 C1): the chat's row while its transcript shows, and the editor's restore InfoBar while it is hidden (the chat
    /// column is closed or its Changes tab is up). Each refusal opens it, even after a dismiss, and says it once. It never
    /// touches the editor's notice or the chat's passing line. Without a chat, the editor's InfoBar says it.</summary>
    private void RestoreDidNotFit()
    {
        if (Chat is { } current) current.RestoreDidNotFit(RestoreRoomNotice);
        else
        {
            restoreWarningOpen = true;
            Announce(RestoreRoomNotice);
        }
        // Raised even when it already said so, so an InfoBar the creator closed opens again.
        OnPropertyChanged(nameof(ShowsRestoreWarning));
    }

    private bool TranscriptHidden => !ChatShown || Chat?.ShowChanges == true;

    /// <summary>Whether the editor's restore InfoBar is open: the chat's warning while its transcript is hidden, or, without a
    /// chat, the editor's own (r23 C1).</summary>
    public bool ShowsRestoreWarning => Chat is { } current ? TranscriptHidden && current.RestoreWarningOpen : restoreWarningOpen;
    public string RestoreWarningText => RestoreRoomNotice;
    private bool restoreWarningOpen;

    /// <summary>The creator closed the restore InfoBar: it stays closed, whatever the layout does, until the next refusal.</summary>
    internal void DismissRestoreWarning()
    {
        if (Chat is { } current) current.DismissRestoreWarning();
        else restoreWarningOpen = false;
        OnPropertyChanged(nameof(ShowsRestoreWarning));
    }

    private void MoveHistory(Stack<History> from, Stack<History> to)
    {
        // Final commit check (#138): never restore an earlier project or chat Keep state while a turn can publish.
        if ((ReferenceEquals(from, undo) ? UndoReason : RedoReason) is not null) return;
        if (isLeaving || from.Count == 0 || IsReadOnly && (!ReferenceEquals(from.Peek().State, state) ||
            !ReferenceEquals(from.Peek().Project.VoiceLab, project.VoiceLab))) return;
        var next = from.Peek();
        AgentThread? thread;
        try { thread = RestoreReview(next, project.AgentThread, AgentChatPinnedTurns); }
        catch (AgentTurnException error) when (error.Error == AgentTurnError.ThreadFull)
        {
            RestoreDidNotFit();
            return;
        }
        // A restored snapshot never brings back a live turn: one it holds running is stopped unless a run owns it now (a turn
        // stopped for approval or one Continue can resume stays stopped). Its queued rows are the chat's own, in the chat's
        // order, so a request that ran or was removed never waits again and one still waiting stays (#112).
        if (Chat is { } chat && thread is not null)
        {
            var running = chat.RunningTurnIds;
            if (thread.Turns.Any(turn => turn.State == AgentTurnState.Running && !running.Contains(turn.Id)))
                thread = AgentTurns.RecoveringAfterRelaunch(project with { AgentThread = thread }, running).AgentThread;
            if (chat.QueuedTurnIds is { } queued && thread is not null)
            {
                var current = project.AgentThread?.Turns ?? [];
                var rows = queued.Select(id => current.FirstOrDefault(turn => turn.Id == id)).OfType<AgentTurn>().ToArray();
                if (!thread.Turns.Where(turn => turn.State == AgentTurnState.Queued).Select(turn => turn.Id).SequenceEqual(rows.Select(row => row.Id)))
                    thread = AgentTurns.ReplacingQueuedRows(project with { AgentThread = thread }, rows, project.AgentThread).AgentThread;
            }
        }
        // Receipts for charges that were already made are never discarded (#138).
        if (project.AgentThread is not null)
        {
            var owed = Receipts(project);
            foreach (var item in Receipts(project with { AgentThread = thread })) owed.Remove(item);
            if (owed.Count > 0)
            {
                var withReceipts = project with { AgentThread = thread };
                foreach (var item in owed)
                {
                    var sourceTurnId = project.AgentThread.Turns.FirstOrDefault(turn => turn.Events.Contains(item))?.Id;
                    withReceipts = AgentTurns.RecordCharge(withReceipts, item, sourceTurnId, Chat?.Mode ?? project.AgentThread.Mode);
                }
                thread = withReceipts.AgentThread;
            }
        }
        // The snapshot's rows with the chat's queued rows can pass 200 turns or 2 MiB, so they go through the save's retention
        // pass. One that can't fit isn't restored: the chat, its queue and the edits stay as they are, and the line says why,
        // so the document always saves (r17 R4).
        if (thread is not null && !ReferenceEquals(thread, project.AgentThread))
        {
            try { thread = AgentTurns.RetainCheckpoints(thread, AgentChatPinnedTurns); }
            catch (AgentTurnException error) when (error.Error == AgentTurnError.ThreadFull)
            {
                RestoreDidNotFit();
                return;
            }
        }
        CaptionDrag.Cancel();
        if (undoGroup is not null) undoGroup.Interrupted = true;
        from.Pop();
        var keepRewrite = ReferenceEquals(from, redo) && next.RewriteFinish?.HasChangedOpenReview == true;
        if (ReferenceEquals(from, redo) && !keepRewrite) next.RewriteFinish?.PrepareRedo();
        if (ReferenceEquals(from, undo)) next.RewriteFinish?.PrepareUndo(this, next.Project);
        to.Push(CaptureHistory(next.ActionName, ReferenceEquals(thread, project.AgentThread) ? null : thread) with { RewriteFinish = next.RewriteFinish });
        var restored = next.Project;
        foreach (var (look, pending) in next.DeferredLooks ?? [])
            if (pending && look.After is { } after && look.CanReplay(restored))
                restored = after.SettingOn(look.ClipId, restored);
        state = next.State;
        var sameSource = next.Project.Media.Source.ContentKey == project.Media.Source.ContentKey &&
            next.Project.Media.Source.SizeBytes == project.Media.Source.SizeBytes;
        project = project with { Edits = next.Project.Edits, Captions = next.Project.Captions, ClipStyle = next.Project.ClipStyle, VoiceLab = next.Project.VoiceLab,
            StyleKit = next.Project.StyleKit,
            AgentThread = thread, Notes = next.Project.Notes,
            Transcript = sameSource ? next.Project.Transcript : project.Transcript,
            Media = sameSource ? next.Project.Media with { Source = project.Media.Source } : project.Media,
            ContextDemo = sameSource ? next.Project.ContextDemo : null, MotionCues = sameSource ? next.Project.MotionCues : [],
            Music = next.Project.Music, ClipEffects = next.Project.ClipEffects, ClipControls = restored.ClipControls,
            CaptionTranslations = next.Project.CaptionTranslations, SchemaVersion = restored.SchemaVersion, ModifiedAt = next.Project.ModifiedAt,
            Extensions = RecordingLogChoice.Restore(project.Extensions, next.Project.Extensions) };
        if (thread is not null) project = ProjectSerialization.Framed(project);
        var reviewChanged = false;
        if (seriesLookHistory is { } history)
        {
            var active = next.LookSeriesId == history.Id ? next.DeferredLooks?.Select(entry => entry.Look).ToArray() ?? [] : [];
            foreach (var look in history.Active)
                if (!active.Contains(look)) reviewChanged |= look.UpdateReview?.Invoke(false) == true;
            history.Active.Clear();
            history.Active.AddRange(active);
            foreach (var look in active)
                if (look.After is { } after) reviewChanged |= look.UpdateReview?.Invoke(look.HasColor(after, project)) == true;
        }
        Refresh();
        if (reviewChanged) MakeItNotify();
        if (ReferenceEquals(from, undo)) next.RewriteFinish?.Restore(this);
        else if (!keepRewrite) next.RewriteFinish?.Reapply(this);
    }

    private static AgentThread? RestoreReview(History entry, AgentThread? live, IReadOnlySet<string> pinned)
    {
        if (entry.ReplacedThread is not { } expected || live is null || expected.Id != live.Id) return live;
        var target = entry.Project.AgentThread;
        if (ReferenceEquals(expected, live)) return target;
        if (target is null || target.Id != live.Id) return live;
        var remaining = live.Turns.ToDictionary(turn => turn.Id);
        var replaced = expected.Turns.ToDictionary(turn => turn.Id);
        var turns = new List<AgentTurn>();
        foreach (var prior in target.Turns)
        {
            replaced.TryGetValue(prior.Id, out var after);
            if (!remaining.Remove(prior.Id, out var turn))
            {
                if (prior.IsPending && (after is null || after.WasKept == true && !after.IsPending)) turns.Add(prior);
                continue;
            }
            if (turn == after) turn = prior;
            else if (after is not null && prior != after)
            {
                var reopening = prior.IsPending && !after.IsPending && turn.State == after.State;
                var prunedChanges = reopening && turn.Changes.Count == after.Changes.Count && turn.Changes.Zip(after.Changes)
                    .All(pair => pair.First.Patch.Count == 0 && pair.First == (pair.Second with { Patch = pair.First.Patch }));
                var prunedEvents = reopening && turn.Events.Count == after.Events.Count && turn.Events.Zip(after.Events)
                    .All(pair => pair.First.Patch is null && pair.First == (pair.Second with { Patch = null }));
                turn = turn with { State = turn.State == after.State ? prior.State : turn.State,
                    WasKept = turn.WasKept == after.WasKept ? prior.WasKept : turn.WasKept,
                    Events = turn.Events == after.Events || prunedEvents ? prior.Events : turn.Events,
                    Changes = turn.Changes == after.Changes || prunedChanges ? prior.Changes : turn.Changes,
                    Offers = turn.Offers == after.Offers ? prior.Offers : turn.Offers };
            }
            turns.Add(turn);
        }
        foreach (var turn in live.Turns)
            if (remaining.ContainsKey(turn.Id) && !(turn.IsPending && replaced.TryGetValue(turn.Id, out var restored) && turn == restored))
                turns.Add(turn);
        var retained = AgentTurns.RetainCheckpoints(live with { Mode = target.Mode != expected.Mode && live.Mode == expected.Mode ? target.Mode : live.Mode,
            Turns = turns }, pinned);
        if (retained.Turns.Count != turns.Count) throw new AgentTurnException(AgentTurnError.ThreadFull);
        return retained;
    }

    public void SetCaptionStyle(string id)
    {
        if (isLeaving || IsReadOnly || Busy) return;
        // While a clip is active the choice is that clip's own; with none it changes the project default and fixes the clip
        // style's captions, so no AI pick overrides it (design §6.6).
        if (project.ClipStyle is not null) { RecordClipStyle(ClipStyleCard.ChooseCaptionStyle(project, id)); return; }
        RecordCaptions(project.Captions with { StyleId = id });
    }

    public void SetExport(ProjectExport value)
    {
        if (isLeaving || IsReadOnly || Busy) return;
        if (project.Export.Aspect != value.Aspect) CaptionDrag.Cancel();
        project = project with { Export = value, ModifiedAt = DateTimeOffset.UtcNow };
        Changed?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>The captions the open clip renders with: its own pick's style and overrides where one applies, else the project's
    /// (design §6.6). Fine tune shows and edits these.</summary>
    public ProjectCaptions ActiveCaptions => ClipCaptionStyles.Settings(project, project.Edits.ActiveClipId);

    public void SetCaptionOverrides(System.Text.Json.JsonElement value)
    {
        if (isLeaving || IsReadOnly || Busy) return;
        RecordCaptionLook(ActiveCaptions with { Overrides = value.Clone() });
    }

    public void SetCaptions(ProjectCaptions value)
    {
        if (isLeaving || IsReadOnly || Busy) return;
        RecordCaptionLook(value);
    }

    /// <summary>A fine-tune (Mac mutateCaptions): while the open clip's pick applies, its style and overrides change and the positions
    /// stay the project's; otherwise the project's captions change. One undo step; nothing when nothing changes.</summary>
    private void RecordCaptionLook(ProjectCaptions captions)
    {
        if (ClipCaptionStyles.Pick(project, project.Edits.ActiveClipId) is null) { RecordCaptions(captions); return; }
        CaptionDrag.Cancel();
        var next = ClipCaptionStyles.Tuning(project, project.Edits.ActiveClipId, captions);
        if (next.ClipStyle?.SameAs(project.ClipStyle) == true && SameCaptions(next.Captions, project.Captions)) return;
        PushHistory();
        project = next with { ModifiedAt = DateTimeOffset.UtcNow };
        foreach (var name in new[] { nameof(IsDirty), nameof(CanUndo), nameof(CanRedo), nameof(UndoActionName), nameof(RedoActionName) }) OnPropertyChanged(name);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    /// <summary>A caption style, Fine tune or reset change is its own undo step, as on the Mac ("Change caption style", "Fine tune
    /// captions"). Undo then restores only what each step changed: undoing an earlier cut can no longer bring back the captions
    /// that step saw. Choosing what is already set records nothing.</summary>
    private void RecordCaptions(ProjectCaptions captions)
    {
        CaptionDrag.Cancel();
        if (SameCaptions(project.Captions, captions)) return;
        PushHistory();
        project = project with { Captions = captions, ModifiedAt = DateTimeOffset.UtcNow };
        foreach (var name in new[] { nameof(IsDirty), nameof(CanUndo), nameof(CanRedo), nameof(UndoActionName), nameof(RedoActionName) }) OnPropertyChanged(name);
        Changed?.Invoke(this, EventArgs.Empty);
    }

    private static bool SameCaptions(ProjectCaptions a, ProjectCaptions b) =>
        a.StyleId == b.StyleId && a.Position == b.Position &&
        (a.Overrides.ValueKind == System.Text.Json.JsonValueKind.Undefined || b.Overrides.ValueKind == System.Text.Json.JsonValueKind.Undefined
            ? a.Overrides.ValueKind == b.Overrides.ValueKind : System.Text.Json.JsonElement.DeepEquals(a.Overrides, b.Overrides)) &&
        a.PositionByAspect.Count == b.PositionByAspect.Count &&
        a.PositionByAspect.All(pair => b.PositionByAspect.TryGetValue(pair.Key, out var other) && other == pair.Value);

    internal void MoveCaptionAnchor(CaptionPosition anchor)
        => MoveCaptionSettings(CaptionFineTune.Anchor(project, anchor));
    internal void CompleteCaptionDrag(CaptionPosition anchor)
    {
        if (CaptionDrag.Complete(project.Export.Aspect)) MoveCaptionAnchor(anchor);
    }
    internal void MoveCaptionPosition(int choice)
        => MoveCaptionSettings(CaptionFineTune.Position(project, choice));
    private void MoveCaptionSettings(ProjectCaptions captions)
    {
        if (isLeaving || Busy) return;
        CaptionDrag.Cancel();
        if (CaptionFineTune.StoredPosition(project) == CaptionFineTune.StoredPosition(project with { Captions = captions })) return;
        PushHistory();
        project = project with { Captions = captions, ModifiedAt = DateTimeOffset.UtcNow };
        Refresh();
    }

    public void SetTranscript(Core.Domain.Transcript.Transcript value)
    {
        if (isLeaving) return;
        var firstTranscript = project.Transcript is null;
        CaptionDrag.Cancel();
        // A new transcript replaces the word an open correction was typed for, so its draft is dropped.
        EndCorrection(keep: false);
        if (state is not null)
        {
            state = EditingEngine.Reduce(state, new EditOperation.ReplaceTranscript(value));
            project = EditingEngine.ApplyToProject(project, state);
        }
        else project = ProjectStore.ReplaceTranscript(project, value);
        if (project.NeedsFirstTranscription) project = project with { NeedsFirstTranscription = false };
        ReleaseFinishedTakeReviews();
        undo.Clear(); redo.Clear(); deferredWholeClipFinishes.Clear(); seriesLookHistory = null; selectionAnchor = -1; selectionEnd = -1; DropExactRange();
        InitializeState();
        SetSpokenRetakeReview(null);
        if (!firstTranscript) awaitsImportedRetakes = false;
        if (!ApplyImportedSpokenRetakes()) Refresh();
        Transcribed?.Invoke(this, EventArgs.Empty);
    }
    /// <summary>A transcript arrived: Claude mode goes on with Find Clips (design §6.7).</summary>
    public event EventHandler? Transcribed;

    /// <summary>Cache the run, then add its clips as suggestions (not kept) in one undo step; delta §6.2.</summary>
    /// <summary>Add a Find clips result as suggestions in one undo step and return the new suggestions' ids.</summary>
    public IReadOnlyList<string> AddAiResult(AiResult result, IReadOnlyList<StoryClipKind?>? kinds = null, string proposal = "Find Clips")
    {
        if (isLeaving || state is null) return [];
        var previous = project.Ai;
        project = project with { Ai = new(project.Ai.Results.Append(result).ToArray()) };
        var add = new EditOperation.AddAiClips(result.Id, result.Clips, kinds);
        var before = state.Clips.Select(clip => clip.Id).ToHashSet(StringComparer.Ordinal);
        string[] added;
        try { added = reduce(state, add).Clips.Select(clip => clip.Id).Where(id => !before.Contains(id)).ToArray(); }
        catch (Exception exception) when (exception is not OutOfMemoryException) { added = []; }
        if (ApplyBatch([add, .. added.Select(id => new EditOperation.SetClipSelected(id, false))], null, clipProposal: proposal)) return added;
        project = project with { Ai = previous };
        return [];
    }

    public string DisplayText(TimedWord word) => state?.Corrections.GetValueOrDefault(word.Id) ?? word.Text;
    public int Index(string id)
    {
        for (var index = 0; index < Words.Count; index++) if (Words[index].Id == id) return index;
        return -1;
    }
    public string AccessibleWord(int index, bool showLowConfidence = false)
    {
        if (index < 0 || index >= Words.Count) return "Transcript";
        return WordStates(index, showLowConfidence) + (HasSelection && index >= SelectionStart && index <= SelectionEnd ? ", selected" : "");
    }
    /// <summary>What Narrator says after a keyboard move (design §15): the caret word with its states, then "selected" or the
    /// selection's size, as in "shipped, corrected, heard as: ship, 3 words selected"; "All 9 words selected" after Select All;
    /// empty with nothing selected.</summary>
    public string SelectionAnnouncement(bool showLowConfidence = false)
    {
        if (!HasSelection) return "";
        var count = SelectionEnd - SelectionStart + 1;
        if (count > 1 && count == Words.Count) return $"All {count} words selected";
        return WordStates(selectionEnd, showLowConfidence) + (count == 1 ? ", selected" : $", {count} words selected");
    }
    private string WordStates(int index, bool showLowConfidence)
    {
        var word = Words[index];
        var speech = PresentedWord(index);
        if (!speech.Visible)
            for (var first = index - 1; first >= 0; first--)
                if (PresentedWord(first) is { Visible: true, AiModified: true } replacement && replacement.LastSourceIndex >= index)
                { speech = replacement; break; }
        return speech.Text + (!speech.AiModified && state?.CutWordIds.Contains(word.Id) == true ? ", cut" : "")
            + (!speech.AiModified && EditingAlgorithms.IsFillerText(DisplayText(word)) ? ", filler" : "")
            + (!speech.AiModified && showLowConfidence && word.Conf is < 0.6 ? ", low confidence" : "")
            + (!speech.AiModified && state?.Corrections.ContainsKey(word.Id) == true ? ", corrected, heard as: " + word.Text : "")
            + (speech.AiModified && SourceTime >= Words[IndexOfSpeechStart(index)].Start && SourceTime < Words[speech.LastSourceIndex].End ? ", playing" : "")
            + (speech.AiModified ? ", AI modified" : "");
    }
    private int IndexOfSpeechStart(int index)
    {
        while (index > 0 && !PresentedWord(index).Visible) index--;
        return index;
    }
    public bool CanPreviewCut => HasSelection && CanExport && RecordingTransportHold is null;
    internal TimeRange? PreviewCutRange() => CanPreviewCut
        ? new TimeRange(ClampProjectTime(Words[SelectionStart].Start - 2), ClampProjectTime(Words[SelectionEnd].End + 2)) : null;
    /// <summary>Playhead and paragraph times as <c>m:ss.d</c>, or <c>h:mm:ss.d</c> past an hour; design §4.1 (C4).</summary>
    public static string Timecode(double seconds)
    {
        var tenths = (long)Math.Round(Clamp(seconds) * 10, MidpointRounding.AwayFromZero);
        var clock = string.Create(CultureInfo.InvariantCulture, $"{tenths / 10 % 60:00}.{tenths % 10}");
        return tenths >= 36_000
            ? string.Create(CultureInfo.InvariantCulture, $"{tenths / 36_000}:{tenths / 600 % 60:00}:{clock}")
            : string.Create(CultureInfo.InvariantCulture, $"{tenths / 600}:{clock}");
    }
    /// <summary>Edited lengths of clips, takes and projects as <c>m:ss</c>, rounded to the second; design §3.4.</summary>
    public static string Duration(double seconds)
    {
        var total = (long)Math.Round(Clamp(seconds), MidpointRounding.AwayFromZero);
        return string.Create(CultureInfo.InvariantCulture, $"{total / 60}:{total % 60:00}");
    }
    private static double Clamp(double seconds) => double.IsFinite(seconds) ? Math.Clamp(seconds, 0, long.MaxValue / 100) : 0;
    private static string Plural(int count, string value) => count == 1 ? value : value + "s";

    /// <summary>Count cuts in the selected row's scope: maximal runs of consecutive cut words plus cut pauses (delta §3.5).</summary>
    private void UpdateSummaryLine(double sourceSeconds)
    {
        var active = state?.ActiveClipId is { } id ? Clips.FirstOrDefault(clip => clip.Id == id) : null;
        var spans = active is null ? [(Start: 0, End: Words.Count - 1)] : active.Clip.PlayPartIndices(Words) ?? [];
        int cutWords = 0, runs = 0;
        foreach (var (first, last) in spans)
        {
            var inRun = false;
            for (var index = first; index <= last; index++)
            {
                var cut = state!.CutWordIds.Contains(Words[index].Id);
                if (cut) { cutWords++; if (!inRun) runs++; }
                inRun = cut;
            }
        }
        var cutPauses = state!.Pauses.Count(pause => state.CutPauseIds.Contains(pause.Id) && spans.Any(span => pause.AfterIndex >= span.Start && pause.AfterIndex < span.End));
        var cuts = runs + cutPauses;
        var edited = Duration(active?.DurationSeconds ?? FullTakeDuration);
        var prefix = active is null ? "" : $"Clip {active.Number} · ";
        SummaryLine = !Summary.CanExport ? "Keep at least one word before exporting."
            : cuts == 0 ? $"{prefix}{edited} · No cuts yet" : $"{prefix}{edited} after cuts · {cuts} {Plural(cuts, "cut")}";
        SummaryTooltip = $"{Duration(sourceSeconds)} source · {cutWords} {Plural(cutWords, "word")} cut in {runs} {Plural(runs, "place")} · {cutPauses} {Plural(cutPauses, "pause")} cut";
    }

    private Project ProjectWithEdits(EditState state)
    {
        var clipIds = state.Clips.Select(clip => clip.Id).ToHashSet(StringComparer.Ordinal);
        return project with { ModifiedAt = now(), Edits = new(state.PauseThresholdSeconds, state.PauseKeepSeconds,
            state.CutWordIds.ToArray(), state.CutPauseIds.ToArray(), new Dictionary<string, string>(state.Corrections), state.Clips.ToArray(), state.ActiveClipId)
            { CutEdges = state.CutEdges.Count > 0 ? new Dictionary<string, double>(state.CutEdges, StringComparer.Ordinal) : null },
            MotionCues = project.MotionCues.Where(cue => clipIds.Contains(cue.ClipID)).ToArray(),
            Music = VoxClip.Core.Domain.Music.MusicProject.Pruned(project.Music, clipIds),
            ClipEffects = VoxClip.Core.Domain.Effects.ClipEffects.Pruned(project.ClipEffects, clipIds),
            ClipControls = VoxClip.Core.Domain.Clips.ClipControlsProject.Pruned(project.ClipControls, clipIds) };
    }

    private void Refresh(bool previewAffected = true, bool editsChanged = true, bool transcriptLayoutAffected = true)
    {
        PreviewUpdateNeeded = previewAffected;
        if (previewAffected) PreviewRequestRevision++;
        if (!editsChanged)
        {
            if (exportRecords.Count > 0 || exportActivity.Count > 0) RefreshExportRows();
            OnPropertyChanged(nameof(Project));
            OnPropertyChanged(nameof(IsDirty));
            Changed?.Invoke(this, EventArgs.Empty);
            return;
        }
        if (spokenRetakeReview is { } review && state is { } current)
            review.CutWordIds.RemoveWhere(id => !current.CutWordIds.Contains(id));
        if (spokenRetakeReview is { } pending)
        {
            if (project.PendingSpokenRetakes is not { } receipt || receipt.CommandCount != pending.CommandCount ||
                !pending.CutWordIds.SetEquals(receipt.CutWordIds))
                project = project with { PendingSpokenRetakes = new(pending.CommandCount, pending.CutWordIds.Order(StringComparer.Ordinal).ToArray()) };
        }
        else if (project.PendingSpokenRetakes is not null) project = project with { PendingSpokenRetakes = null };
        // Another scope, or another transcript, leaves the exact range behind (issue #41).
        if (exactRange is not null && (state is null || state.ActiveClipId != exactRangeScope)) DropExactRange();
        if (transcriptLayoutAffected)
        {
            RefreshClipParts();
            RefreshTranscriptParagraphs();
        }
        Clips.Clear();
        if (state is not null)
        {
            try { Summary = summarize(state); }
            catch (VoxClipException exception) { Notice = UiError.Message(exception, "Editing"); Summary = new(0, state.CutWordIds.Count, state.Pauses.Count, state.CutPauseIds.Count, false, false, false, true); }
            var source = project.Media.Source;
            var sampleRate = source.Audio?.SampleRate is > 0 ? source.Audio.SampleRate : 48000;
            double EditedLength(EditState scoped) => EditingEngine.BuildPlan(scoped, source.DurationSeconds, sampleRate).Duration;
            try { FullTakeDuration = EditedLength(state with { ActiveClipId = null }); }
            catch (VoxClipException) { FullTakeDuration = 0; }
            // Kept clips by start word, then creation order, numbered 1…n; then suggestions n+1… (design §2). Numbers are never stored.
            var ranges = state.Clips.Select((clip, order) => (Clip: clip, First: Index(clip.StartWordId), Last: Index(clip.EndWordId), Order: order))
                .Where(range => range.First >= 0 && range.Last >= range.First).ToArray();
            static bool Suggested(ClipRange clip) => clip.Origin == ClipOrigin.Ai && !clip.Selected;
            var number = 0;
            foreach (var range in ranges.Where(range => !Suggested(range.Clip)).OrderBy(range => range.First).ThenBy(range => range.Order)
                // Suggested ranks by Make it postable's score once the planner has scored a suggestion (design §6.7), then by its start.
                .Concat(ranges.Where(range => Suggested(range.Clip)).OrderByDescending(range => MakeIt.Score(range.Clip.Id)?.Score ?? -1)
                    .ThenBy(range => range.First).ThenBy(range => range.Order)))
            {
                var clip = range.Clip;
                var suggestion = project.Ai.Results.FirstOrDefault(result => result.Id == clip.AiResultId)?.Clips.ElementAtOrDefault(clip.AiClipIndex ?? -1);
                number++;
                Clips.Add(new(clip, number, clip.Title ?? suggestion?.Title ?? $"Clip {number}",
                    string.Join(" ", clip.PlayParts.SelectMany(part => Words.Skip(Index(part.StartWordId))
                        .Take(Index(part.EndWordId) - Index(part.StartWordId) + 1)).Select(DisplayText)),
                    (suggestion?.Reason ?? "") + (suggestion?.NotInTake is { Length: > 0 } missing ? "\nNot in this take: " + missing : ""),
                    suggestion?.Score, EditedLength(state with { ActiveClipId = clip.Id })));
            }
            UpdateSummaryLine(source.DurationSeconds);
        }
        else { FullTakeDuration = project.Media.Source.DurationSeconds; SummaryLine = ""; SummaryTooltip = ""; }
        RefreshExportRows();
        foreach (var name in new[] { nameof(Project), nameof(State), nameof(IsDirty), nameof(Summary), nameof(SummaryLine), nameof(SummaryTooltip), nameof(KeptClips), nameof(SuggestedClips), nameof(FillerLabel), nameof(CanExport), nameof(CanFindClips), nameof(CanUndo), nameof(CanRedo), nameof(UndoReason), nameof(RedoReason), nameof(PendingExportPublishReason), nameof(UndoActionName), nameof(RedoActionName), nameof(HasTranscript), nameof(FullTakeDuration) }) OnPropertyChanged(name);
        NotifySpokenRetakeUndo();
        Changed?.Invoke(this, EventArgs.Empty);
    }
}

public sealed record TranscriptParagraph(int StartIndex, int Count, string Timecode, string? Speaker, string? RecordingHeading = null);

/// <summary>What the export ledger knows about a clip; the ledger arrives with the export dialog's redesign (round 2).</summary>
public enum ClipExportState { None, Exported, ChangedSinceExport, Exporting, Failed }

/// <summary>One clip in the pane (design §6.2). <see cref="Number"/> is its display number: kept clips 1…n, then suggestions.</summary>
public sealed record ClipRow(ClipRange Clip, int Number, string Title, string Excerpt, string Reason, int? Score, double DurationSeconds)
{
    public string Id => Clip.Id;
    public bool Selected => Clip.Selected;
    /// <summary>An AI clip that is not kept yet (design §2); manual clips are always kept.</summary>
    public bool IsSuggested => Clip.Origin == ClipOrigin.Ai && !Clip.Selected;
    /// <summary>Edited length as <c>m:ss</c>, from the same plan as preview and export.</summary>
    public string Duration => EditorViewModel.Duration(DurationSeconds);
    public string PartsBadge => Clip.Parts is not { } parts ? "" : Clip.Kind == StoryClipKind.Showreel ? "reel" : $"{parts.Count} parts";
    /// <summary>The clip's poster frame once cached; null shows the bare stage tile.</summary>
    public string? Thumbnail { get; init; }
    public ClipExportState ExportState { get; init; }
    public double? ExportProgress { get; init; }
    /// <summary>Hover text: the AI reason with its score; empty for manual clips.</summary>
    public string ToolTip => Score is { } score ? (Reason.Length == 0 ? $"{score}/10" : $"{score}/10 · {Reason}") : Reason;
}

internal static class StringExtensions
{
    internal static bool EndsWithAny(this string text, string endings) => text.Length > 0 && endings.Contains(text[^1], StringComparison.Ordinal);
}
