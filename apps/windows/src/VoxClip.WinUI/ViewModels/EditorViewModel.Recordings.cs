using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Media;
using VoxClip.Core.Services.Project;
using VoxClip.Media.Pipeline;

namespace VoxClip.App.ViewModels;

internal enum RecordingViewKind { All, Recording, PlayOrder }

internal readonly record struct RecordingView(RecordingViewKind Kind, string? Key = null);
internal sealed record RecordingSection(int First, int Last, string? Heading);
internal sealed record OmittedRecordingLine(TakeMatch.Take Take, string? AfterWordId, string? BeforePartId, string Label);
internal sealed record RecordingVersion(ProjectClock.Region Recording, string FirstId, string LastId,
    IReadOnlySet<string> ChangedWordIds, int Fillers, double Pause, double Start, double End)
{
    internal string Time => $"{EditorViewModel.RecordingTime(Start)}–{EditorViewModel.RecordingTime(End)}";
    internal string Delivery => FormattableString.Invariant($"{Fillers} {(Fillers == 1 ? "filler" : "fillers")} · {Pause:0.0} s pause · {End - Start:0.0} s");
}

public sealed partial class EditorViewModel
{
    private RecordingView? recordingView;
    private string? partPickKey;
    private ProjectClock? matchedRecordingClock;
    private TakeMatch.Result? recordingMatches;
    internal bool ShowsRecordingContext { get; private set; }
    internal static string RecordingTime(double seconds) => Duration(Math.Floor(seconds));

    internal ProjectClock? RecordingClock => state?.ProjectClock;
    internal bool HasSpokenCompanions => project.Media.SpokenSources is { Count: > 0 };
    internal double ProjectClockDuration => RecordingClock is { } clock ? (double)clock.TotalSamples / clock.SampleRate : project.Media.Source.DurationSeconds;
    internal double ClampProjectTime(double time) => Math.Clamp(time, 0, ProjectClockDuration);

    internal Task<double?> SeekPreviewAsync(double source, double? edited, Func<IPreviewEngine?> currentPreview,
        Func<CancellationToken, Task<ComposeSnapshot>> captureSnapshot, Func<string?> playbackHold, CancellationToken token,
        Func<IPreviewEngine, Task>? afterSeek = null) => SeekPreviewAsync(currentPreview, async ct =>
        {
            var snapshot = await captureSnapshot(ct);
            return edited is { } at ? Math.Clamp(at, 0, snapshot.Timeline.Duration) : snapshot.Timeline.MapTime(ClampProjectTime(source));
        }, playbackHold, token, afterSeek);

    internal async Task<double?> SeekPreviewAsync(Func<IPreviewEngine?> currentPreview,
        Func<CancellationToken, Task<double?>> resolveTarget, Func<string?> playbackHold, CancellationToken token,
        Func<IPreviewEngine, Task>? afterSeek = null)
    {
        var capturedProject = Project;
        if (currentPreview() is not { } engine || IsReadOnly || playbackHold() is not null) return null;
        bool IsCurrent() => ReferenceEquals(capturedProject, Project) && ReferenceEquals(currentPreview(), engine) &&
            !token.IsCancellationRequested && !IsReadOnly && playbackHold() is null;
        if (await resolveTarget(token) is not { } time || !IsCurrent()) return null;
        await engine.SeekAsync(time, true, token);
        if (!IsCurrent()) return null;
        if (afterSeek is not null) await afterSeek(engine);
        return time;
    }
    internal IReadOnlyList<ProjectClock.Region> RecordingRegions => RecordingClock?.Regions ?? [];
    internal MediaReference? ColorRecording => TranscriptRecordingView.Key is { } key && key != Project.Media.Source.ContentKey
        ? Project.Media.AdditionalSources?.FirstOrDefault(source => source.ContentKey == key) : Project.Media.Source;

    internal string? RecordingLogFor(string key) => RecordingLogChoice.Read(Project.Extensions).GetValueOrDefault(key);

    internal bool SetRecordingLog(string key, string? choice)
    {
        if (RecordingLogFor(key) == choice) return false;
        var extensions = RecordingLogChoice.Setting(choice, key, Project.Extensions);
        return ReplaceProject(Project with { Extensions = extensions.Count == 0 ? null : extensions }, "Change recording color", allowsUntranscribed: true);
    }
    internal bool HasSeveralRecordings => RecordingRegions.Count > 1;
    internal ProjectClock.Region? RecordingOf(int index) => index >= 0 && index < Words.Count ? RecordingClock?.RegionOf(Words[index].Id) : null;
    internal string? RecordingGapReason(double sourceTime) => HasSeveralRecordings && RecordingClock is { } clock &&
        clock.GuardGaps.Any(gap => sourceTime >= (double)gap.Start / clock.SampleRate && sourceTime < (double)gap.End / clock.SampleRate)
        ? "Lands between recordings · move it onto a recording's words." : null;
    internal ProjectClock.Region? PartPickRecording => RecordingRegions.FirstOrDefault(region => region.Key == partPickKey);
    private ClipPartRow? PartInsertionAnchor => HasSeveralRecordings ? ClipParts.FirstOrDefault(part => part.Id == selectedPartId) : null;
    internal string ActiveClipLabel => ActiveClip is { } clip ? $"Clip {Number(clip.Id)}" : "";
    internal int RecordingPartNumber => (PartInsertionAnchor?.Number ?? ClipParts.Count) + 1;
    internal string? PartPickPrompt => PartPickRecording is { } region ? $"Select words in {region.Label} to add them to {ActiveClipLabel}" +
        (PartInsertionAnchor is { } anchor ? $" · after part {anchor.Number}" : "") : null;
    internal string? RecordingPartSelectionTitle => PartPickRecording is null && HasSeveralRecordings && ActiveClip is not null &&
        HasSelection && ClipParts.Count > 0 && RecordingOf(SelectionStart) is { } region &&
        (region != RecordingOf(ClipParts[0].First) || TranscriptRecordingView == new RecordingView(RecordingViewKind.Recording, region.Key) && StoryRecordingRegions.Count > 1)
        ? $"Add to {ActiveClipLabel} as Part" : null;

    internal IReadOnlyList<ProjectClock.Region> StoryRecordingRegions => RecordingRegions.Where(region =>
        ClipParts.Any(part => part.Recording == region)).ToArray();

    internal string? StoryRecordingHeading => StoryRecordingRegions.Select(region => region.Label).ToArray() is { Length: > 1 } labels
        ? $"{ActiveClipLabel} · {ClipParts.Count} parts · from {string.Join(", ", labels[..^1])} and {labels[^1]}" : null;

    internal RecordingView TranscriptRecordingView => recordingView switch
    {
        { Kind: RecordingViewKind.All } chosen => chosen,
        { Kind: RecordingViewKind.Recording } chosen when RecordingRegions.Any(region => region.Key == chosen.Key) => chosen,
        { Kind: RecordingViewKind.PlayOrder } chosen when HasSeveralRecordings && ActiveClip is not null => chosen,
        _ when StoryRecordingRegions.Count > 1 => new(RecordingViewKind.PlayOrder),
        _ when StoryRecordingRegions.FirstOrDefault() is { } region => new(RecordingViewKind.Recording, region.Key),
        _ => new(RecordingViewKind.All),
    };

    internal bool ChooseRecordingShortcut(int number) => HasSeveralRecordings && (number == 0
        ? ChooseRecordingView(new(RecordingViewKind.All))
        : number is >= 1 and <= 6 && number <= RecordingRegions.Count &&
            ChooseRecordingView(new(RecordingViewKind.Recording, RecordingRegions[number - 1].Key)));

    internal bool ChooseRecordingView(RecordingView choice, bool announce = true, bool clearSelection = true)
    {
        var index = RecordingRegions.ToList().FindIndex(region => region.Key == choice.Key);
        if (choice.Kind == RecordingViewKind.Recording && index < 0 ||
            choice.Kind == RecordingViewKind.PlayOrder && (!HasSeveralRecordings || ActiveClip is null)) return false;
        recordingView = choice;
        if (partPickKey is not null && (choice.Kind != RecordingViewKind.Recording || partPickKey != choice.Key)) partPickKey = null;
        if (clearSelection) ClearSelection();
        RefreshTranscriptParagraphs();
        OnPropertyChanged(nameof(TranscriptRecordingView));
        if (announce && index >= 0) Announce($"Showing recording {RecordingRegions[index].Label}, {index + 1} of {RecordingRegions.Count}");
        return true;
    }

    internal void FollowRecording(int index)
    {
        if (HasSeveralRecordings && RecordingOf(index) is { } region && TranscriptRecordingView != new RecordingView(RecordingViewKind.Recording, region.Key))
            ChooseRecordingView(new(RecordingViewKind.Recording, region.Key), clearSelection: false);
    }

    internal bool PickPartFrom(string key)
    {
        if (!CanEditParts || !RecordingRegions.Any(region => region.Key == key) || RecordingUnavailable(key) is not null) return false;
        partPickKey = key;
        return ChooseRecordingView(new(RecordingViewKind.Recording, key));
    }

    internal bool FinishPartPick()
    {
        if (partPickKey is null) return false;
        partPickKey = null;
        OnPropertyChanged(nameof(TranscriptRecordingView));
        return true;
    }

    internal void ToggleRecordingContext()
    {
        ShowsRecordingContext = !ShowsRecordingContext;
        RefreshTranscriptParagraphs();
        OnPropertyChanged(nameof(TranscriptRecordingView));
    }

    internal IReadOnlyList<RecordingSection> RecordingSections()
    {
        if (Words.Count == 0) return [];
        if (!HasSeveralRecordings || RecordingClock is not { } clock) return [new(0, Words.Count - 1, null)];
        var bounds = new Dictionary<string, (int First, int Last)>();
        for (var index = 0; index < Words.Count; index++)
            if (RecordingOf(index) is { } region)
                bounds[region.Key] = bounds.TryGetValue(region.Key, out var span) ? (span.First, index) : (index, index);
        var choice = TranscriptRecordingView;
        if (choice.Kind == RecordingViewKind.PlayOrder)
            return ClipParts.Where(part => part.Recording is not null).Select(part =>
            {
                var recording = part.Recording!;
                var (first, last) = (part.First, part.Last);
                if (ShowsRecordingContext && bounds.TryGetValue(recording.Key, out var span))
                {
                    var previous = ClipParts.Where(other => other.Recording == recording && other.Last < first).Select(other => other.Last).DefaultIfEmpty(-1).Max();
                    var next = ClipParts.Where(other => other.Recording == recording && other.First > last).Select(other => other.First).DefaultIfEmpty(-1).Min();
                    first = Math.Max(first - 16, previous < 0 ? span.First : (previous + first) / 2 + 1);
                    last = Math.Min(last + 16, next < 0 ? span.Last : (last + next) / 2);
                }
                return new RecordingSection(first, last, $"{part.Number} · {recording.Label} · {part.TakeTime}");
            }).ToArray();
        return clock.Regions.Where(region => bounds.ContainsKey(region.Key) && (choice.Kind == RecordingViewKind.All || region.Key == choice.Key))
            .Select(region => new RecordingSection(bounds[region.Key].First, bounds[region.Key].Last, choice.Kind == RecordingViewKind.All
                ? $"{region.Label} · {RecordingTime((double)region.DurationSamples / clock.SampleRate)}" : null)).ToArray();
    }

    private void RefreshTranscriptParagraphs()
    {
        Paragraphs.Clear();
        foreach (var section in RecordingSections())
        {
            var start = section.First;
            var length = section.Last - section.First + 1;
            var words = section.First == 0 && length == Words.Count ? Words : Words.Skip(section.First).Take(length).ToArray();
            foreach (var range in TranscriptParagraphs.Split(words))
            {
                var end = section.First + range.End.Value;
                if (end <= section.Last && !PresentedWord(end).Visible) continue;
                var offset = HasSeveralRecordings && RecordingOf(start) is { } region ? (double)region.OffsetSamples / RecordingClock!.SampleRate : 0;
                Paragraphs.Add(new(start, end - start, Timecode(Words[start].Start - offset), Words[start].Speaker,
                    start == section.First ? section.Heading : null));
                start = end;
            }
        }
    }

    internal string? RecordingUnavailable(string key)
    {
        var source = RecordingReference(key);
        if (source is null) return null;
        var label = RecordingRegions.FirstOrDefault(region => region.Key == key)?.Label ?? ProjectClock.Label(source);
        if (recordingMedia is not null)
        {
            if (!recordingMedia.TryGetValue(source, out var resolution)) return "Checking for the original recording.";
            if (resolution.Path is null) return resolution.Changed
                ? $"{label} changed on disk. Locate the original to use its words."
                : $"{label} is missing. Locate it to use its words.";
        }
        return RecordingRegions.Any(region => region.Key == key) ? null : $"{label} isn't transcribed yet.";
    }

    internal string? PlaybackRecordingReason => RecordingRenderReason(state?.ActiveClipId);

    private string? recordingTransportHold;
    internal string? RecordingTransportHold => PlaybackRecordingReason ?? recordingTransportHold;

    internal void SetRecordingTransportHold(string? reason)
    {
        if (recordingTransportHold == reason) return;
        recordingTransportHold = reason;
        OnPropertyChanged(nameof(RecordingTransportHold));
        OnPropertyChanged(nameof(TimelinePlayRangeReason));
        OnPropertyChanged(nameof(CanPreviewCut));
    }

    internal string? RecordingRenderReason(string? clipId) =>
        UnavailableRenderRegion(clipId) is { } region ? RecordingUnavailable(region.Key) : null;

    private ProjectClock.Region? UnavailableRenderRegion(string? clipId, bool primaryOnly = false, TimeRange? selection = null)
    {
        bool IsHeld(ProjectClock.Region region) => region.Prefix.Length == 0 ? PrimaryRecordingChanged
            : !primaryOnly && RecordingUnavailable(region.Key) is not null;
        if (RecordingClock is not { } clock || state is null ||
            !clock.Regions.Any(IsHeld)) return null;
        try
        {
            var plan = ExportRenderInput.Plan(ExportRenderInput.Media(project), state with { ActiveClipId = clipId });
            foreach (var span in plan.Kept)
                if (clock.RegionAt(span.StartSample) is { } region && IsHeld(region) &&
                    (selection is not { } range || span.StartSample / plan.SampleRate < range.End && span.EndSample / plan.SampleRate > range.Start))
                    return region;
        }
        catch (VoxClipException) { }
        return null;
    }

    private IReadOnlyDictionary<MediaReference, RecordingMediaResolution>? recordingMedia;
    private (string Project, string Primary)? recordingMediaContext;
    private Dictionary<RecordingCandidate, RecordingVerification> recordingIdentityCache = [];
    private readonly record struct RecordingCandidate(string Path, string Key, long ExpectedSize);
    private readonly record struct RecordingStamp(long Size, DateTime Modified);
    private readonly record struct RecordingVerification(RecordingStamp Stamp, RecordingMediaResolution Resolution);
    private long recordingMediaRequest;
    internal int RecordingMediaRevision { get; private set; }

    internal string? ResolvedRecordingPath(MediaReference source) =>
        recordingMedia is not null && recordingMedia.TryGetValue(source, out var resolution) ? resolution.Path : null;

    private bool PrimaryRecordingChanged => HasSpokenCompanions && recordingMedia is not null &&
        recordingMedia.TryGetValue(project.Media.Source, out var primary) && primary is { Path: null, Changed: true };

    internal bool RecordingBindingChanged(IReadOnlyList<RecordingRenderSource> sources) => recordingMedia is not null &&
        sources.Any(source => source.ContentKey == project.Media.Source.ContentKey
            ? HasSpokenCompanions && (PrimaryRecordingChanged || ResolvedRecordingPath(project.Media.Source) is { } path && path != source.Path)
            : RecordingReference(source.ContentKey) is { } reference && ResolvedRecordingPath(reference) != source.Path);

    internal string? RecordingLocateDisabledReason(string key)
    {
        if (IsLeaving) return "This project is closing.";
        if (IsReadOnly && key != project.Media.Source.ContentKey) return "This project is read-only.";
        if (RecordingReference(key) is not { } source || recordingMedia is null) return "There is no recording to locate.";
        if (!recordingMedia.TryGetValue(source, out var resolution)) return "Checking for the original recording.";
        return resolution.Path is null ? null : "The original recording is available.";
    }

    internal bool RecordingOffersLocate(string key) => RecordingLocateDisabledReason(key) is null;

    internal bool TryReportMissingPreviewRecording(Exception exception)
    {
        if (exception is not RecordingSourceMissingException missing ||
            missing.SourceKey == project.Media.Source.ContentKey && !(missing.ChangedOnDisk ?? PrimaryRecordingChanged)) return false;
        Notice = missing.ChangedOnDisk is true || !RecordingOffersLocate(missing.SourceKey)
            ? missing.Message : RecordingUnavailable(missing.SourceKey) ?? missing.Message;
        return true;
    }

    internal async Task<IReadOnlyDictionary<MediaReference, RecordingMediaResolution>> RefreshRecordingMediaAsync(
        IProjectStore store, string projectPath, string primaryPath, CancellationToken ct, Project? snapshot = null)
    {
        var input = (snapshot ?? project).Media;
        if (input.AdditionalSources is not { Count: > 0 }) return new Dictionary<MediaReference, RecordingMediaResolution>();
        var context = (projectPath, primaryPath);
        var spoken = input.SpokenSources?.Select(source => source.SourceKey).ToHashSet(StringComparer.Ordinal) ?? [];
        var current = input == project.Media;
        var footage = current && PendingExportLine is not null ? input.Footage?.Select(entry => entry.Footage.SourceKey).ToHashSet(StringComparer.Ordinal) : null;
        var verifiedFootage = new HashSet<MediaReference>();
        if (current) recordingMediaRequest++;
        var request = recordingMediaRequest;
        var previous = recordingIdentityCache;
        var observed = new Dictionary<RecordingCandidate, RecordingVerification>();
        var updated = await Task.Run(async () =>
        {
            var resolved = new Dictionary<MediaReference, RecordingMediaResolution>();
            var primary = input.Source with { AbsolutePath = primaryPath };
            var primaryFile = await store.ResolveRecordingAsync(primary, projectPath, null, ct,
                spoken.Count > 0 ? CheckCachedAsync : ExistingRecordingAsync).ConfigureAwait(false);
            resolved[primary] = resolved[input.Source] = primaryFile;
            foreach (var reference in input.AdditionalSources.Distinct())
            {
                resolved[reference] = await store.ResolveRecordingAsync(reference, projectPath, primaryFile.Path ?? primaryPath, ct,
                    spoken.Contains(reference.ContentKey) ? CheckCachedAsync : ExistingRecordingAsync).ConfigureAwait(false);
                if (footage?.Contains(reference.FootageKey) == true && await store.ResolveMediaAsync(reference, projectPath, ct).ConfigureAwait(false) is not null)
                    verifiedFootage.Add(reference);
            }
            return resolved;
        }, ct);
        ct.ThrowIfCancellationRequested();
        if (current && !IsLeaving && request == recordingMediaRequest && input == project.Media)
        {
            recordingIdentityCache = observed;
            var footageChanged = footage is not null && (pendingExportFootage is not { } previousFootage ||
                previousFootage.Media != input || !previousFootage.Resolved.SetEquals(verifiedFootage));
            pendingExportFootage = footage is null ? null : (input, verifiedFootage);
            PublishRecordingMedia(updated, context, footageChanged);
        }
        return updated;

        async Task<RecordingMediaResolution> CheckCachedAsync(MediaReference reference, string path, CancellationToken token)
        {
            var candidate = new RecordingCandidate(path, reference.ContentKey, reference.SizeBytes);
            var stamp = ReadRecordingStamp(path);
            if (stamp is not null && (observed.TryGetValue(candidate, out var known) || previous.TryGetValue(candidate, out known)) && known.Stamp == stamp)
            {
                observed[candidate] = known;
                return known.Resolution;
            }
            var resolution = await store.CheckRecordingAsync(reference, path, token).ConfigureAwait(false);
            if (stamp is { } fileStamp && (resolution.Path is not null || resolution.Changed)) observed[candidate] = new(fileStamp, resolution);
            return resolution;
        }
    }

    private static Task<RecordingMediaResolution> ExistingRecordingAsync(MediaReference _, string path, CancellationToken ct) =>
        Task.FromResult<RecordingMediaResolution>(File.Exists(path) ? new(path) : default);

    private static RecordingStamp? ReadRecordingStamp(string path)
    {
        try
        {
            var file = new FileInfo(path);
            return file.Exists ? new(file.Length, file.LastWriteTimeUtc) : null;
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException) { return null; }
    }

    private void PublishRecordingMedia(IReadOnlyDictionary<MediaReference, RecordingMediaResolution> updated, (string, string) context, bool footageChanged = false)
    {
        recordingMediaContext = context;
        var previous = recordingMedia;
        if (!footageChanged && previous is not null && previous.Count == updated.Count && updated.All(pair => previous.TryGetValue(pair.Key, out var old) && old == pair.Value)) return;
        recordingMedia = updated;
        RecordingMediaRevision++;
        OnPropertyChanged(nameof(TimelinePlayRangeReason));
        OnPropertyChanged(nameof(RecordingMediaRevision));
    }

    internal MediaReference? RecordingReference(string key) => project.Media.Source.ContentKey == key
        ? project.Media.Source : project.Media.AdditionalSources?.FirstOrDefault(reference => reference.ContentKey == key);

    private bool ApplyRecordingEdit(RecordingEdit edit, string? select = null, string? announcement = null, Project? prepared = null,
        Func<RecordingEditResult.Applied, string>? feedback = null)
    {
        var result = RecordingEdits.Apply(edit, prepared ?? project);
        if (result is RecordingEditResult.Refused refused) { Notice = refused.Message; return false; }
        if (result is not RecordingEditResult.Applied { UndoStep: not null } applied) return false;
        var previous = selectedPartId;
        selectedPartId = select ?? previous;
        if (!ReplaceProject(applied.Project, applied.UndoName)) { selectedPartId = previous; return false; }
        if (edit is RecordingEdit.SwapTake or RecordingEdit.UseLineVersion && applied.Announcement is not null && ActiveClip is { } copy)
        {
            Notice = $"Made {copy.Title ?? ActiveClipLabel} to keep the lip sync";
            Announce(Notice);
        }
        else if (feedback is not null) Announce(feedback(applied));
        else if ((applied.Announcement ?? announcement) is { } message) Announce(message);
        return true;
    }

    private TakeMatch.Result? RecordingMatches()
    {
        if (!HasSeveralRecordings || RecordingClock is not { } clock) return null;
        if (matchedRecordingClock != clock)
        {
            recordingMatches = TakeMatch.Build(clock);
            matchedRecordingClock = clock;
        }
        return recordingMatches;
    }

    internal IReadOnlyList<TakeMatch.Take> RecordingTakes(string key) => RecordingMatches()?.Beats
        .SelectMany(beat => beat.Takes).Where(take => take.Key == key).ToArray() ?? [];

    internal int SharedRecordingLines(string key) => RecordingMatches()?.Beats
        .Count(beat => beat.Takes.Count > 1 && beat.Takes.Any(take => take.Key == key)) ?? 0;

    private static bool IsRestart(TakeMatch.Take take) => take.Flags.Contains("restart");
    private static bool IsLeftOut(TakeMatch.Take take) => IsRestart(take) || take.Flags.Contains("falseStart");

    internal static string? RecordingOmission(IReadOnlyList<TakeMatch.Take> takes)
    {
        var restarts = takes.Count(IsRestart);
        var starts = takes.Count(take => !IsRestart(take) && IsLeftOut(take));
        var labels = new List<string>();
        if (restarts > 0) labels.Add($"{restarts} restart{(restarts == 1 ? "" : "s")}");
        if (starts > 0) labels.Add($"{starts} false start{(starts == 1 ? "" : "s")}");
        return labels.Count == 0 ? null : string.Join(" and ", labels) + " left out";
    }

    internal string? StartFromDisabledReason(string key) => RecordingUnavailable(key) ??
        (IsReadOnly || isLeaving ? "Editing isn't available right now." : Busy ? "Wait for the current edit to finish." :
        project.Edits.Clips.Count >= 64 ? "A project can have up to 64 clips." :
        !RecordingTakes(key).Any(take => !IsLeftOut(take)) ? "Choose a spoken recording with a line to keep." : null);

    internal bool StartFromRecording(string key)
    {
        if (StartFromDisabledReason(key) is not null || RecordingRegions.FirstOrDefault(region => region.Key == key) is not { } region)
            return false;
        if (!ApplyRecordingEdit(new RecordingEdit.StartFromRecording(key), feedback: applied =>
        {
            var count = applied.Details?.MadePartIds.Count ?? 0;
            var omission = RecordingOmission(applied.Details?.LeftOut ?? []);
            Notice = $"{ActiveClipLabel} made from {region.Label}" + (omission is null ? "" : $" · {omission}");
            return $"{ActiveClipLabel} made from {region.Label}, {count} part{(count == 1 ? "" : "s")}" +
                (omission is null ? "" : $", {omission}");
        })) return false;
        ChooseRecordingView(new(RecordingViewKind.PlayOrder));
        return true;
    }

    internal IReadOnlyList<OmittedRecordingLine> OmittedRecordingLines =>
        ActiveClip?.Id.StartsWith("recording-clip", StringComparison.Ordinal) == true
            ? StoryRecordingRegions.SelectMany(region => RecordingTakes(region.Key)).Where(IsLeftOut).Select(take =>
            {
                var first = Index(take.StartWordId);
                var last = Index(take.EndWordId);
                if (first < 0 || last < first || ClipParts.Any(part => part.First <= last && first <= part.Last)) return null;
                var siblings = ClipParts.Where(part => part.Recording?.Key == take.Key).OrderBy(part => part.First).ToArray();
                var before = siblings.LastOrDefault(part => part.Last < first);
                var after = siblings.FirstOrDefault(part => part.First > last);
                return new OmittedRecordingLine(take, before?.Part.EndWordId, after?.Id, IsRestart(take) ? "restart" : "false start");
            }).OfType<OmittedRecordingLine>().OrderBy(line => Index(line.Take.StartWordId)).ToArray()
            : [];

    internal bool PutBackRecordingLine(OmittedRecordingLine line)
    {
        if (!CanEditParts || ActiveClip is not { } clip || RecordingUnavailable(line.Take.Key) is not null) return false;
        string Feedback() => Notice = $"{char.ToUpperInvariant(line.Label[0])}{line.Label[1..]} put back in {ActiveClipLabel}.";
        var insert = new RecordingEdit.InsertLine(clip.Id, line.Take.Key, line.Take.StartWordId, line.Take.EndWordId, line.AfterWordId);
        if (line.AfterWordId is not null || ClipParts.FirstOrDefault(part => part.Id == line.BeforePartId) is not { } next)
            return ApplyRecordingEdit(insert, feedback: _ => Feedback());

        RecordingEditResult result;
        if (Index(line.Take.EndWordId) + 1 == next.First)
            result = RecordingEdits.Apply(new RecordingEdit.TrimPart(clip.Id, next.Id, line.Take.StartWordId, next.Part.EndWordId), project);
        else
        {
            result = RecordingEdits.Apply(insert, project);
            if (result is RecordingEditResult.Applied { Details: { MadePartIds: [var inserted] } details } added)
            {
                var preceding = next.Number > 1 ? ClipParts[next.Number - 2].Id : null;
                result = RecordingEdits.Apply(new RecordingEdit.MovePart(details.ClipId, inserted, preceding), added.Project);
            }
            else if (result is RecordingEditResult.Applied) return false;
        }
        if (result is RecordingEditResult.Refused refused) { Notice = refused.Message; return false; }
        if (result is not RecordingEditResult.Applied applied || !ReplaceProject(applied.Project, "Add part")) return false;
        Announce(Feedback());
        return true;
    }

    internal IReadOnlyList<RecordingVersion> RecordingVersions(ClipPartRow part)
    {
        if (part.Recording is not { } region || RecordingMatches() is not { } matches) return [];
        var beats = matches.Beats.Select(beat => (Beat: beat, Take: beat.Takes.FirstOrDefault(take => take.Key == region.Key)))
            .Where(entry => entry.Take is not null).Select(entry => (entry.Beat, First: Index(entry.Take!.StartWordId), Last: Index(entry.Take.EndWordId)))
            .Where(entry => entry.First <= part.Last && entry.Last >= part.First).OrderBy(entry => entry.First).ToArray();
        if (beats.Length == 0 || !(beats[0].First == part.First && beats[^1].Last == part.Last) &&
            !(beats.Length == 1 && beats[0].Beat.Spans.Any(span => span.ToKey == region.Key && span.StartWordId == part.Part.StartWordId && span.EndWordId == part.Part.EndWordId))) return [];
        var versions = new List<RecordingVersion>();
        foreach (var candidate in RecordingRegions.Where(other => other != region))
        {
            var mapped = beats.Select(entry => (Span: entry.Beat.Spans.FirstOrDefault(span => span.FromKey == region.Key && span.ToKey == candidate.Key),
                Take: entry.Beat.Takes.FirstOrDefault(take => take.Key == candidate.Key))).ToArray();
            if (mapped.Any(entry => entry.Span is null || entry.Take is null) || !mapped.Zip(mapped.Skip(1)).All(pair =>
                Index(pair.First.Take!.EndWordId) + 1 == Index(pair.Second.Take!.StartWordId))) continue;
            var first = mapped[0].Span!.StartWordId;
            var last = mapped[^1].Span!.EndWordId;
            var offset = (double)candidate.OffsetSamples / RecordingClock!.SampleRate;
            versions.Add(new(candidate, first, last, mapped.SelectMany(entry => entry.Span!.ChangedWordIds).ToHashSet(),
                mapped.Sum(entry => entry.Take!.Signals.Fillers), mapped.Max(entry => entry.Take!.Signals.LongestPause),
                Words[Index(first)].Start - offset, Words[Index(last)].End - offset));
        }
        return versions;
    }

    private static RecordingEdit.SwapTake VersionEdit(string clipId, string partId, RecordingVersion version) =>
        new(clipId, partId, version.FirstId, version.LastId);

    internal Project? RecordingVersionPreview(string partId, RecordingVersion version) => ActiveClip is { } clip &&
        RecordingUnavailable(version.Recording.Key) is null &&
        RecordingEdits.Apply(VersionEdit(clip.Id, partId, version), project) is RecordingEditResult.Applied applied ? applied.Project : null;

    internal string? RecordingVersionDisabledReason(string partId, RecordingVersion version) => RecordingUnavailable(version.Recording.Key) ??
        (ActiveClip is { } clip && RecordingEdits.Apply(VersionEdit(clip.Id, partId, version), project) is RecordingEditResult.Refused refused ? refused.Message : null);

    internal string? RecordingVersionCopyReason(ClipPartRow part, RecordingVersion version) => ActiveClip is { } clip
        ? RecordingCopyReason(part, VersionEdit(clip.Id, part.Id, version)) : null;

    private string? RecordingCopyReason(ClipPartRow part, RecordingEdit edit)
    {
        if (ActiveClip is not { } clip || RecordingEdits.Apply(edit, project) is not RecordingEditResult.Applied applied ||
            applied.Project.Edits.ActiveClipId == clip.Id) return null;
        var copy = applied.Project.Edits.Clips.FirstOrDefault(row => row.Id == applied.Project.Edits.ActiveClipId);
        var name = $"{ActiveClipLabel} copy";
        var rate = (double)(RecordingClock?.SampleRate ?? 48000);
        var window = project.VoiceLab.Segments.SelectMany(segment => segment.Candidates).Select(candidate => candidate.Recipe?.Video)
            .FirstOrDefault(video => video is { Mode: VoiceLabVideoMode.Lipsync, WindowStartSample: { } start, WindowEndSample: { } end } &&
                start / rate < part.End && end / rate > part.Start);
        var lower = window?.WindowStartSample is { } startSample ? startSample / rate : part.Start;
        var upper = window?.WindowEndSample is { } endSample ? endSample / rate : part.End;
        return $"Part {part.Number} is lip-synced at {RecordingTime(lower)}–{RecordingTime(upper)}. Using another version makes a copy, “{copy?.Title ?? name}”, and keeps the paid lip sync in {ActiveClipLabel}.";
    }

    internal bool UseRecordingVersion(string partId, RecordingVersion version)
    {
        if (!CanEditParts || ActiveClip is not { } clip || RecordingUnavailable(version.Recording.Key) is not null ||
            !ApplyRecordingEdit(VersionEdit(clip.Id, partId, version), partId, $"Used version from {version.Recording.Label}")) return false;
        ChooseRecordingView(new(RecordingViewKind.Recording, version.Recording.Key), announce: false);
        Select(Index(version.FirstId));
        return true;
    }

    internal bool UseWholeRecordingAsPart(string key)
    {
        if (!CanEditParts || RecordingUnavailable(key) is not null) return false;
        var indices = Enumerable.Range(0, Words.Count).Where(index => RecordingOf(index)?.Key == key).ToArray();
        return indices.Length > 0 && ClipParts.Count < 12 && ClipParts.All(part => part.Last < indices[0] || part.First > indices[^1]) &&
            AddRecordingPart(indices[0], indices[^1]);
    }

    internal IReadOnlyList<MediaReference> RecordingCompanions => (project.Media.AdditionalSources ?? [])
        .Where(reference => RecordingRegions.All(region => region.Key != reference.ContentKey)).ToArray();

    internal string? AddRecordingReason => IsReadOnly || isLeaving ? "This project is read-only."
        : !HasTranscript ? "Transcribe the first recording before adding another."
        : RecordingRegions.Count >= 6 ? "A project can have up to six spoken recordings."
        : Busy ? "Finish the current job before adding a recording." : null;

    internal string? RemoveRecordingReason(string key)
    {
        if (IsReadOnly || isLeaving) return "This project is read-only.";
        if (RecordingEdits.Apply(new RecordingEdit.RemoveSpokenSource(key), project) is not RecordingEditResult.Refused refused) return null;
        if (RecordingRegions.FirstOrDefault(region => region.Key == key) is not { } recording) return refused.Message;
        foreach (var clip in project.Edits.Clips)
        {
            var count = clip.PlayParts.Count(part => RecordingClock?.RegionOf(part.StartWordId) == recording);
            if (count == 1) return $"Clip {Number(clip.Id)} uses 1 part from {recording.Label}. Remove that part first.";
            if (count > 1) return $"Clip {Number(clip.Id)} uses {count} parts from {recording.Label}. Remove those parts first.";
        }
        return refused.Message;
    }

    internal bool RemoveRecording(string key) => !IsReadOnly && !isLeaving && !Busy && ApplyRecordingEdit(new RecordingEdit.RemoveSpokenSource(key));

    internal string? StopMatchingRecordingLevelReason(string key) => IsReadOnly || isLeaving ? "This project is read-only." :
        Busy ? "Finish the current job first." :
        RecordingRegions.Any(region => region.Key == key && region.GainDb != 0) ? null : "This recording is already at its original level.";

    internal bool StopMatchingRecordingLevel(string key) => StopMatchingRecordingLevelReason(key) is null &&
        ReplaceProject(WithRecordingGain(project, key, 0), "Don't match level");

    private static Project WithRecordingGain(Project snapshot, string key, double gain) => snapshot with
    {
        Media = snapshot.Media with { SpokenSources = snapshot.Media.SpokenSources?.Select(source =>
            source.SourceKey == key ? source with { GainDb = gain } : source).ToArray() },
    };

    internal string[] ProposalRecordingReasons(ClipRange clip)
    {
        var suggestions = project.Ai.Results.FirstOrDefault(result => result.Id == clip.AiResultId)?.Clips;
        var proposal = clip.AiClipIndex is { } index && suggestions is not null && index >= 0 && index < suggestions.Count ? suggestions[index] : null;
        return clip.PlayParts.Select((part, partIndex) =>
        {
            var reason = part.TakeReason ?? proposal?.Parts?.FirstOrDefault(candidate => candidate.StartWordId == part.StartWordId && candidate.EndWordId == part.EndWordId)?.TakeReason;
            var label = RecordingClock?.RegionOf(part.StartWordId)?.Label;
            return string.IsNullOrWhiteSpace(reason) ? null : string.Join(" · ", new[] { $"Part {partIndex + 1}", label, reason }.OfType<string>());
        }).OfType<string>().ToArray();
    }

    internal Project WithRecordingReference(MediaReference source)
    {
        var references = (project.Media.AdditionalSources ?? []).ToList();
        var existing = references.FindIndex(reference => reference.ContentKey == source.ContentKey);
        if (existing < 0) references.Add(source); else references[existing] = source;
        return project with { Media = project.Media with { AdditionalSources = references } };
    }

    internal async Task<bool> AddSpokenRecordingAsync(MediaReference source, Transcript transcript,
        Func<Project, RecordingEdit.AddSpokenSource, CancellationToken, Task<RecordingEdit.AddSpokenSource>> match, CancellationToken ct)
    {
        var original = project;
        ct.ThrowIfCancellationRequested();
        var matched = await match(WithRecordingReference(source), new(source.ContentKey, transcript), ct);
        ct.ThrowIfCancellationRequested();
        return ReferenceEquals(original, project) && AddSpokenRecording(source, transcript, matched.GainDb);
    }

    internal bool AddSpokenRecording(MediaReference source, Transcript transcript, double? gainDb = null)
    {
        if (IsReadOnly || isLeaving || !HasTranscript || RecordingRegions.Count >= 6 || RecordingRegions.Any(region => region.Key == source.ContentKey)) return false;
        var prepared = WithRecordingReference(source);
        if (!ApplyRecordingEdit(new RecordingEdit.AddSpokenSource(source.ContentKey, transcript, GainDb: gainDb),
            announcement: $"Added recording {ProjectClock.Label(source)}", prepared: prepared)) return false;
        ChooseRecordingView(new(RecordingViewKind.Recording, source.ContentKey), announce: false);
        return true;
    }

    internal ProjectClock.Region? RecordingVoiceRegion(string? clipId = null, bool wholeScope = false)
    {
        if (!HasSeveralRecordings || RecordingClock is not { } clock) return null;
        var selection = !wholeScope && clipId is null && HasSelection;
        if (PrimaryRecordingChanged && UnavailableRenderRegion(clipId ?? state?.ActiveClipId, primaryOnly: true,
                selection: selection ? new(Words[SelectionStart].Start, Words[SelectionEnd].End) : null) is { } primary)
            return primary;
        if (selection)
        {
            var selected = VoiceRegion(Enumerable.Range(SelectionStart, SelectionEnd - SelectionStart + 1)
                .Select(RecordingOf).OfType<ProjectClock.Region>().Distinct());
            if (selected is not null) return selected;
        }
        var clip = clipId is null ? ActiveClip : state?.Clips.FirstOrDefault(candidate => candidate.Id == clipId);
        if (clip is not null) return VoiceRegion(clip.PlayParts.Select(part => clock.RegionOf(part.StartWordId)).OfType<ProjectClock.Region>());
        return clipId is null ? VoiceRegion(wholeScope ? clock.Regions : clock.Regions.Take(1)) : null;

        ProjectClock.Region? VoiceRegion(IEnumerable<ProjectClock.Region> candidates)
        {
            var regions = candidates.Where(region => region.Prefix.Length > 0).ToArray();
            return regions.FirstOrDefault(region => RecordingUnavailable(region.Key) is not null)
                ?? regions.FirstOrDefault();
        }
    }

    internal string? RecordingVoiceReason(string? clipId = null, bool wholeScope = false) => RecordingVoiceRegion(clipId, wholeScope) is { } other
        ? RecordingUnavailable(other.Key) ?? $"Voice changes work on {RecordingRegions[0].Label}'s words for now. Open {other.Label} on its own to change its voice." : null;

    internal bool LocateSpokenRecording(MediaReference previous, string path)
    {
        if (previous.ContentKey == project.Media.Source.ContentKey) return false;
        var references = project.Media.AdditionalSources?.Select(reference => reference.ContentKey == previous.ContentKey
            ? reference with { AbsolutePath = path, RelativePath = null } : reference).ToArray();
        return references is not null && ReplaceProject(project with { Media = project.Media with { AdditionalSources = references } }, "Locate recording");
    }

    internal async Task<bool> LocateRecordingAsync(IProjectStore store, MediaReference source, string path,
        string projectPath, string primaryPath, CancellationToken ct)
    {
        var (selected, stamp) = await CheckLocatedRecordingAsync(store, source, path, ct);
        ct.ThrowIfCancellationRequested();
        if (IsLeaving || RecordingReference(source.ContentKey) != source) return false;
        if (selected.Path is null)
        {
            RefuseDifferentRecording(source);
            return false;
        }
        var context = (projectPath, primaryPath);
        var cached = recordingMediaContext == context && recordingMedia is { } previous
            ? new Dictionary<MediaReference, RecordingMediaResolution>(previous) : null;
        if (!LocateSpokenRecording(source, selected.Path)) return false;
        RememberLocatedRecording(source, selected.Path, stamp);
        Notice = "";
        if (cached is not null && RecordingReference(source.ContentKey) is { } linked)
        {
            cached.Remove(source);
            cached[linked] = selected;
            PublishRecordingMedia(cached, context);
        }
        else await RefreshRecordingMediaAsync(store, projectPath, primaryPath, ct);
        return true;
    }

    private static Task<(RecordingMediaResolution Resolution, RecordingStamp? Stamp)> CheckLocatedRecordingAsync(
        IProjectStore store, MediaReference source, string path, CancellationToken ct) => Task.Run(async () =>
    {
        var stamp = ReadRecordingStamp(path);
        return (await store.CheckRecordingAsync(source, path, ct).ConfigureAwait(false), stamp);
    }, ct);

    private void RefuseDifferentRecording(MediaReference source) =>
        Notice = $"Choose the original file for {ProjectClock.Label(source)}. Your edits are safe.";

    private void RememberLocatedRecording(MediaReference source, string path, RecordingStamp? stamp)
    {
        var updated = new Dictionary<RecordingCandidate, RecordingVerification>(recordingIdentityCache);
        var candidate = new RecordingCandidate(path, source.ContentKey, source.SizeBytes);
        if (stamp is { } fileStamp) updated[candidate] = new(fileStamp, new(path));
        else updated.Remove(candidate);
        recordingIdentityCache = updated;
    }
}
