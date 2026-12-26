using System.Text.Json;
using System.Text.Json.Serialization;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Domain.ContextDemo;
using TranscriptModel = VoxClip.Core.Domain.Transcript.Transcript;
namespace VoxClip.Core.Domain.Shared;

/// <summary>Portable project document; architecture §3, editing §10 and shared/schemas/project.schema.json.</summary>
[JsonUnmappedMemberHandling(JsonUnmappedMemberHandling.Disallow)]
public sealed record Project(string Format, int SchemaVersion, string Id, DateTimeOffset CreatedAt,
    DateTimeOffset ModifiedAt, SavedBy SavedBy, ProjectMedia Media, TranscriptModel? Transcript,
    ProjectEdits Edits, ProjectCaptions Captions, ProjectExport Export, ProjectShare Share, ProjectAi Ai, VoiceLabPlaceholder VoiceLab)
{
    /// <summary>Optional persistent agent thread; only written in schema v8.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public AgentThread? AgentThread { get; init; }
    /// <summary>Creator notes on source recordings, omitted when none are stored.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<RecordingNote>? Notes { get; init; }
    /// <summary>The unreviewed spoken retake cuts, if any.</summary>
    [JsonIgnore]
    public SpokenRetakeReceipt? PendingSpokenRetakes
    {
        get
        {
            if (Extensions?.TryGetValue("voxclip.spoken-retakes", out var value) != true) return null;
            try
            {
                var receipt = value.Deserialize(ProjectJsonContext.Default.SpokenRetakeReceipt);
                return receipt is { CommandCount: > 0, CutWordIds: not null } && receipt.CutWordIds.All(id => id is not null) ? receipt : null;
            }
            catch (JsonException) { return null; }
        }
        init => Extensions = WithProjectExtension("voxclip.spoken-retakes", value is null ? null :
            JsonSerializer.SerializeToElement(value, ProjectJsonContext.Default.SpokenRetakeReceipt));
    }

    /// <summary>A copied recording still eligible for retake detection on its first transcript.</summary>
    [JsonIgnore]
    public bool NeedsFirstTranscription
    {
        get => Extensions?.TryGetValue("voxclip.first-transcription", out var value) == true && value.ValueKind == JsonValueKind.True;
        init => Extensions = WithProjectExtension("voxclip.first-transcription", value ? JsonElement.Parse("true") : null);
    }

    private IReadOnlyDictionary<string, JsonElement>? WithProjectExtension(string key, JsonElement? value)
    {
        if (value is null && Extensions?.ContainsKey(key) != true) return Extensions;
        Dictionary<string, JsonElement> extensions = Extensions is null ? new(StringComparer.Ordinal) : new(Extensions, StringComparer.Ordinal);
        if (value is { } entry) extensions[key] = entry;
        else extensions.Remove(key);
        return extensions.Count == 0 ? null : extensions;
    }
    /// <summary>Optional project title, absent rather than null; project schema.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Title { get; init; }
    /// <summary>How clips should be made (design §6.6); absent until the user chooses on the clip style card.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ClipStyle? ClipStyle { get; init; }
    /// <summary>The saved revision of the style kit applied to this project.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public StyleKit? StyleKit { get; init; }
    /// <summary>Unknown reverse-DNS fork entries preserved unchanged; editing §10.7.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyDictionary<string, JsonElement>? Extensions { get; init; }
    /// <summary>Optional source-bound context demonstration, available only in schema v4.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public ContextDemoDocument? ContextDemo { get; init; }
    private IReadOnlyList<MotionCue> motionCues = [];
    /// <summary>Default-empty motion metadata; empty collections are omitted on the wire.</summary>
    [JsonIgnore]
    public IReadOnlyList<MotionCue> MotionCues { get => motionCues; init => motionCues = value; }
    /// <summary>Serialization projection preserving the absent field shape of legacy projects.</summary>
    [JsonPropertyName("motionCues"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<MotionCue>? PersistedMotionCues
    {
        get => motionCues.Count == 0 ? null : motionCues;
        init => motionCues = value ?? [];
    }
    private IReadOnlyList<VoxClip.Core.Domain.Music.ProjectMusic> music = [];
    /// <summary>Default-empty schema-v4 background tracks (doc/spec/music.md §2); omitted on the wire when empty.</summary>
    [JsonIgnore]
    public IReadOnlyList<VoxClip.Core.Domain.Music.ProjectMusic> Music { get => music; init => music = value; }
    /// <summary>Serialization projection preserving the absent field shape of projects without music.</summary>
    [JsonPropertyName("music"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<VoxClip.Core.Domain.Music.ProjectMusic>? PersistedMusic
    {
        get => music.Count == 0 ? null : music;
        init => music = value ?? [];
    }
    private IReadOnlyList<JsonElement> clipEffects = [];
    /// <summary>Default-empty schema-v4 effects (doc/spec/ai.md §18.2), kept as their JSON so Windows saves them unchanged;
    /// omitted on the wire when empty. <see cref="VoxClip.Core.Domain.Effects.ClipEffects"/> holds the rules.</summary>
    [JsonIgnore]
    public IReadOnlyList<JsonElement> ClipEffects { get => clipEffects; init => clipEffects = value; }
    /// <summary>Serialization projection preserving the absent field shape of projects without effects.</summary>
    [JsonPropertyName("clipEffects"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<JsonElement>? PersistedClipEffects
    {
        get => clipEffects.Count == 0 ? null : clipEffects;
        init => clipEffects = value?.Select(effect => effect.Clone()).ToArray() ?? [];
    }
    private IReadOnlyList<JsonElement> scenes = [];
    /// <summary>Default-empty schema-v11 scenes (editing §10.12), kept as their JSON so Windows saves them unchanged; Windows
    /// draws none of them yet. Omitted on the wire when empty. <see cref="VoxClip.Core.Domain.Scenes.ProjectScenes"/> holds the
    /// rules.</summary>
    [JsonIgnore]
    public IReadOnlyList<JsonElement> Scenes { get => scenes; init => scenes = value; }
    /// <summary>Serialization projection preserving the absent field shape of projects without scenes.</summary>
    [JsonPropertyName("scenes"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<JsonElement>? PersistedScenes
    {
        get => scenes.Count == 0 ? null : scenes;
        init => scenes = value?.Select(scene => scene.Clone()).ToArray() ?? [];
    }
    private IReadOnlyList<ProjectClipControls> clipControls = [];
    /// <summary>Default-empty schema-v4 per-clip speed, frame, look, volume, fades, mute, flip and rotation (design §6.9).</summary>
    [JsonIgnore]
    public IReadOnlyList<ProjectClipControls> ClipControls { get => clipControls; init => clipControls = value; }
    /// <summary>Serialization projection preserving the absent field shape of projects without clip controls.</summary>
    [JsonPropertyName("clipControls"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<ProjectClipControls>? PersistedClipControls
    {
        get => clipControls.Count == 0 ? null : clipControls;
        init => clipControls = value ?? [];
    }
    private IReadOnlyList<VoxClip.Core.Domain.Captions.CaptionTranslation> captionTranslations = [];
    /// <summary>Default-empty schema-v4 translated captions (ai.md §18.2). Preview, export, the SRT and the CLI render them through
    /// <c>CaptionTranslations.Shown</c>.</summary>
    [JsonIgnore]
    public IReadOnlyList<VoxClip.Core.Domain.Captions.CaptionTranslation> CaptionTranslations { get => captionTranslations; init => captionTranslations = value; }
    /// <summary>Serialization projection preserving the absent field shape of projects without translations.</summary>
    [JsonPropertyName("captionTranslations"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<VoxClip.Core.Domain.Captions.CaptionTranslation>? PersistedCaptionTranslations
    {
        get => captionTranslations.Count == 0 ? null : captionTranslations;
        init => captionTranslations = value ?? [];
    }
}

/// <summary>Writer identity; runtime release version or schema-valid 0.0.0 fallback. Editing §10.2.</summary>
public sealed record SavedBy(string App, string Version, string Platform);

/// <summary>Source media wrapper; project schema $defs/mediaReference.</summary>
public sealed record ProjectMedia(MediaReference Source)
{
    /// <summary>Other recordings offered as companion picture sources.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<MediaReference>? AdditionalSources { get; init; }
    /// <summary>Companion placements scoped to individual clips.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<ProjectFootage>? Footage { get; init; }
    /// <summary>Additional spoken recordings in clock order; present only in v7.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<SpokenSource>? SpokenSources { get; init; }

    internal double ClockDurationSeconds => SpokenSources?.LastOrDefault() is { } last &&
        AdditionalSources?.FirstOrDefault(reference => reference.ContentKey == last.SourceKey) is { } companion
        ? last.OffsetSeconds + companion.DurationSeconds : Source.DurationSeconds;
}

/// <summary>A companion transcript and its fixed position on the project clock.</summary>
/// <param name="SourceKey">Content key of the companion.</param>
/// <param name="OffsetSeconds">Whole seconds from the start of the project clock.</param>
/// <param name="WordIdPrefix">Stable namespace for local word IDs.</param>
/// <param name="Transcript">Unshifted recording transcript.</param>
/// <param name="Label">Optional display label.</param>
/// <param name="GainDb">Optional level adjustment relative to the primary.</param>
public sealed record SpokenSource(string SourceKey, int OffsetSeconds, string WordIdPrefix, TranscriptModel Transcript,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Label = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? GainDb = null);

/// <summary>A frame or moving segment in a companion recording.</summary>
/// <param name="SourceKey">The companion's stable footage key.</param>
/// <param name="Start">Start in companion-source seconds.</param>
public sealed record FootageSelection(string SourceKey, double Start);

/// <summary>A companion picture placement on the primary recording's timeline.</summary>
/// <param name="Id">Unique placement identifier.</param>
/// <param name="ClipId">Owning clip identifier.</param>
/// <param name="Kind">Cutaway, still, or stacked video.</param>
/// <param name="Start">Start in primary-source seconds.</param>
/// <param name="End">End in primary-source seconds.</param>
/// <param name="Footage">The companion source and its start time.</param>
/// <param name="FadeInSeconds">Optional dissolve from the speaker.</param>
/// <param name="FadeOutSeconds">Optional dissolve back to the speaker.</param>
public sealed record ProjectFootage(string Id, [property: JsonPropertyName("clipID")] string ClipId,
    string Kind, double Start, double End, FootageSelection Footage,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? FadeInSeconds = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? FadeOutSeconds = null)
{
    /// <summary>The optional source-picture box that holds the cutaway.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public VoxClip.Core.Domain.Effects.ClipEffectRect? Region { get; init; }
    /// <summary>Whether the selection fits inside its companion source.</summary>
    public bool Fits(double duration, double? editedLength = null)
    {
        var length = editedLength ?? (End - Start);
        return HasPlayableSource(duration) && double.IsFinite(length) && length > 0 &&
            (Kind == "screenshot" || length <= duration - Footage.Start);
    }

    internal bool HasPlayableSource(double duration) => double.IsFinite(Start) && double.IsFinite(End) && Start >= 0 && End > Start &&
        double.IsFinite(duration) && double.IsFinite(Footage.Start) && Footage.Start >= 0 && Footage.Start < duration &&
        FadeInSeconds is null or (>= 0 and <= 2) && FadeOutSeconds is null or (>= 0 and <= 2) &&
        (Region is null || Kind == "bRoll" && FrameMark.Box(Region.Value).Region() is not null);
}

/// <summary>Relinkable media reference; editing §10.3. Source content key does not change after a move.</summary>
public sealed record MediaReference(string AbsolutePath, string? RelativePath, long SizeBytes,
    double DurationSeconds, string ContentKey, VideoTrackInfo? Video, AudioTrackInfo? Audio)
{
    /// <summary>Full SHA-256 for an imported recording, separate from the sampled relink key.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? RecordingHash { get; init; }
    /// <summary>The identity used in companion placement references.</summary>
    [JsonIgnore]
    public string FootageKey => RecordingHash ?? ContentKey;
}

/// <summary>Stored source video facts, before display rotation; project schema.</summary>
public sealed record VideoTrackInfo(int Width, int Height, double FrameRate, int RotationDegrees);

/// <summary>Stored native audio rate and channel count; project schema.</summary>
public sealed record AudioTrackInfo(int SampleRate, int Channels);

/// <summary>Persisted edit layer; editing §2.5. Derived pauses and transcript are deliberately not serialized twice.</summary>
public sealed record ProjectEdits(double PauseThresholdSeconds, double PauseKeepSeconds,
    IReadOnlyList<string> CutWordIds, IReadOnlyList<string> CutPauseIds, IReadOnlyDictionary<string, string> Corrections,
    IReadOnlyList<ClipRange> Clips, string? ActiveClipId)
{
    /// <summary>Pauses restored outside a story or showreel, exempt from automatic pacing.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<string>? KeptPauseIds { get; init; }
    /// <summary>Cut edges seated in the quiet (editing §5.10): the later word's clock id at a kept/cut boundary to that recording's
    /// local seconds, sample-rounded. Schema v8 only; absent when there are none.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyDictionary<string, double>? CutEdges { get; init; }
}

/// <summary>Caption choices and merge patch; project schema $defs/captions.</summary>
public sealed record ProjectCaptions(string StyleId, JsonElement Overrides, CaptionPosition? Position,
    IReadOnlyDictionary<string, CaptionPosition> PositionByAspect);

/// <summary>Stored export choices only; project schema $defs/export. Dimensions, frame rate and bitrate are derived.</summary>
public sealed record ProjectExport(ExportAspect Aspect, ExportQuality Quality, bool Srt, string? Folder);

/// <summary>Share text keyed by full or an existing clip id; project schema $defs/share and editing §10.</summary>
public sealed record ProjectShare(IReadOnlyDictionary<string, string> Captions);

/// <summary>Restores Keep/Undo without detecting spoken commands again.</summary>
/// <param name="CommandCount">The number of detected commands.</param>
/// <param name="CutWordIds">The word cuts still eligible for review Undo.</param>
public sealed record SpokenRetakeReceipt(int CommandCount, IReadOnlyList<string> CutWordIds);

/// <summary>Cached clip-finding runs; editing §10.6.</summary>
public sealed record ProjectAi(IReadOnlyList<AiResult> Results);

/// <summary>Version 1 has only empty segments; version 2 adds typed paid assets and replacements.</summary>
public sealed record VoiceLabPlaceholder(IReadOnlyList<VoiceLabSegment> Segments)
{
    /// <summary>Absent in version 1 and required in version 2.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<VoiceLabAsset>? Assets { get; init; }
    /// <summary>Optional per-model measured/estimated speaking-rate ratios (at most ten each); absent in older projects.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyDictionary<string, IReadOnlyList<VoiceLabRateSample>>? SpeakingRateSamples { get; init; }
    /// <summary>Whole-clip revoices in use (ADR-R46); schema v3 and later, omitted when there are none.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public IReadOnlyList<WholeClipRevoiceRecord>? WholeClipRevoices { get; init; }
    /// <summary>Explicit clean-audio policy for schema v3; absent in older projects.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public VoiceLabCleanAudio? CleanAudio { get; init; }
    /// <summary>Owned voice references and consent identities, without recordings or embeddings.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public IReadOnlyList<VoiceLabVoiceReference>? Voices { get; init; }
    /// <summary>Generated video assets used only by explicit future video modes.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] public IReadOnlyList<VoiceLabVideoAsset>? VideoAssets { get; init; }
}
