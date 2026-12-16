namespace VoxClip.Core.Domain.Shared;

/// <summary>The open editor's current snapshot and transient job flags.</summary>
public sealed record ProjectActivityLive(ProjectSummary Summary, bool IsTranscribing = false, bool IsExporting = false,
    bool IsClaudeWorking = false);

/// <summary>Activity sections in display order.</summary>
public enum ProjectActivityKind
{
    /// <summary>File warnings, actionable decisions or failed jobs.</summary>
    NeedsYou,
    /// <summary>Live or last saved unfinished work.</summary>
    InProgress,
    /// <summary>Everything else.</summary>
    Ready
}

/// <summary>A nonempty section of the Activity view.</summary>
public sealed record ProjectActivitySection(ProjectActivityKind Kind, IReadOnlyList<ShelfReference> Rows);

/// <summary>Dispatch projection over the full shelf, independent of Library disclosure state.</summary>
public static class ProjectActivityProjection
{
    /// <summary>Prefer the matching live editor, then order by open project, recency and first appearance.</summary>
    public static IReadOnlyList<ProjectActivitySection> Project(ShelfInput shelf, IEnumerable<ProjectSummary> summaries,
        ProjectActivityLive? live = null, IReadOnlyDictionary<string, ShelfFileState>? files = null)
    {
        var cache = new Dictionary<string, ProjectSummary>(StringComparer.Ordinal);
        foreach (var summary in summaries) cache[summary.ProjectId] = summary;
        if (live?.Summary.ProjectId != shelf.Open?.Id) live = null;
        if (live is not null) cache[live.Summary.ProjectId] = live.Summary;
        var references = shelf.Open is null ? shelf.Recent : shelf.Recent.Prepend(shelf.Open);
        var sections = new Dictionary<ProjectActivityKind, List<ShelfReference>>();
        foreach (var row in references.Concat(shelf.Groups.Concat(shelf.History).SelectMany(group => group.Members))
                     .DistinctBy(row => row.Id, StringComparer.Ordinal))
        {
            var summary = cache.GetValueOrDefault(row.Id);
            var current = row.Id == shelf.Open?.Id ? live : null;
            ProjectActivityKind kind;
            if (ProjectShelf.Warning(files?.GetValueOrDefault(row.Id) ?? ShelfFileState.Available) is not null ||
                summary?.PendingDecisionCount > 0 || summary?.LastExportState == ProjectJobState.Failed ||
                summary?.LastTranscriptionState == ProjectJobState.Failed)
                kind = ProjectActivityKind.NeedsYou;
            else if (current?.IsTranscribing == true || current?.IsExporting == true || current?.IsClaudeWorking == true ||
                     summary?.LastExportState == ProjectJobState.Unfinished || summary?.LastTranscriptionState == ProjectJobState.Unfinished)
                kind = ProjectActivityKind.InProgress;
            else kind = ProjectActivityKind.Ready;
            if (!sections.TryGetValue(kind, out var rows)) sections[kind] = rows = [];
            rows.Add(row);
        }

        DateTimeOffset? Recency(ShelfReference row)
        {
            if (!cache.TryGetValue(row.Id, out var summary)) return null;
            return summary.LastOpenedAt > summary.LastModifiedAt ? summary.LastOpenedAt : summary.LastModifiedAt;
        }

        return sections.OrderBy(pair => pair.Key).Select(pair => new ProjectActivitySection(pair.Key,
            pair.Value.OrderByDescending(row => row.Id == shelf.Open?.Id).ThenByDescending(Recency).ToArray())).ToArray();
    }
}
