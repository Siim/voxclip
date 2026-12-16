using System.Text.Json;
using System.Text.Json.Serialization;

namespace VoxClip.Core.Domain.Shared;

/// <summary>Local summaries keyed by stable project ID. Only a successful open advances last opened.</summary>
public sealed class ProjectSummaryStore : IJsonOnDeserialized
{
    [JsonInclude, JsonRequired, JsonPropertyName("projects")]
    internal Dictionary<string, ProjectSummary> Entries { get; init; } = new(StringComparer.Ordinal);

    /// <summary>Last known snapshot per project.</summary>
    [JsonIgnore]
    public IReadOnlyDictionary<string, ProjectSummary> Projects => Entries;

    /// <summary>Library by default, including for unknown preference values.</summary>
    [JsonIgnore]
    public ProjectsPanelViewMode ViewMode { get; set; }

    [JsonInclude, JsonPropertyName("viewMode")]
    internal string? StoredMode
    {
        get => ViewMode == ProjectsPanelViewMode.Activity ? "activity" : "library";
        set => ViewMode = value == "activity" ? ProjectsPanelViewMode.Activity : ProjectsPanelViewMode.Library;
    }

    void IJsonOnDeserialized.OnDeserialized()
    {
        if (Entries.Any(pair => pair.Key.Length == 0 || pair.Value?.ProjectId != pair.Key))
            throw new JsonException("Invalid project ID");
    }

    /// <summary>Seed newly seen projects without discarding existing saved job states.</summary>
    public void RecordOpen(ProjectSummary summary, DateTimeOffset at) =>
        Entries[summary.ProjectId] = (Projects.GetValueOrDefault(summary.ProjectId) ?? summary) with { LastOpenedAt = at };

    /// <summary>Refresh the saved snapshot without advancing the open date.</summary>
    public void RecordSave(ProjectSummary summary) => Entries[summary.ProjectId] = summary with
    {
        LastOpenedAt = Projects.GetValueOrDefault(summary.ProjectId)?.LastOpenedAt ?? summary.LastOpenedAt
    };

    /// <summary>Record the final snapshot when leaving the editor.</summary>
    public void RecordClose(ProjectSummary summary) => RecordSave(summary);

    /// <summary>Remove snapshots not in the complete retained project set.</summary>
    public void Prune(IReadOnlySet<string> retaining)
    {
        foreach (var id in Entries.Keys.Where(id => !retaining.Contains(id)).ToArray()) Entries.Remove(id);
    }
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase,
    DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull, RespectRequiredConstructorParameters = true,
    RespectNullableAnnotations = true, Converters = new[] { typeof(UtcTimestampConverter) })]
[JsonSerializable(typeof(ProjectSummaryStore))]
[JsonSerializable(typeof(ProjectSummary))]
internal partial class ProjectSummaryJsonContext : JsonSerializerContext;
