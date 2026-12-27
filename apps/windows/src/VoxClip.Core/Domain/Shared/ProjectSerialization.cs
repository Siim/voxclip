using System.Text.Json;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Domain.ContextDemo;
namespace VoxClip.Core.Domain.Shared;

/// <summary>Versioned project encoding boundary; architecture §3 and editing §10. Store implementation adds reference cleanup and atomic I/O.</summary>
public static class ProjectSerialization
{
    internal const int SpokenSourcesVersion = 7;
    /// <summary>The v8 frame (editing §10.1): cut edges (§5.10), the agent thread (ADR-R55) and clip colour grades (looks spec §8.4)
    /// share it.</summary>
    internal const int FrameVersion = 8;
    internal const int AgentThreadVersion = FrameVersion;
    internal const int ColorGradeVersion = FrameVersion;
    internal const int RecordingNotesVersion = 9;
    /// <summary>The v10 step (ADR-R60, ADR-R61): every agent-chat field an older reader would refuse. A change row's clip and
    /// previous label, a picture-mark aim, the marked region on footage and motion cues, and a queued chat turn (#112).</summary>
    internal const int AgentFieldsVersion = 10;
    /// <summary>The v11 step (ADR-R64): a clip's scene, and an effect's sound made on the Mac (<c>source: generated</c>).</summary>
    internal const int ScenesVersion = 11;
    internal const int CurrentVersion = ScenesVersion;
    /// <summary>Read a project with source-generated metadata; unknown keys are refused except inside extensions and merge patches.</summary>
    public static Project Deserialize(string json) => Deserialize(json, CurrentVersion);

    internal static Project Deserialize(string json, int maximumSupportedVersion)
    {
        try
        {
            using var document = JsonDocument.Parse(json);
            if (maximumSupportedVersion < CurrentVersion && document.RootElement.ValueKind == JsonValueKind.Object &&
                document.RootElement.TryGetProperty("schemaVersion", out var version) && version.ValueKind == JsonValueKind.Number &&
                version.TryGetInt32(out var number) && number > maximumSupportedVersion)
                throw new VoxClipException(VoxClipErrorCode.ProjectTooNew, "This project was saved by a newer VoxClip. Update VoxClip to open it.");
            VoxClip.Core.Services.Project.ProjectValidation.Validate(document.RootElement, normalizeWordText: true);
            if (document.RootElement.GetProperty("schemaVersion").GetInt32() >= 3) ValidateV3EnumWire(document.RootElement);
            var project = JsonSerializer.Deserialize(json, ProjectJsonContext.Default.Project) ?? throw new JsonException("Missing project.");
            project = project with {
                Transcript = project.Transcript is { } transcript ? Normalize(transcript) : null,
                Media = project.Media with { SpokenSources = project.Media.SpokenSources?.Select(source => source with
                    { Transcript = Normalize(source.Transcript) }).ToArray() },
                Edits = project.Edits with {
                    Corrections = project.Edits.Corrections.ToDictionary(pair => pair.Key, pair => EditingAlgorithms.Nfc(pair.Value), StringComparer.Ordinal)
                },
                ClipEffects = VoxClip.Core.Domain.Effects.ClipEffects.ShortenedTitles(project.ClipEffects)
            };
            Validate(project);
            return project;
        }
        catch (JsonException exception)
        {
            var path = VoxClip.Core.Services.Project.ProjectValidation.FieldPath(exception.Path);
            throw new VoxClipException(VoxClipErrorCode.ProjectUnreadable, path.Length == 0
                ? "/: invalid project document" : $"{path}: invalid value");
        }
        catch (Exception exception) when (exception is KeyNotFoundException or InvalidOperationException)
        {
            throw new VoxClipException(VoxClipErrorCode.ProjectUnreadable, "/: invalid project document", exception);
        }
    }
    private static Transcript.Transcript Normalize(Transcript.Transcript transcript) => transcript with
    {
        Words = transcript.Words.Select(word => word with { Text = EditingAlgorithms.Nfc(word.Text) }).ToArray()
    };
    private static void ValidateV3EnumWire(JsonElement root)
    {
        static JsonElement RequireKind(JsonElement element, string key, JsonValueKind kind)
        {
            if (element.ValueKind != JsonValueKind.Object || !element.TryGetProperty(key, out var value) || value.ValueKind != kind)
                throw new JsonException("Invalid Voice Lab render policy shape.");
            return value;
        }
        static void RequireKeys(JsonElement element, params string[] keys)
        {
            if (element.ValueKind != JsonValueKind.Object || keys.Any(key => !element.TryGetProperty(key, out _)))
                throw new JsonException("Incomplete Voice Lab render policy.");
        }
        static void Choice(JsonElement element, string key, params string[] values)
        {
            if (element.ValueKind != JsonValueKind.Object || !element.TryGetProperty(key, out var value) || value.ValueKind != JsonValueKind.String ||
                !values.Contains(value.GetString(), StringComparer.Ordinal)) throw new JsonException("Invalid Voice Lab enum.");
        }
        var voice = RequireKind(root, "voiceLab", JsonValueKind.Object);
        var clean = RequireKind(voice, "cleanAudio", JsonValueKind.Object);
        RequireKeys(clean, "mode", "assetId", "mix");
        Choice(clean, "mode", "off", "on");
        foreach (var reference in RequireKind(voice, "voices", JsonValueKind.Array).EnumerateArray()) Choice(reference, "status", "active", "deleted");
        foreach (var segment in RequireKind(voice, "segments", JsonValueKind.Array).EnumerateArray())
        {
            Choice(segment, "kind", "tts", "voiceChanger", "recorded");
            Choice(segment, "scope", "passage", "fullTake");
            foreach (var candidate in RequireKind(segment, "candidates", JsonValueKind.Array).EnumerateArray())
            {
                if (candidate.ValueKind != JsonValueKind.Object) throw new JsonException("Invalid Voice Lab candidate shape.");
                if (!candidate.TryGetProperty("recipe", out var recipe) || recipe.ValueKind == JsonValueKind.Null)
                {
                    if (candidate.GetProperty("rejected").ValueKind == JsonValueKind.Null) throw new JsonException("Missing Voice Lab render recipe.");
                    continue;
                }
                RequireKeys(recipe, "audio", "words", "outDuration", "seed", "chunks", "roomTone", "seams", "video", "qa", "provenance", "cost", "voiceSource", "voiceRefId", "consentVerifiedAt");
                RequireKeys(RequireKind(recipe, "qa", JsonValueKind.Object), "transcriptTokens", "transcriptExact", "transcriptMatch", "lufsJumpLu", "peakDbfs", "speakerScore", "speakerThreshold", "speakerModel", "speakerPassed");
                Choice(recipe, "voiceSource", "own", "stock");
                Choice(RequireKind(recipe, "video", JsonValueKind.Object), "mode", "source", "cut", "retimed", "zoomCover", "lipsync");
                var seams = RequireKind(recipe, "seams", JsonValueKind.Object);
                Choice(RequireKind(seams, "in", JsonValueKind.Object), "kind", "none", "gap", "hard", "synthToSynth");
                Choice(RequireKind(seams, "out", JsonValueKind.Object), "kind", "none", "gap", "hard", "synthToSynth");
            }
        }
    }
    /// <summary>UTF8-compatible JSON with stable timestamps and LF terminator; source word doubles retain round-trip precision.</summary>
    public static string Serialize(Project project) => SerializePrepared(ForWriting(project));

    internal static string SerializeForSave(Project project) => SerializePrepared(ForWriting(project, FrameVersion));

    private static string SerializePrepared(Project project)
    {
        Validate(project);
        var json = JsonSerializer.Serialize(project, ProjectJsonContext.Default.Project) + "\n";
        VoxClip.Core.Services.Project.ProjectValidation.Validate(json);
        return json;
    }

    /// <summary>The version the fields present need: 11 with a scene or a generated sound, 10 with a v10 field, 9 with recording
    /// notes, 8 with cut edges, an agent thread or a clip's colour grade, 7 with spoken recordings, 4 with a recording fingerprint,
    /// otherwise none (1); story parts and timeline edit fields promote on their own.</summary>
    internal static int RequiredVersion(Project project) =>
        UsesSceneFields(project) ? ScenesVersion
        : UsesAgentFields(project) ? AgentFieldsVersion
        : project.Notes is { Count: > 0 } ? RecordingNotesVersion
        : project.AgentThread is not null || project.Edits.CutEdges is { Count: > 0 } || project.ClipControls.Any(entry => entry.ColorGrade is not null) ? FrameVersion
        : project.Media.SpokenSources is not null ? SpokenSourcesVersion : project.Media.Source.RecordingHash is not null ? 4 : 1;

    /// <summary>Whether the project holds a v10 field: a queued chat turn (#112), a change row naming its clip or previous label,
    /// carrying versions (#114) or the creator's decision stamp (#113), a turn aimed at a picture mark or any aim with a mark's
    /// shape or source time (a file another producer wrote may leave them on a clip aim), a Mac's Open Context Demo link with an
    /// address or time range, or a marked region on footage or a motion cue.</summary>
    internal static bool UsesAgentFields(Project project) =>
        project.AgentThread?.Turns.Any(turn => turn.State == AgentTurnState.Queued ||
            (turn.Request.Aim is { } aim && (aim.Kind == AgentAimKind.Mark || aim.Shape is not null || aim.SourceSeconds is not null)) ||
            turn.Changes.Any(change => change.ClipId is not null || change.PreviousLabel is not null ||
                change.Alternates is not null || change.ChosenAlternate is not null || change.DecidedAt is not null) ||
            turn.Offers.Any(offer => offer.MusicShape is not null) || turn.Links?.Any(link => link.HasContextDemoFields) == true) == true ||
        project.Media.Footage?.Any(entry => entry.Region is not null) == true || project.MotionCues.Any(cue => cue.Region is not null);

    /// <summary>Whether the project holds a v11 field: a scene, or a sound effect the Mac makes from its settings.</summary>
    internal static bool UsesSceneFields(Project project) =>
        project.Scenes.Count > 0 || project.ClipEffects.Any(effect => effect.TryGetProperty("sound", out var sound) &&
            sound.ValueKind == JsonValueKind.Object && sound.TryGetProperty("source", out var source) &&
            source.ValueKind == JsonValueKind.String && source.GetString() == "generated");

    /// <summary>The version written: raised to <see cref="RequiredVersion"/>; lowered from 11 or 10 once their fields are gone, to
    /// 10 with a v10 field, 9 with recording notes and otherwise to the v8 frame; lowered from 9 to the v8 frame once the notes are
    /// gone; and lowered from 7 or 8 to 7 with spoken recordings and otherwise to 6, the timeline edit version every v7 or v8 project
    /// already meets.</summary>
    internal static int WrittenVersion(Project project)
    {
        var required = RequiredVersion(project);
        if (project.SchemaVersion >= 1 && project.SchemaVersion < required) return required;
        if (project.SchemaVersion == ScenesVersion && required < ScenesVersion) return Math.Max(required, FrameVersion);
        if (project.SchemaVersion == AgentFieldsVersion && required < AgentFieldsVersion) return Math.Max(required, FrameVersion);
        if (project.SchemaVersion == RecordingNotesVersion && required < RecordingNotesVersion) return FrameVersion;
        if (project.SchemaVersion >= SpokenSourcesVersion && project.SchemaVersion > required) return Math.Max(required, TimelineEditFields.Version);
        return project.SchemaVersion;
    }

    /// <summary>The project at <see cref="WrittenVersion"/>, upgraded to the v4 shape when it rises past 3.</summary>
    public static Project Framed(Project project) => Framed(project, 1);

    private static Project Framed(Project project, int minimumVersion)
    {
        var version = WrittenVersion(project);
        var needsVoiceLabReview = version == 2 && project.VoiceLab.Segments.Count > 0;
        if (version >= 1 && version < minimumVersion && !needsVoiceLabReview) version = minimumVersion;
        if (version == project.SchemaVersion) return project;
        return (project.SchemaVersion < 4 ? ContextDemoProject.UpgradeToV4(project) : project) with { SchemaVersion = version };
    }

    internal static Project ForWriting(Project project, int minimumVersion = 1)
    {
        if (project.Edits.CutEdges is { Count: 0 }) project = project with { Edits = project.Edits with { CutEdges = null } };
        if (project.Notes is { Count: 0 }) project = project with { Notes = null };
        return StoryClips.ForWriting(TimelineEditFields.Promoting(Framed(project, minimumVersion)));
    }

    /// <summary>Validate supported format, voice policy, context/motion invariants and immutable word timings.</summary>
    public static void Validate(Project project)
    {
        if (project.SchemaVersion > CurrentVersion) throw new VoxClipException(VoxClipErrorCode.ProjectTooNew, "This project was saved by a newer VoxClip. Update VoxClip to open it.");
        if (project.Format != "voxclip-project" || project.SchemaVersion is < 1 or > CurrentVersion)
            throw new VoxClipException(VoxClipErrorCode.ProjectUnreadable, "Invalid project format.");
        if (project.Transcript is { } transcript)
        {
            var ids = new HashSet<string>(StringComparer.Ordinal);
            var previous = double.NegativeInfinity;
            foreach (var word in transcript.Words)
            {
                if (!double.IsFinite(word.Start) || !double.IsFinite(word.End) || word.Start < 0 || word.End <= word.Start || word.Start < previous ||
                    !ids.Add(word.Id) || word.Timing == VoxClip.Core.Domain.Transcript.TimingSource.Estimated)
                    throw new VoxClipException(VoxClipErrorCode.ProjectUnreadable, "The transcript contains invalid source timings or ids.");
                previous = word.Start;
            }
        }
        ProjectClock.Validate(project);
        if (project.AgentThread is not null && project.SchemaVersion < FrameVersion)
            throw new VoxClipException(VoxClipErrorCode.ProjectUnreadable, "Agent threads require project version 8.");
        CutEdges.Validate(project);
        if (project.AgentThread is { } thread) AgentThreadWire.Validate(thread);
        project.StyleKit?.Validate();
        VoiceLabProject.Validate(project);
        ContextDemoProject.Validate(project);
        VoxClip.Core.Domain.Music.MusicProject.Validate(project);
        VoxClip.Core.Domain.Effects.ClipEffects.Validate(project);
        VoxClip.Core.Domain.Scenes.ProjectScenes.Validate(project);
        VoxClip.Core.Domain.Clips.ClipControlsProject.Validate(project);
        VoxClip.Core.Domain.Captions.CaptionTranslations.Validate(project);
        StoryClips.Validate(project);
    }
}
