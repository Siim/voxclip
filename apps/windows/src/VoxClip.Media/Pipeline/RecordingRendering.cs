using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Project;
using VoxClip.Media.Ffmpeg;
using FFmpeg.AutoGen;

namespace VoxClip.Media.Pipeline;

/// <summary>A required recording could not be resolved or opened because its file is missing or changed.</summary>
/// <param name="sourceKey">Identity of the recording required by the render.</param>
/// <param name="label">Display label for that recording.</param>
/// <param name="changedOnDisk">The binding's identity result, or null if the failure did not verify identity.</param>
public sealed class RecordingSourceMissingException(string sourceKey, string label, bool? changedOnDisk = null)
    : VoxClipException(VoxClipErrorCode.MediaMissing, changedOnDisk is true
        ? $"{label} changed on disk. Locate the original to use its words."
        : $"{label} is missing. Locate it to use its words.")
{
    /// <summary>Identity of the recording required by the render.</summary>
    public string SourceKey { get; } = sourceKey;
    /// <summary>Whether this binding found a different file, or null if it did not verify identity.</summary>
    public bool? ChangedOnDisk { get; } = changedOnDisk;
}

/// <summary>Bind a planned story to verified files for both preview and export.</summary>
public static class RecordingRendering
{
    /// <summary>Read the same recorded profile that the video decoder uses.</summary>
    public static string? DetectCameraLog(string localPath)
    {
        using var session = new DecodeSession(localPath, AVMediaType.AVMEDIA_TYPE_VIDEO);
        return VideoDecoder.DetectCameraLog(session, localPath);
    }

    /// <summary>Verified local files for clock-addressed caches; a missing file has no cache input.</summary>
    public static Task<IReadOnlyDictionary<string, MediaReference>> AvailableAsync(Project project, IProjectStore store,
        string projectPath, CancellationToken ct, string? primaryPath = null) => Task.Run<IReadOnlyDictionary<string, MediaReference>>(async () =>
    {
        var resolved = new Dictionary<string, MediaReference>(StringComparer.Ordinal);
        var primary = project.Media.Source;
        var primaryFile = await store.ResolveMediaAsync(primary with { AbsolutePath = primaryPath ?? primary.AbsolutePath }, projectPath, ct)
            .ConfigureAwait(false);
        foreach (var region in ProjectClock.Build(project).Regions)
        {
            if (Reference(project, region.Key) is not { } reference) continue;
            var path = region.Key == primary.ContentKey ? primaryFile : (await store.ResolveRecordingAsync(reference,
                projectPath, primaryFile ?? primaryPath ?? primary.AbsolutePath, ct).ConfigureAwait(false)).Path;
            if (path is not null)
                resolved.Add(region.Key, reference with { AbsolutePath = path });
        }
        return resolved;
    }, ct);

    /// <summary>Resolve the recordings actually used by the kept spans, without opening unused companions.</summary>
    public static async Task<ComposeSnapshot> BindAsync(Project project, ComposeSnapshot snapshot, IProjectStore store,
        string projectPath, CancellationToken ct, IReadOnlyDictionary<MediaReference, RecordingMediaResolution>? recordingMedia = null)
    {
        snapshot = snapshot with
        {
            PrimaryRecordingKey = project.Media.Source.ContentKey,
            RecordingLogChoices = RecordingLogChoice.Read(project.Extensions),
            DLogMLut = new ImportedLutLibrary().DLogMDefault,
        };
        if (project.Media.SpokenSources is not { Count: > 0 }) return snapshot;
        var clock = ProjectClock.Build(project);
        var primary = project.Media.Source;
        var primaryReference = primary with { AbsolutePath = snapshot.Media.Path };
        RecordingMediaResolution? primaryResolution = recordingMedia is not null && recordingMedia.TryGetValue(primaryReference, out var checkedPrimary)
            ? checkedPrimary : null;
        var primaryFile = primaryResolution is { } verifiedPrimary ? verifiedPrimary.Path
            : await store.ResolveMediaAsync(primaryReference, projectPath, ct).ConfigureAwait(false);
        var primaryPath = primaryFile ?? snapshot.Media.Path;
        var resolved = new Dictionary<string, RecordingRenderSource>(StringComparer.Ordinal);
        var spanSources = new RecordingRenderSource[snapshot.Plan.Kept.Count];
        for (var index = 0; index < spanSources.Length; index++)
        {
            var span = snapshot.Plan.Kept[index];
            if (clock.RegionAt(span.StartSample) is not { } region || span.EndSample > region.EndSample)
                throw new VoxClipException(VoxClipErrorCode.DecodeFailed, "A part comes from one recording.");
            if (!resolved.TryGetValue(region.Key, out var source))
            {
                var reference = region.Key == primary.ContentKey ? primaryReference : Reference(project, region.Key);
                if (reference is null) throw new RecordingSourceMissingException(region.Key, region.Label);
                var path = region.Key == primary.ContentKey ? primaryFile
                    : recordingMedia is not null && recordingMedia.TryGetValue(reference, out var checkedMedia) ? checkedMedia.Path
                    : (await store.ResolveRecordingAsync(reference, projectPath, primaryPath, ct).ConfigureAwait(false)).Path;
                if (path is null)
                    throw new RecordingSourceMissingException(region.Key, region.Label, region.Key == primary.ContentKey ? primaryResolution?.Changed : null);
                resolved.Add(region.Key, source = new(region.Key, region.Label, path, region.OffsetSamples, region.DurationSamples,
                    region.GainDb, reference.Video?.RotationDegrees ?? 0));
            }
            spanSources[index] = source;
        }
        foreach (var spans in spanSources.Zip(snapshot.Plan.Kept).GroupBy(pair => pair.First.ContentKey))
        {
            long end = -1;
            foreach (var span in spans.Select(pair => pair.Second).OrderBy(span => span.StartSample))
            {
                if (span.StartSample < end) throw new VoxClipException(VoxClipErrorCode.DecodeFailed, "Story parts cannot overlap in one recording.");
                end = span.EndSample;
            }
        }
        return snapshot with { SpanSources = spanSources, Media = snapshot.Media with { Path = primaryPath } };
    }

    internal static VoxClipException RecordingMissing(string label) => new(VoxClipErrorCode.MediaMissing,
        $"{label} is missing. Locate it to use its words.");

    internal static string RequirePath(RecordingRenderSource source) => File.Exists(source.Path) ? source.Path :
        throw new RecordingSourceMissingException(source.ContentKey, source.Label);

    internal static async Task<string> RequirePathAsync(Project project, ProjectClock.Region region, IProjectStore store, string projectPath,
        CancellationToken ct)
    {
        if (Reference(project, region.Key) is not { } reference) throw RecordingMissing(region.Label);
        var primary = project.Media.Source;
        var primaryPath = region.Key == primary.ContentKey ? null :
            await store.ResolveMediaAsync(primary, projectPath, ct).ConfigureAwait(false) ?? primary.AbsolutePath;
        return (await store.ResolveRecordingAsync(reference, projectPath, primaryPath, ct).ConfigureAwait(false)).Path
            ?? throw RecordingMissing(region.Label);
    }

    private static MediaReference? Reference(Project project, string key) => key == project.Media.Source.ContentKey ? project.Media.Source :
        project.Media.AdditionalSources?.FirstOrDefault(candidate => candidate.ContentKey == key);
}

internal sealed class RecordingVideo(string primaryPath, bool hardware = true) : IDisposable
{
    private readonly Dictionary<(string Key, int Stream), VideoDecoder> decoders = [];

    internal PixelBuffer Read(RecordingRenderSource? source, double localTime, CancellationToken ct, int stream = 0)
    {
        var key = (source?.ContentKey ?? "", stream);
        if (!decoders.TryGetValue(key, out var decoder))
            decoders.Add(key, decoder = new(source is null ? primaryPath : RecordingRendering.RequirePath(source), hardware));
        return decoder.ReadAt(localTime, false, ct);
    }

    internal StoryPictureFrames? ReadStory(ComposeSnapshot snapshot, double editedTime, CancellationToken ct)
    {
        if (snapshot.Clip is not { StoryPictureJoins.Count: > 0 } clip || snapshot.Timeline is not RenderTimeline.Legacy) return null;
        var rate = snapshot.Plan.SampleRate;
        foreach (var join in clip.StoryPictureJoins)
        {
            if (join.HalfLength == 0) continue;
            var delta = editedTime * rate - join.Seam;
            if (delta < -join.HalfLength || delta >= join.HalfLength) continue;
            var before = snapshot.RecordingAt(join.Outgoing.EndSample - 1);
            var after = snapshot.RecordingAt(join.Incoming.StartSample);
            var beforeTime = (join.Outgoing.EndSample + delta) / rate;
            var afterTime = (join.Incoming.StartSample + delta) / rate;
            return new(join.Kind, (delta + join.HalfLength) / (2 * join.HalfLength),
                new(Read(before, before?.LocalTime(beforeTime, rate) ?? beforeTime, ct, 1), before?.ContentKey, before?.RotationDegrees,
                    clip.PartReframeAt((join.Outgoing.StartSample + join.Outgoing.EndSample) / (2 * rate))),
                new(Read(after, after?.LocalTime(afterTime, rate) ?? afterTime, ct, 2), after?.ContentKey, after?.RotationDegrees,
                    clip.PartReframeAt((join.Incoming.StartSample + join.Incoming.EndSample) / (2 * rate))));
        }
        return null;
    }

    public void Dispose()
    {
        foreach (var decoder in decoders.Values) decoder.Dispose();
    }
}
