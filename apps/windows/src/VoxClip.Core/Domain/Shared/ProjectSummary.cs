using System.Text.Json.Serialization;

namespace VoxClip.Core.Domain.Shared;

/// <summary>Last saved outcome, never a claim that work continues in a closed editor.</summary>
[JsonConverter(typeof(JsonStringEnumConverter<ProjectJobState>))]
public enum ProjectJobState
{
    /// <summary>No saved job.</summary>
    [JsonStringEnumMemberName("none")] None,
    /// <summary>Not finished when the snapshot was taken.</summary>
    [JsonStringEnumMemberName("unfinished")] Unfinished,
    /// <summary>Completed successfully.</summary>
    [JsonStringEnumMemberName("succeeded")] Succeeded,
    /// <summary>Needs attention or retry.</summary>
    [JsonStringEnumMemberName("failed")] Failed
}

/// <summary>Local card and Activity metadata, separate from a portable project document.</summary>
public sealed record ProjectSummary([property: JsonPropertyName("projectID")] string ProjectId, string Title,
    double EditedDurationSeconds, double SourceDurationSeconds, int ClipCount, int PendingDecisionCount,
    DateTimeOffset LastModifiedAt, ProjectJobState LastExportState, ProjectJobState LastTranscriptionState,
    bool HasAIVoice, DateTimeOffset? LastOpenedAt = null, string? PosterPath = null);
