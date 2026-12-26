using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using ProjectModel = VoxClip.Core.Domain.Shared.Project;
using TranscriptModel = VoxClip.Core.Domain.Transcript.Transcript;
namespace VoxClip.Core.Services.Project;

/// <summary>Project load plus cleaned-reference warnings; editing §10.4.</summary>
public sealed record ProjectOpenResult(ProjectModel Project, string? ResolvedMediaPath, bool IsReadOnly, IReadOnlyList<string> Warnings)
{
    /// <summary>Digest of the saved JSON before in-memory cleanup and media relinking.</summary>
    public string? FileRevision { get; init; }
}
/// <summary>A relink decision and its accepted document, without saving it.</summary>
public sealed record ProjectRelinkResult(RelinkDecision Decision, ProjectModel? Project);
/// <summary>The verified recording path, or why none of the candidates matched.</summary>
/// <param name="Path">Path with the saved recording identity, if found.</param>
/// <param name="Changed">A candidate held different content and no candidate matched.</param>
public readonly record struct RecordingMediaResolution(string? Path, bool Changed = false);
/// <summary>Atomic project persistence and relinking boundary; editing §10.</summary>
public interface IProjectStore
{
    /// <summary>Load and validate; missing media never discards saved edits.</summary>
    Task<ProjectOpenResult> LoadAsync(string path, CancellationToken ct);
    /// <summary>Atomic UTF8 save, recomputing relativePath and writer identity.</summary>
    Task SaveAsync(ProjectModel project, string path, CancellationToken ct);
    /// <summary>Resolve source by absolute path, relative path, then explicit user relink.</summary>
    Task<string?> ResolveMediaAsync(MediaReference source, string projectPath, CancellationToken ct);
    /// <summary>Resolve a recording's identity, including a fallback beside the primary recording.</summary>
    Task<RecordingMediaResolution> ResolveRecordingAsync(MediaReference source, string projectPath, string? primaryPath, CancellationToken ct,
        Func<MediaReference, string, CancellationToken, Task<RecordingMediaResolution>>? check = null);
    /// <summary>Check the saved identity of a recording against the file at a single path.</summary>
    Task<RecordingMediaResolution> CheckRecordingAsync(MediaReference source, string path, CancellationToken ct);
    /// <summary>Compute the shared content key, not a whole-file SHA256; architecture §8.1.</summary>
    Task<string> ComputeContentKeyAsync(string mediaPath, IProgress<double>? progress, CancellationToken ct);
    /// <summary>Relink an explicitly selected file, preserving transcript, edits and source duration.</summary>
    Task<ProjectRelinkResult> RelinkAsync(ProjectModel project, string mediaPath, MediaInfo probe, bool confirmedDifferent, CancellationToken ct);
}
/// <summary>Schema-v1 validation, reference cleanup, source resolution and atomic storage, editing §10.</summary>
public sealed class ProjectStore : IProjectStore
{
    private readonly SemaphoreSlim writer = new(1, 1);
    private readonly string appVersion;

    /// <summary>Use the entry assembly version, with a schema-valid fallback.</summary>
    public ProjectStore() : this(AppVersion.Current) { }

    /// <summary>Inject the runtime version; missing, blank or invalid values persist as 0.0.0.</summary>
    public ProjectStore(string? appVersion) => this.appVersion = AppVersion.ResolveProjectWriter(appVersion);

    /// <inheritdoc />
    public async Task<ProjectRelinkResult> RelinkAsync(ProjectModel project, string mediaPath, MediaInfo probe, bool confirmedDifferent, CancellationToken ct)
    {
        var key = await ComputeContentKeyAsync(mediaPath, null, ct).ConfigureAwait(false);
        var size = new FileInfo(mediaPath).Length;
        var source = project.Media.Source;
        var oldKey = source.ContentKey;
        var decision = Relinking.Decide(source.SizeBytes, source.ContentKey, source.DurationSeconds, size, key, probe.DurationSeconds, confirmedDifferent);
        if (decision is RelinkDecision.NeedsConfirmation or RelinkDecision.Refused) return new(decision, null);
        source = source with { AbsolutePath = Path.GetFullPath(mediaPath) };
        if (decision == RelinkDecision.Different) source = source with { SizeBytes = size, ContentKey = key, Video = probe.Video, Audio = probe.Audio };
        return new(decision, project with { Media = decision == RelinkDecision.Different ? new(source) : project.Media with { Source = source },
            Notes = decision == RelinkDecision.Different
                ? project.Notes?.Where(note => note.RecordingKey == oldKey).Select(note => note with { RecordingKey = key }).ToArray()
                : project.Notes,
            ContextDemo = decision == RelinkDecision.Different ? null : project.ContextDemo,
            MotionCues = decision == RelinkDecision.Different ? [] : project.MotionCues });
    }

    /// <summary>After consumer confirmation, replace words and clear transcript-dependent project data, editing §10.5.</summary>
    public static ProjectModel ReplaceTranscript(ProjectModel project, TranscriptModel transcript)
        => project with { Transcript = transcript, Edits = new(transcript.Refined ? 0.8 : 1.0, project.Edits.PauseKeepSeconds, [], [],
            new Dictionary<string, string>(StringComparer.Ordinal), [], null), Ai = new([]), Share = new(new Dictionary<string, string>(StringComparer.Ordinal)),
            VoiceLab = project.VoiceLab with { Segments = [], WholeClipRevoices = null }, ContextDemo = null, MotionCues = [],
            Music = project.Music.Where(entry => entry.ClipId is null).ToArray(), ClipEffects = [], ClipControls = [], CaptionTranslations = [],
            Scenes = [] };

    /// <inheritdoc />
    public async Task<ProjectOpenResult> LoadAsync(string path, CancellationToken ct)
    {
        try
        {
            var json = await AtomicFile.ReadAllTextAsync(path, new UTF8Encoding(false, true), ct).ConfigureAwait(false);
            var project = AgentTurns.RecoveringAfterRelaunch(ProjectSerialization.Deserialize(json));
            var warnings = new List<string>();
            project = EditingProject.Clean(project, warnings);
            var resolved = await ResolveMediaAsync(project.Media.Source, path, ct).ConfigureAwait(false);
            if (resolved is not null) project = project with { Media = project.Media with { Source = project.Media.Source with { AbsolutePath = resolved } } };
            return new(project, resolved, resolved is null, warnings) { FileRevision = FileRevision(json) };
        }
        catch (OperationCanceledException) { throw; }
        catch (VoxClipException) { throw; }
        catch (VoiceLabProjectException) { throw; }
        catch (Exception exception)
        {
            throw new VoxClipException(VoxClipErrorCode.ProjectUnreadable, "This project file can't be read. Your media and saved edits are unchanged.", exception);
        }
    }
    /// <inheritdoc />
    public Task SaveAsync(ProjectModel project, string path, CancellationToken ct) => SaveJsonAsync(project, path, ct);

    /// <summary>Saves a project atomically, optionally refusing to replace the destination.</summary>
    public Task SaveAsync(ProjectModel project, string path, CancellationToken ct, bool overwrite) => SaveJsonAsync(project, path, ct, overwrite);

    /// <summary>Saves atomically and identifies that exact revision for the first folder-import open.</summary>
    public async Task<string> SaveWithRevisionAsync(ProjectModel project, string path, CancellationToken ct) =>
        FileRevision(await SaveJsonAsync(project, path, ct).ConfigureAwait(false));

    private static string FileRevision(string json) => Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(json)));

    private async Task<string> SaveJsonAsync(ProjectModel project, string path, CancellationToken ct, bool overwrite = true)
    {
        await writer.WaitAsync(ct).ConfigureAwait(false);
        try { return await SaveSnapshotAsync(project, path, ct, overwrite).ConfigureAwait(false); }
        finally { writer.Release(); }
    }

    private async Task<string> SaveSnapshotAsync(ProjectModel project, string path, CancellationToken ct, bool overwrite = true)
    {
        ct.ThrowIfCancellationRequested();
        var directory = Path.GetDirectoryName(Path.GetFullPath(path))!;
        var source = project.Media.Source;
        var relative = RelativePath(directory, source.AbsolutePath);
        project = EditingProject.Clean(project, []);
        var referenced = project.Edits.Clips.Where(clip => clip.AiResultId is not null).Select(clip => clip.AiResultId).ToHashSet(StringComparer.Ordinal);
        var newest = project.Ai.Results.Select((result, index) => (result, index))
            .OrderByDescending(pair => pair.result.CreatedAt).ThenByDescending(pair => pair.index).Take(10).Select(pair => pair.result.Id).ToHashSet(StringComparer.Ordinal);
        project = project with { ModifiedAt = DateTimeOffset.UtcNow, SavedBy = new("VoxClip", appVersion, OperatingSystem.IsWindows() ? "windows" : "macos"),
            Media = project.Media with { Source = source with { RelativePath = relative } },
            Ai = new(project.Ai.Results.Where(result => referenced.Contains(result.Id) || newest.Contains(result.Id)).ToArray()) };
        var json = ProjectSerialization.SerializeForSave(project);
        ProjectValidation.Validate(json);
        await AtomicFile.WriteAsync(path, json, ct, overwrite: overwrite).ConfigureAwait(false);
        return json;
    }
    /// <inheritdoc />
    public async Task<string?> ResolveMediaAsync(MediaReference source, string projectPath, CancellationToken ct) =>
        (await ResolveRecordingAsync(source, projectPath, null, ct).ConfigureAwait(false)).Path;

    /// <inheritdoc />
    public async Task<RecordingMediaResolution> ResolveRecordingAsync(MediaReference source, string projectPath, string? primaryPath, CancellationToken ct,
        Func<MediaReference, string, CancellationToken, Task<RecordingMediaResolution>>? check = null)
    {
        ct.ThrowIfCancellationRequested();
        // Classify the project's full path, so a relative --open path probes like the absolute one (editing 10.3).
        string fullProjectPath;
        try { fullProjectPath = Path.GetFullPath(projectPath); }
        catch (Exception exception) when (exception is ArgumentException or NotSupportedException or PathTooLongException) { return default; }
        var candidates = new List<string> { source.AbsolutePath };
        if (source.RelativePath is { } relative && RelativeCandidate(Path.GetDirectoryName(fullProjectPath)!, relative) is { } candidatePath)
            candidates.Add(candidatePath);
        if (primaryPath is not null && Path.GetDirectoryName(primaryPath) is { } primaryDirectory)
        {
            var name = Path.GetFileName(source.AbsolutePath.Replace('\\', '/'));
            if (RelativeCandidate(primaryDirectory, name) is { } sibling) candidates.Add(sibling);
        }
        var unresolved = default(RecordingMediaResolution);
        foreach (var candidate in candidates.Distinct(OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal))
        {
            ct.ThrowIfCancellationRequested();
            if (OperatingSystem.IsWindows() ? !CanAutoProbeMediaPath(candidate, fullProjectPath) : !Path.IsPathFullyQualified(candidate)) continue;
            var identity = await (check ?? CheckRecordingAsync)(source, candidate, ct).ConfigureAwait(false);
            if (identity.Path is not null) return identity;
            if (identity.Changed) unresolved = identity;
        }
        return unresolved;
    }

    /// <inheritdoc />
    public async Task<RecordingMediaResolution> CheckRecordingAsync(MediaReference source, string path, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        try
        {
            var file = new FileInfo(path);
            if (!file.Exists) return default;
            if (file.Length != source.SizeBytes || await ComputeContentKeyAsync(path, null, ct).ConfigureAwait(false) != source.ContentKey)
                return new(null, Changed: true);
            return new(file.FullName);
        }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException) { return default; }
    }
    /// <inheritdoc />
    public async Task<string> ComputeContentKeyAsync(string mediaPath, IProgress<double>? progress, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        await using var stream = new FileStream(mediaPath, FileMode.Open, FileAccess.Read, FileShare.Read, 65536, FileOptions.Asynchronous | FileOptions.RandomAccess);
        var length = stream.Length;
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        hash.AppendData(Encoding.UTF8.GetBytes("voxclip-source-v1\n" + length.ToString(CultureInfo.InvariantCulture) + "\n"));
        var whole = length < 2 * 1048576;
        var toHash = whole ? length : 2 * 1048576;
        long consumed = 0;
        var buffer = new byte[65536];
        progress?.Report(0);
        await Append(whole ? length : 1048576).ConfigureAwait(false);
        if (!whole) { stream.Position = length - 1048576; await Append(1048576).ConfigureAwait(false); }
        ct.ThrowIfCancellationRequested();
        progress?.Report(1);
        return Convert.ToHexStringLower(hash.GetHashAndReset());

        async Task Append(long remaining)
        {
            while (remaining > 0)
            {
                var count = await stream.ReadAsync(buffer.AsMemory(0, (int)Math.Min(remaining, buffer.Length)), ct).ConfigureAwait(false);
                if (count == 0) throw new IOException("The source changed while hashing.");
                hash.AppendData(buffer, 0, count);
                remaining -= count;
                consumed += count;
                progress?.Report((double)consumed / toHash);
            }
        }
    }

    internal static bool CanAutoProbeMediaPath(string candidate, string projectPath)
    {
        var candidateRoot = WindowsAutoProbeRoot(candidate);
        var projectRoot = WindowsAutoProbeRoot(projectPath);
        return candidateRoot is not null && projectRoot is not null &&
            (candidateRoot.Length == 3 || string.Equals(candidateRoot, projectRoot, StringComparison.OrdinalIgnoreCase));
    }

    private static string? WindowsAutoProbeRoot(string path)
    {
        path = path.Replace('/', '\\');
        if (path.Length >= 3 && char.IsAsciiLetter(path[0]) && path[1] == ':' && path[2] == '\\') return path[..3];
        if (!path.StartsWith(@"\\", StringComparison.Ordinal) || path.Length < 5 || path[2] is '?' or '.') return null;
        var serverEnd = path.IndexOf('\\', 2);
        if (serverEnd <= 2) return null;
        var shareEnd = path.IndexOf('\\', serverEnd + 1);
        return shareEnd > serverEnd + 1 ? path[..(shareEnd + 1)] : null;
    }

    private static string? RelativePath(string directory, string absolute)
    {
        if (!Path.IsPathFullyQualified(absolute)) return null;
        if (!string.Equals(Path.GetPathRoot(directory), Path.GetPathRoot(absolute), OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal)) return null;
        var relative = Path.GetRelativePath(directory, absolute).Replace(Path.DirectorySeparatorChar, '/');
        return RelativeCandidate(directory, relative) is null ? null : relative;
    }

    private static string? RelativeCandidate(string directory, string relative)
    {
        if (relative.Length == 0 || relative[0] is '/' or '\\' || relative.Contains(':') || relative.Contains('\\') || Path.IsPathRooted(relative)) return null;
        try
        {
            var candidate = Path.GetFullPath(Path.Join(directory, relative.Replace('/', Path.DirectorySeparatorChar)));
            var resolved = Path.GetRelativePath(directory, candidate);
            return Path.IsPathRooted(resolved) ? null : candidate;
        }
        catch (Exception exception) when (exception is ArgumentException or NotSupportedException or IOException) { return null; }
    }

}
