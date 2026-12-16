using System.Text;
using System.Text.Json;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Services.Project;

/// <summary>One instance per app-data directory serializes changes to the local summary file.</summary>
public sealed class ProjectSummaryFile(string dataDirectory) : IDisposable
{
    private readonly string path = Path.Combine(dataDirectory, "project-summaries.json");
    private readonly SemaphoreSlim gate = new(1, 1);

    /// <summary>Return an empty cache on first use or corrupt JSON, but propagate I/O and cancellation errors.</summary>
    public async Task<ProjectSummaryStore> LoadAsync(CancellationToken ct)
    {
        try
        {
            var content = await AtomicFile.ReadAllTextAsync(path, Encoding.UTF8, ct).ConfigureAwait(false);
            return JsonSerializer.Deserialize(content, ProjectSummaryJsonContext.Default.ProjectSummaryStore) ?? new();
        }
        catch (Exception error) when (error is FileNotFoundException or DirectoryNotFoundException or JsonException)
        {
            return new();
        }
    }

    /// <summary>Apply a change to the latest snapshot and replace the file atomically.</summary>
    public async Task UpdateAsync(Action<ProjectSummaryStore> change, CancellationToken ct)
    {
        await gate.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            var store = await LoadAsync(ct).ConfigureAwait(false);
            change(store);
            var content = JsonSerializer.Serialize(store, ProjectSummaryJsonContext.Default.ProjectSummaryStore);
            await AtomicFile.WriteAsync(path, content, ct).ConfigureAwait(false);
        }
        finally { gate.Release(); }
    }

    /// <inheritdoc />
    public void Dispose() => gate.Dispose();
}
