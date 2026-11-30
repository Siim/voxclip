using System.Security.Cryptography;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Project;

namespace VoxClip.Media.Pipeline;

/// <summary>A folder row; its preview is never part of the project reference.</summary>
public sealed record FolderRecording(MediaInfo Original, long Bytes, DateTime ModifiedUtc, MediaInfo? Preview)
{
    /// <summary>The media for listing, thumbnails and first-pass analysis.</summary>
    public MediaInfo Analysis => Preview ?? Original;
}

internal readonly record struct RecordingAudioRange(long TimelineStartMicroseconds, long DurationMicroseconds)
{
    internal bool Matches(RecordingAudioRange other) => DurationMicroseconds > 0 && other.DurationMicroseconds > 0 &&
        Math.Abs((decimal)TimelineStartMicroseconds - other.TimelineStartMicroseconds) <= 50_000 &&
        Math.Abs((decimal)DurationMicroseconds - other.DurationMicroseconds) <= 50_000;
}

/// <summary>Scan for recordings and prepare original-only media references for folder import.</summary>
public static class RecordingFolder
{
    private static readonly EnumerationOptions ScanOptions = new()
    {
        RecurseSubdirectories = true,
        IgnoreInaccessible = false,
        AttributesToSkip = FileAttributes.Hidden | FileAttributes.System | FileAttributes.ReparsePoint
    };

    /// <summary>Read metadata without hashing or copying the recordings.</summary>
    public static Task<IReadOnlyList<FolderRecording>> ScanAsync(string folder, FfmpegMediaProbe probe, CancellationToken ct) => Task.Run(async () =>
    {
        var originals = new List<FileInfo>();
        var sidecars = new List<FileInfo>();
        foreach (var file in new DirectoryInfo(folder).EnumerateFiles("*", ScanOptions))
        {
            ct.ThrowIfCancellationRequested();
            if (file.Name.StartsWith('.') || file.Name.StartsWith("~$", StringComparison.Ordinal)) continue;
            if (IsRecording(file)) originals.Add(file);
            else if (file.Extension.Equals(".lrf", StringComparison.OrdinalIgnoreCase)) sidecars.Add(file);
        }
        var byStem = originals.ToLookup(StemKey);
        var previewsByStem = sidecars.ToLookup(StemKey);
        var rows = new List<FolderRecording>();
        foreach (var file in originals.OrderByDescending(file => file.LastWriteTimeUtc).ThenBy(file => file.FullName, StringComparer.OrdinalIgnoreCase))
        {
            ct.ThrowIfCancellationRequested();
            if (await TryProbeAsync(probe, file.FullName, ct).ConfigureAwait(false) is not { } original || original.Media.Video is null) continue;
            MediaInfo? preview = null;
            var stem = StemKey(file);
            if (byStem[stem].Count() == 1 && previewsByStem[stem].Take(2).ToArray() is [var sidecar] &&
                await TryProbeAsync(probe, sidecar.FullName, ct).ConfigureAwait(false) is { } candidate &&
                candidate.Media is { Video.Width: > 0, Video.Height: > 0, Audio.SampleRate: > 0, Audio.Channels: > 0 } &&
                original.AudioRange is { } originalAudio && candidate.AudioRange is { } previewAudio && originalAudio.Matches(previewAudio))
                preview = candidate.Media;
            rows.Add(new(original.Media, file.Length, file.LastWriteTimeUtc, preview));
        }
        return (IReadOnlyList<FolderRecording>)rows;
    }, ct);

    private static (string? Directory, string Stem) StemKey(FileInfo file) =>
        (file.DirectoryName, Path.GetFileNameWithoutExtension(file.Name).ToUpperInvariant());

    private static bool IsRecording(FileInfo file) => !file.Name.Contains(".partial", StringComparison.OrdinalIgnoreCase) &&
        (file.Extension.Equals(".mp4", StringComparison.OrdinalIgnoreCase) || file.Extension.Equals(".mov", StringComparison.OrdinalIgnoreCase) ||
         file.Extension.Equals(".m4v", StringComparison.OrdinalIgnoreCase));

    private static async Task<(MediaInfo Media, RecordingAudioRange? AudioRange)?> TryProbeAsync(FfmpegMediaProbe probe, string path, CancellationToken ct)
    {
        try { return await probe.ProbeRecordingAsync(path, ct).ConfigureAwait(false); }
        catch (VoxClipException error) when (error.Code is VoxClipErrorCode.DecodeFailed or VoxClipErrorCode.MediaMissing or VoxClipErrorCode.UnsupportedContainer) { return null; }
        catch (IOException) { return null; }
        catch (UnauthorizedAccessException) { return null; }
    }

    /// <summary>Hash all bytes of an original for duplicate detection, not project relinking.</summary>
    public static async Task<string> FingerprintAsync(string path, CancellationToken ct)
    {
        await using var input = File.OpenRead(path);
        return Convert.ToHexStringLower(await SHA256.HashDataAsync(input, ct).ConfigureAwait(false));
    }

    /// <summary>Optionally copy the original, then produce the media reference used by the project.</summary>
    public static async Task<MediaReference> PrepareOriginalAsync(FolderRecording recording, string fingerprint, string? destination,
        IProjectStore projects, CancellationToken ct)
    {
        var path = recording.Original.Path;
        var file = new FileInfo(path);
        if (file.Length != recording.Bytes || file.LastWriteTimeUtc != recording.ModifiedUtc)
            throw Changed();
        if (destination is not null) path = await CopyOriginalAsync(path, fingerprint, destination, ct).ConfigureAwait(false);
        var original = recording.Original;
        var contentKey = await projects.ComputeContentKeyAsync(path, null, ct).ConfigureAwait(false);
        return new(path, Path.GetFileName(path), recording.Bytes, original.DurationSeconds, contentKey, original.Video, original.Audio)
        {
            RecordingHash = fingerprint
        };
    }

    private static async Task<string> CopyOriginalAsync(string original, string fingerprint, string destination, CancellationToken ct)
    {
        Directory.CreateDirectory(destination);
        foreach (var file in new DirectoryInfo(destination).EnumerateFiles($"*--{fingerprint}.*"))
            if (IsRecording(file) && await FingerprintAsync(file.FullName, ct).ConfigureAwait(false) == fingerprint) return file.FullName;
        var name = Path.GetFileNameWithoutExtension(original);
        var target = Path.Combine(destination, $"{name[..Math.Min(name.Length, 100)]}--{fingerprint}{Path.GetExtension(original).ToLowerInvariant()}");
        var partial = Path.Combine(destination, $".copy-{Guid.NewGuid():N}.partial");
        try
        {
            await using (var input = new FileStream(original, FileMode.Open, FileAccess.Read, FileShare.Read, 65536, FileOptions.Asynchronous | FileOptions.SequentialScan))
            await using (var output = new FileStream(partial, FileMode.CreateNew, FileAccess.Write, FileShare.None, 65536, FileOptions.Asynchronous))
                await input.CopyToAsync(output, ct).ConfigureAwait(false);
            if (await FingerprintAsync(partial, ct).ConfigureAwait(false) != fingerprint) throw Changed();
            ct.ThrowIfCancellationRequested();
            File.Move(partial, target, overwrite: true);
            return target;
        }
        finally { File.Delete(partial); }
    }

    private static VoxClipException Changed() => new(VoxClipErrorCode.DecodeFailed, "Recording changed after it was scanned");
}
