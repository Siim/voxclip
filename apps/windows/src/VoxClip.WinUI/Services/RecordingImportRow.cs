using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.Project;
using VoxClip.Media.Pipeline;

namespace VoxClip.App.Services;

internal static class RecordingImportRow
{
    internal sealed record Prepared(MediaReference? Source, Transcript? Transcript, string? ExistingProject);
    internal sealed record SavedImport(string Path, string SourceKey, string FileRevision, MediaInfo? Preview,
        SpokenEditCommands.Proposal? Retakes)
    {
        internal SavedImport? ForOpen(ProjectOpenResult opened) => FileRevision == opened.FileRevision ? this : null;
    }

    internal static async Task<SavedImport> SaveNewAsync(Project project, Transcript? transcript, MediaInfo? preview, string path,
        string autosave, ProjectStore projects, CancellationToken ct)
    {
        SpokenEditCommands.Proposal? retakes = null;
        if (transcript is not null)
        {
            project = ProjectStore.ReplaceTranscript(project, transcript);
            var proposal = SpokenEditCommands.Propose(transcript.Words);
            if (proposal.CutWordIds.Count > 0)
            {
                retakes = proposal;
                project = project with { PendingSpokenRetakes = new(proposal.CommandCount, proposal.CutWordIds.Order(StringComparer.Ordinal).ToArray()), Edits = project.Edits with
                {
                    CutWordIds = transcript.Words.Select(word => word.Id).Where(proposal.CutWordIds.Contains).ToArray()
                } };
            }
        }
        else if (project.Transcript is null) project = project with { NeedsFirstTranscription = true };
        string revision;
        try { revision = await projects.SaveWithRevisionAsync(project, path, ct).ConfigureAwait(false); }
        catch (UnauthorizedAccessException)
        {
            path = Path.Combine(autosave, project.Id + ".voxclip");
            revision = await projects.SaveWithRevisionAsync(project, path, ct).ConfigureAwait(false);
        }
        return new(path, project.Media.Source.ContentKey, revision, preview, retakes);
    }

    internal static async Task<Prepared?> PrepareAsync(FolderRecording recording, string? destination, string autosave,
        IReadOnlyList<string> recentProjects, HashSet<string> seen, IProjectStore projects,
        Func<MediaInfo?, CancellationToken, Task<Transcript?>> transcribe, CancellationToken ct)
    {
        var previewCancellation = CancellationTokenSource.CreateLinkedTokenSource(ct);
        Task<Transcript?>? transcriptTask = null;
        try
        {
            transcriptTask = transcribe(recording.Preview, previewCancellation.Token);
            var (source, existing) = await Task.Run<(MediaReference?, string?)>(async () =>
            {
                var fingerprint = await RecordingFolder.FingerprintAsync(recording.Original.Path, ct).ConfigureAwait(false);
                if (!seen.Add(fingerprint)) return (null, null);
                var existingProject = await FindExistingAsync(recording.Original.Path, fingerprint, destination, autosave, recentProjects, ct).ConfigureAwait(false);
                if (existingProject is not null) return (null, existingProject);
                return (await RecordingFolder.PrepareOriginalAsync(recording, fingerprint, destination, projects, ct).ConfigureAwait(false), null);
            }, ct).ConfigureAwait(false);
            if (existing is not null) return new(null, null, existing);
            if (source is null) return null;
            return new(source, await transcriptTask.ConfigureAwait(false), null);
        }
        finally
        {
            if (transcriptTask is { IsCompleted: false }) _ = StopPreviewAsync(previewCancellation, transcriptTask);
            else
            {
                _ = transcriptTask?.Exception;
                previewCancellation.Dispose();
            }
        }
    }

    private static async Task StopPreviewAsync(CancellationTokenSource cancellation, Task transcript)
    {
        using (cancellation)
        {
            try { await Task.WhenAll(cancellation.CancelAsync(), transcript).ConfigureAwait(false); }
            catch (Exception error) when (error is not OutOfMemoryException) { }
        }
    }

    private static async Task<string?> FindExistingAsync(string original, string fingerprint, string? destination, string autosave,
        IReadOnlyList<string> recentProjects, CancellationToken ct)
    {
        var nearby = destination is null
            ? new[] { Path.ChangeExtension(original, ".voxclip") }.Concat(ProjectPaths(Path.GetDirectoryName(original)!, Path.GetFileNameWithoutExtension(original) + " *.voxclip"))
            : ProjectPaths(destination, $"*--{fingerprint}*.voxclip");
        foreach (var path in nearby.Concat(recentProjects).Concat(ProjectPaths(autosave, "*.voxclip")).Distinct(StringComparer.OrdinalIgnoreCase))
        {
            ct.ThrowIfCancellationRequested();
            if (!File.Exists(path)) continue;
            try
            {
                var project = ProjectSerialization.Deserialize(await File.ReadAllTextAsync(path, ct).ConfigureAwait(false));
                if (project.Media.Source.RecordingHash == fingerprint) return path;
            }
            catch (Exception error) when (error is VoxClipException or IOException or UnauthorizedAccessException) { }
        }
        return null;
    }

    private static string[] ProjectPaths(string directory, string pattern)
    {
        try { return Directory.GetFiles(directory, pattern); }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return []; }
    }
}
