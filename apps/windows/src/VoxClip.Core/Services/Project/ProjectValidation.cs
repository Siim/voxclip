using System.Text.Json;
using System.Text.RegularExpressions;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.VoiceLab;

namespace VoxClip.Core.Services.Project;

internal static class ProjectValidation
{
    private const string Id = "[A-Za-z0-9][A-Za-z0-9._:-]{0,63}";
    private const string Hash = "[0-9a-f]{64}";
    private const string Slug = "[a-z0-9]+(?:-[a-z0-9]+)*";

    internal static void Validate(string json, bool normalizeWordText = false)
    {
        using var document = JsonDocument.Parse(json);
        Validate(document.RootElement, normalizeWordText);
    }

    internal static void Validate(JsonElement root, bool normalizeWordText)
    {
        RejectDuplicateKeys(root);
        if (root.ValueKind != JsonValueKind.Object) throw Problem("/", "expected object");
        if (root.TryGetProperty("schemaVersion", out var version) && version.ValueKind == JsonValueKind.Number && version.TryGetInt32(out var number) && number > ProjectSerialization.CurrentVersion)
            throw new VoxClipException(VoxClipErrorCode.ProjectTooNew, "This project was saved by a newer VoxClip. Update VoxClip to open it.");
        var schemaVersion = version.ValueKind == JsonValueKind.Number && version.TryGetInt32(out var supported) ? supported : 0;
        var supportsContext = schemaVersion >= 4;
        var supportsStories = schemaVersion >= 5;
        var supportsTimelineEdits = schemaVersion >= TimelineEditFields.Version;
        var supportsFrame = schemaVersion >= ProjectSerialization.FrameVersion;
        var supportsAgentFields = schemaVersion >= ProjectSerialization.AgentFieldsVersion;
        var supportsSpokenSources = schemaVersion == ProjectSerialization.SpokenSourcesVersion ||
            (supportsFrame && root.TryGetProperty("media", out var mediaFields) && mediaFields.ValueKind == JsonValueKind.Object && mediaFields.TryGetProperty("spokenSources", out _));
        var supportsNotes = schemaVersion >= ProjectSerialization.RecordingNotesVersion;
        var supportsScenes = schemaVersion >= ProjectSerialization.ScenesVersion;
        Object(root, "format schemaVersion id createdAt modifiedAt savedBy media transcript edits captions export share ai voiceLab", "title extensions clipStyle styleKit" + (supportsContext ? " contextDemo motionCues music clipEffects clipControls captionTranslations" : "") + (supportsFrame ? " agentThread" : "") + (supportsNotes ? " notes" : "") + (supportsScenes ? " scenes" : ""), path: "/");
        if (root.TryGetProperty("agentThread", out var thread))
        {
            ExpectObject(thread, "agentThread");
            if (!supportsAgentFields) RejectAgentFields(thread);
            else RejectNullLinkFields(thread);
        }
        if (root.TryGetProperty("notes", out var notes))
        {
            var ids = new HashSet<string>(StringComparer.Ordinal);
            Array(notes, "notes", (note, path) =>
            {
                Object(note, "id recordingKey seconds text spoken createdAt", "endSeconds", path);
                Text(note.GetProperty("id"), path + "/id", 1, int.MaxValue);
                if (!ids.Add(note.GetProperty("id").GetString()!)) throw Problem(path, "duplicate note id");
                Text(note.GetProperty("recordingKey"), path + "/recordingKey", 1, int.MaxValue);
                Text(note.GetProperty("text"), path + "/text", 1, int.MaxValue);
                Number(note.GetProperty("seconds"), path + "/seconds", 0);
                if (note.TryGetProperty("endSeconds", out var end)) Number(end, path + "/endSeconds", note.GetProperty("seconds").GetDouble());
                if (note.GetProperty("spoken").ValueKind is not (JsonValueKind.True or JsonValueKind.False)) throw Problem(path + "/spoken", "expected boolean");
                Timestamp(note.GetProperty("createdAt"), path + "/createdAt");
            });
        }
        if (root.GetProperty("format").ValueKind != JsonValueKind.String || root.GetProperty("format").GetString() != "voxclip-project")
            throw Problem("format", "invalid value");
        if (schemaVersion < 1) throw Problem("schemaVersion", "expected a supported integer schema version");
        String(root.GetProperty("id"), "id", "[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}");
        Timestamp(root.GetProperty("createdAt"), "createdAt"); Timestamp(root.GetProperty("modifiedAt"), "modifiedAt");
        if (root.TryGetProperty("title", out var title)) Text(title, "title", 0, 200);
        if (root.TryGetProperty("extensions", out var extensions)) Dictionary(extensions, "extensions", (_, _, _) => { }, "[a-z0-9]+(?:\\.[a-z0-9-]+)+");
        var saved = root.GetProperty("savedBy");
        Object(saved, "app version platform", path: "savedBy"); String(saved.GetProperty("app"), "savedBy/app", "VoxClip");
        String(saved.GetProperty("version"), "savedBy/version", "[0-9]+\\.[0-9]+\\.[0-9]+(?:-[0-9A-Za-z.-]+)?"); Choice(saved.GetProperty("platform"), "savedBy/platform", "macos", "windows");
        var media = root.GetProperty("media"); Object(media, supportsSpokenSources ? "source spokenSources" : "source", supportsContext ? "additionalSources footage" : "", path: "media");
        if (supportsSpokenSources)
        {
            var spoken = media.GetProperty("spokenSources");
            Array(spoken, "media/spokenSources", (item, path) =>
            {
                Object(item, "sourceKey offsetSeconds wordIdPrefix transcript", "gainDb label", path: path);
                String(item.GetProperty("sourceKey"), $"{path}/sourceKey", Hash);
                Number(item.GetProperty("offsetSeconds"), $"{path}/offsetSeconds", 1, int.MaxValue, true);
                if (item.TryGetProperty("label", out var label)) Text(label, $"{path}/label", 0, 24);
                if (item.TryGetProperty("gainDb", out var gain)) Number(gain, $"{path}/gainDb", -12, 12);
                Transcript(item.GetProperty("transcript"), normalizeWordText, path + "/transcript");
            });
            if (spoken.GetArrayLength() is < 1 or > 5) throw Problem("media/spokenSources", "expected one to five companion spoken recordings");
        }
        var source = media.GetProperty("source");
        ValidateSource(source, "media/source");
        var sourceKeys = new HashSet<string>(StringComparer.Ordinal) { FootageKey(source) };
        var companionDurations = new Dictionary<string, double>(StringComparer.Ordinal);
        var clockEnd = source.GetProperty("durationSeconds").GetDouble();
        if (media.TryGetProperty("additionalSources", out var additionalSources))
        {
            Array(additionalSources, "media/additionalSources", (reference, path) =>
            {
                ValidateSource(reference, path);
                var key = FootageKey(reference);
                Require(sourceKeys.Add(key));
                if (reference.GetProperty("video").ValueKind == JsonValueKind.Object)
                    companionDurations.Add(key, reference.GetProperty("durationSeconds").GetDouble());
            });
            Require(additionalSources.GetArrayLength() > 0);
            if (supportsSpokenSources)
            {
                var last = media.GetProperty("spokenSources").EnumerateArray().Last();
                var lastKey = last.GetProperty("sourceKey").GetString();
                foreach (var reference in additionalSources.EnumerateArray())
                    if (reference.GetProperty("contentKey").GetString() == lastKey)
                        clockEnd = last.GetProperty("offsetSeconds").GetDouble() + reference.GetProperty("durationSeconds").GetDouble();
            }
        }
        var placements = new List<ProjectFootage>();
        var placementIds = new HashSet<string>(StringComparer.Ordinal);
        if (media.TryGetProperty("footage", out var footage))
        {
            Array(footage, "media/footage", (placement, path) =>
            {
                Object(placement, "id clipID kind start end footage", supportsTimelineEdits ? "fadeInSeconds fadeOutSeconds" + (supportsAgentFields ? " region" : "") : "", path: path);
                if (placement.TryGetProperty("region", out var region)) Require(VoxClip.Core.Domain.Effects.ClipEffects.RegionIsValid(region), $"{path}/region");
                String(placement.GetProperty("id"), $"{path}/id", Id); String(placement.GetProperty("clipID"), $"{path}/clipID", Id);
                Choice(placement.GetProperty("kind"), $"{path}/kind", "bRoll", "screenshot", "videoStack");
                Number(placement.GetProperty("start"), $"{path}/start", 0); Number(placement.GetProperty("end"), $"{path}/end", 0);
                var selected = placement.GetProperty("footage"); Object(selected, "sourceKey start", path: $"{path}/footage");
                String(selected.GetProperty("sourceKey"), $"{path}/footage/sourceKey", Hash); Number(selected.GetProperty("start"), $"{path}/footage/start", 0);
                double? Fade(string key)
                {
                    if (!placement.TryGetProperty(key, out var fade)) return null;
                    Number(fade, $"{path}/{key}", 0, 2);
                    return fade.GetDouble();
                }
                var entry = new ProjectFootage(placement.GetProperty("id").GetString()!, placement.GetProperty("clipID").GetString()!,
                    placement.GetProperty("kind").GetString()!, placement.GetProperty("start").GetDouble(), placement.GetProperty("end").GetDouble(),
                    new FootageSelection(selected.GetProperty("sourceKey").GetString()!, selected.GetProperty("start").GetDouble()),
                    Fade("fadeInSeconds"), Fade("fadeOutSeconds"));
                Require(placementIds.Add(entry.Id) && entry.End <= clockEnd &&
                    companionDurations.TryGetValue(entry.Footage.SourceKey, out var duration) &&
                    (supportsTimelineEdits ? entry.HasPlayableSource(duration) : entry.Fits(duration)) &&
                    !placements.Any(other => other.ClipId == entry.ClipId && other.Start < entry.End && entry.Start < other.End));
                placements.Add(entry);
            });
            Require(placements.Count > 0);
        }
        static string FootageKey(JsonElement reference) => (reference.TryGetProperty("recordingHash", out var hash) ? hash : reference.GetProperty("contentKey")).GetString()!;
        void ValidateSource(JsonElement reference, string path)
        {
            Object(reference, "absolutePath relativePath sizeBytes durationSeconds contentKey video audio", supportsContext ? "recordingHash" : "", path: path);
            if (reference.TryGetProperty("recordingHash", out var hash)) String(hash, $"{path}/recordingHash", Hash);
            Text(reference.GetProperty("absolutePath"), $"{path}/absolutePath", 1, 4096);
            Nullable(reference.GetProperty("relativePath"), value => { Text(value, $"{path}/relativePath", 1, 4096); Require(!value.GetString()!.Contains('\\'), $"{path}/relativePath"); });
            Number(reference.GetProperty("sizeBytes"), $"{path}/sizeBytes", 0, long.MaxValue, true); Number(reference.GetProperty("durationSeconds"), $"{path}/durationSeconds", 0); String(reference.GetProperty("contentKey"), $"{path}/contentKey", Hash);
            Nullable(reference.GetProperty("video"), video =>
            {
                Object(video, "width height frameRate rotationDegrees", path: path + "/video"); Number(video.GetProperty("width"), $"{path}/video/width", 1, int.MaxValue, true); Number(video.GetProperty("height"), $"{path}/video/height", 1, int.MaxValue, true);
                var rotation = video.GetProperty("rotationDegrees");
                Number(video.GetProperty("frameRate"), $"{path}/video/frameRate", double.Epsilon); Require(rotation.ValueKind == JsonValueKind.Number && rotation.TryGetInt32(out var degrees) && degrees is 0 or 90 or 180 or 270, $"{path}/video/rotationDegrees");
            });
            Nullable(reference.GetProperty("audio"), audio =>
            {
                Object(audio, "sampleRate channels", path: path + "/audio"); Number(audio.GetProperty("sampleRate"), $"{path}/audio/sampleRate", 1, int.MaxValue, true); Number(audio.GetProperty("channels"), $"{path}/audio/channels", 1, int.MaxValue, true);
            });
        }
        Nullable(root.GetProperty("transcript"), value => Transcript(value, normalizeWordText, "transcript"));
        var edits = root.GetProperty("edits"); Object(edits, "pauseThresholdSeconds pauseKeepSeconds cutWordIds cutPauseIds corrections clips activeClipId", supportsFrame ? "cutEdges keptPauseIds" : "keptPauseIds", path: "edits");
        if (edits.TryGetProperty("keptPauseIds", out var keeps)) UniqueStrings(keeps, "pause-after-" + Id, "edits/keptPauseIds");
        if (edits.TryGetProperty("cutEdges", out var cutEdges)) Dictionary(cutEdges, "edits/cutEdges", (_, value, path) => Number(value, path, 0), Id);
        Number(edits.GetProperty("pauseThresholdSeconds"), "edits/pauseThresholdSeconds", double.Epsilon, 10); Number(edits.GetProperty("pauseKeepSeconds"), "edits/pauseKeepSeconds", 0, 1);
        UniqueStrings(edits.GetProperty("cutWordIds"), Id, "edits/cutWordIds"); UniqueStrings(edits.GetProperty("cutPauseIds"), "pause-after-" + Id, "edits/cutPauseIds");
        Dictionary(edits.GetProperty("corrections"), "edits/corrections", (_, value, path) => WordText(value, normalizeWordText, path), Id);
        Array(edits.GetProperty("clips"), "edits/clips", (clip, path) =>
        {
            // leadInSeconds: schema v4 only, above 0 and at most the 0.6 s opening scan (ADR-R48 part 2).
            if (!supportsStories && clip.ValueKind == JsonValueKind.Object && (clip.TryGetProperty("kind", out _) || clip.TryGetProperty("parts", out _)))
                throw Problem(path, "story clip needs schemaVersion 5");
            var optional = supportsStories ? "leadInSeconds parts kind" : supportsContext ? "leadInSeconds" : "";
            if (supportsSpokenSources) optional += " displacedVersions";
            Object(clip, "id startWordId endWordId title origin aiResultId aiClipIndex selected", optional + " pacingPauseCuts listenThrough", path: path);
            ValidateListenThrough(clip, path);
            if (clip.TryGetProperty("pacingPauseCuts", out var pacing)) Dictionary(pacing, path + "/pacingPauseCuts", (_, value, entry) => Boolean(value, entry), "pause-after-" + Id);
            if (clip.TryGetProperty("displacedVersions", out var displaced)) Array(displaced, path + "/displacedVersions", (range, rangePath) =>
            {
                Object(range, "startWordId endWordId", path: rangePath);
                String(range.GetProperty("startWordId"), $"{rangePath}/startWordId", Id);
                String(range.GetProperty("endWordId"), $"{rangePath}/endWordId", Id);
            });
            if (clip.TryGetProperty("kind", out var kind) &&
                (!clip.TryGetProperty("parts", out _) || kind.ValueKind != JsonValueKind.String || kind.GetString() is not ("story" or "showreel")))
                throw Problem(path + "/kind", "invalid clip kind");
            if (clip.TryGetProperty("parts", out var parts)) Array(parts, path + "/parts", (part, partPath) =>
            {
                const string joins = "reframe transition transitionSeconds audioOffsetSeconds";
                Object(part, "id startWordId endWordId", supportsSpokenSources ? joins + " takeReason" : joins, path: partPath);
                if (part.TryGetProperty("transition", out var transition))
                    Choice(transition, $"{partPath}/transition", "dissolve", "dipBlack", "dipWhite", "push", "whip");
                if (part.TryGetProperty("transitionSeconds", out var seconds)) Number(seconds, $"{partPath}/transitionSeconds", 0.2, 1);
                if (part.TryGetProperty("audioOffsetSeconds", out var offset)) Number(offset, $"{partPath}/audioOffsetSeconds", -1, 1);
                if (part.TryGetProperty("takeReason", out var reason)) Text(reason, $"{partPath}/takeReason", 0, StoryClips.MaxTakeReasonScalars);
                if (part.TryGetProperty("reframe", out var reframe))
                {
                    Object(reframe, "mode zoom centerX centerY", path: partPath + "/reframe");
                    Choice(reframe.GetProperty("mode"), $"{partPath}/reframe/mode", "face");
                    Number(reframe.GetProperty("zoom"), $"{partPath}/reframe/zoom", 1, 1);
                    Number(reframe.GetProperty("centerX"), $"{partPath}/reframe/centerX", 0, 1); Number(reframe.GetProperty("centerY"), $"{partPath}/reframe/centerY", 0, 1);
                }
            });
            if (clip.TryGetProperty("leadInSeconds", out var leadIn)) Number(leadIn, $"{path}/leadInSeconds", double.Epsilon, 0.6 + 1e-9);
            foreach (var key in new[] { "id", "startWordId", "endWordId" }) String(clip.GetProperty(key), $"{path}/{key}", Id);
            Nullable(clip.GetProperty("title"), value => Text(value, $"{path}/title", 0, 120)); Choice(clip.GetProperty("origin"), $"{path}/origin", "manual", "ai");
            Nullable(clip.GetProperty("aiResultId"), value => String(value, $"{path}/aiResultId", Id)); Nullable(clip.GetProperty("aiClipIndex"), value => Number(value, $"{path}/aiClipIndex", 0, int.MaxValue, true)); Boolean(clip.GetProperty("selected"), $"{path}/selected");
        });
        UniqueIds(edits.GetProperty("clips").EnumerateArray().Select(clip => clip.GetProperty("id").GetString()!)); Nullable(edits.GetProperty("activeClipId"), value => String(value, "edits/activeClipId", Id));
        var captions = root.GetProperty("captions"); Object(captions, "styleId overrides position positionByAspect", path: "captions"); String(captions.GetProperty("styleId"), "captions/styleId", Slug);
        ExpectObject(captions.GetProperty("overrides"), "captions/overrides");
        Nullable(captions.GetProperty("position"), position => Position(position, "captions/position"));
        Dictionary(captions.GetProperty("positionByAspect"), "captions/positionByAspect", (aspect, position, path) =>
        {
            if (aspect is not ("16:9" or "9:16" or "1:1")) throw Problem("captions/positionByAspect", "unknown field");
            Position(position, path);
        });
        if (root.TryGetProperty("clipStyle", out var clipStyle))
        {
            // Project schema $defs/clipStyle (design §6.6).
            Object(clipStyle, "preset captions music maxLengthSec shapes rewording captionPicks", "tone", path: "clipStyle");
            if (clipStyle.TryGetProperty("tone", out var tone)) { String(tone, "clipStyle/tone", Slug); Require(tone.GetString() != "auto" && System.Text.Encoding.UTF8.GetByteCount(tone.GetString()!) <= 64, "clipStyle/tone"); }
            Choice(clipStyle.GetProperty("preset"), "clipStyle/preset", "auto", "punchy", "calm", "demo", "mine"); String(clipStyle.GetProperty("captions"), "clipStyle/captions", Slug);
            Choice(clipStyle.GetProperty("music"), "clipStyle/music", "auto", "off"); Number(clipStyle.GetProperty("maxLengthSec"), "clipStyle/maxLengthSec", 5, 600, true);
            var shapes = clipStyle.GetProperty("shapes");
            Array(shapes, "clipStyle/shapes", (shape, path) => Choice(shape, path, "16:9", "9:16", "1:1"));
            Require(shapes.GetArrayLength() > 0 && shapes.EnumerateArray().Select(shape => shape.GetString()).Distinct().Count() == shapes.GetArrayLength());
            Choice(clipStyle.GetProperty("rewording"), "clipStyle/rewording", "off", "fix-only", "tighten");
            Dictionary(clipStyle.GetProperty("captionPicks"), "clipStyle/captionPicks", (_, pick, path) =>
            {
                // Optional: the clip's overrides and "by": "user" for the creator's own choice (design §6.6).
                Object(pick, "styleId reason", "overrides by", path: path); String(pick.GetProperty("styleId"), $"{path}/styleId", Slug); Require(pick.GetProperty("styleId").GetString() != "auto", $"{path}/styleId");
                if (pick.TryGetProperty("overrides", out var overrides)) ExpectObject(overrides, $"{path}/overrides");
                if (pick.TryGetProperty("by", out var by)) Choice(by, $"{path}/by", "user");
                Text(pick.GetProperty("reason"), $"{path}/reason", 0, 120);
            }, Id);
        }
        var export = root.GetProperty("export"); Object(export, "aspect quality srt folder", path: "export");
        var aspect = export.GetProperty("aspect");
        if (aspect.ValueKind != JsonValueKind.String || aspect.GetString() is not ("source" or "16:9" or "9:16" or "1:1"))
            throw Problem("export/aspect", "invalid value");
        var quality = export.GetProperty("quality");
        if (quality.ValueKind != JsonValueKind.String || quality.GetString() is not ("standard" or "high"))
            throw Problem("export/quality", "invalid value");
        Boolean(export.GetProperty("srt"), "export/srt"); Nullable(export.GetProperty("folder"), value => Text(value, "export/folder", 1, 4096));
        var share = root.GetProperty("share"); Object(share, "captions", path: "share");
        Dictionary(share.GetProperty("captions"), "share/captions", (_, value, path) => Text(value, path, 0, 3000), "(?:full|" + Id + ")");
        var ai = root.GetProperty("ai"); Object(ai, "results", path: "ai"); Array(ai.GetProperty("results"), "ai/results", (result, path) =>
        {
            Object(result, "id createdAt provider model preset instructions language inputSha256 clips", path: path); String(result.GetProperty("id"), $"{path}/id", Id); Timestamp(result.GetProperty("createdAt"), $"{path}/createdAt");
            String(result.GetProperty("provider"), $"{path}/provider", Slug); Text(result.GetProperty("model"), $"{path}/model", 1, 128); Choice(result.GetProperty("preset"), $"{path}/preset", "best", "hooks", "topics", "quotes", "custom");
            Nullable(result.GetProperty("instructions"), value => Text(value, $"{path}/instructions", 0, 500)); Nullable(result.GetProperty("language"), value => Text(value, $"{path}/language", 0, 35)); String(result.GetProperty("inputSha256"), $"{path}/inputSha256", Hash);
            Array(result.GetProperty("clips"), $"{path}/clips", (clip, clipPath) =>
            {
                Object(clip, "title reason score startWordId endWordId", supportsStories ? "parts notInTake listenThrough" : "listenThrough", path: clipPath);
                ValidateListenThrough(clip, clipPath);
                if (clip.TryGetProperty("parts", out var parts))
                    Array(parts, $"{clipPath}/parts", (part, partPath) => Object(part, "startWordId endWordId", path: partPath));
                if (clip.TryGetProperty("notInTake", out var note)) Text(note, $"{clipPath}/notInTake", 0, 200);
                Text(clip.GetProperty("title"), $"{clipPath}/title", 1, 120); Text(clip.GetProperty("reason"), $"{clipPath}/reason", 0, 300);
                Number(clip.GetProperty("score"), $"{clipPath}/score", 1, 10, true); String(clip.GetProperty("startWordId"), $"{clipPath}/startWordId", Id); String(clip.GetProperty("endWordId"), $"{clipPath}/endWordId", Id);
            });
        });
        UniqueIds(ai.GetProperty("results").EnumerateArray().Select(result => result.GetProperty("id").GetString()!));
        var voice = root.GetProperty("voiceLab");
        var projectVersion = root.GetProperty("schemaVersion").GetInt32();
        if (voice.ValueKind == JsonValueKind.Object && voice.TryGetProperty("speakingRateSamples", out var rates))
            Dictionary(rates, "voiceLab/speakingRateSamples", (key, samples, path) =>
            {
                if (key.Length == 0) throw Problem("voiceLab/speakingRateSamples", "invalid value");
                if (samples.ValueKind == JsonValueKind.Array && samples.GetArrayLength() > VoiceLabWordingFit.ProjectSampleLimit)
                    throw Problem(path, "invalid value");
                Array(samples, path, (sample, samplePath) =>
                {
                    Object(sample, "id ratio", path: samplePath); Text(sample.GetProperty("id"), $"{samplePath}/id", 1, int.MaxValue);
                    Number(sample.GetProperty("ratio"), $"{samplePath}/ratio", double.Epsilon);
                });
            });
        if (projectVersion == 1)
        {
            Object(voice, "segments", "speakingRateSamples", path: "voiceLab");
            Array(voice.GetProperty("segments"), "voiceLab/segments", (_, _) => throw Problem("voiceLab/segments", "Version 1 Voice Lab must be empty"));
        }
        else
        {
            Object(voice, projectVersion >= 3 ? "segments assets cleanAudio voices videoAssets" : "segments assets",
                projectVersion >= 3 ? "speakingRateSamples wholeClipRevoices" : "speakingRateSamples", path: "voiceLab");
            // A whole-clip revoice (ADR-R46): every key present, usd and match may be null; the rules are WholeClipRevoice.Validate's.
            if (voice.TryGetProperty("wholeClipRevoices", out var revoices))
                Array(revoices, "voiceLab/wholeClipRevoices", (revoice, path) =>
                {
                    Object(revoice, "id clipId segmentIds script consentRecordId videoRetime lipsyncModel usd match createdAt", path: path);
                    String(revoice.GetProperty("id"), $"{path}/id", Id); String(revoice.GetProperty("clipId"), $"{path}/clipId", Id);
                    Array(revoice.GetProperty("segmentIds"), $"{path}/segmentIds", (segment, segmentPath) => Text(segment, segmentPath, 1, int.MaxValue));
                    Text(revoice.GetProperty("script"), $"{path}/script", 1, int.MaxValue); Text(revoice.GetProperty("consentRecordId"), $"{path}/consentRecordId", 1, int.MaxValue);
                    Number(revoice.GetProperty("videoRetime"), $"{path}/videoRetime", double.MinValue);
                    Choice(revoice.GetProperty("lipsyncModel"), $"{path}/lipsyncModel", "fal-ai/sync-lipsync/v2:lipsync-2", "fal-ai/sync-lipsync/v3");
                    Nullable(revoice.GetProperty("usd"), usd => Number(usd, $"{path}/usd", 0, double.MaxValue));
                    Nullable(revoice.GetProperty("match"), match =>
                    {
                        Object(match, "take anchorBaseline realSpeech", path: $"{path}/match"); Number(match.GetProperty("take"), $"{path}/match/take", -1, 1);
                        Nullable(match.GetProperty("anchorBaseline"), score => Number(score, $"{path}/match/anchorBaseline", -1, 1));
                        Nullable(match.GetProperty("realSpeech"), score => Number(score, $"{path}/match/realSpeech", -1, 1));
                    });
                    Timestamp(revoice.GetProperty("createdAt"), $"{path}/createdAt");
                });
            Array(voice.GetProperty("assets"), "voiceLab/assets", (asset, path) => Object(asset, "id kind file sha256 durationSeconds sampleRate createdAt", path: path));
            Array(voice.GetProperty("segments"), "voiceLab/segments", (segment, path) =>
            {
                Object(segment, "id kind enabled replace outDuration audio text words provenance qa candidates selectedCandidateIndex" + (projectVersion >= 3 ? " scope" : ""), projectVersion >= 3 ? "groupId" : "", path: path);
                if (projectVersion >= 3) { Choice(segment.GetProperty("scope"), $"{path}/scope", "passage", "fullTake"); Choice(segment.GetProperty("kind"), $"{path}/kind", "tts", "voiceChanger", "recorded"); }
                Object(segment.GetProperty("replace"), "start end firstWordId lastWordId", path: $"{path}/replace");
                Object(segment.GetProperty("audio"), "assetId trimStart trimEnd stretch gainDb", "tiltDbPerOctave", path: $"{path}/audio");
                Nullable(segment.GetProperty("text"), text =>
                {
                    Object(text, "original new", "audioTags", path: $"{path}/text");
                    if (text.TryGetProperty("audioTags", out var annotations))
                        Array(annotations, $"{path}/text/audioTags", (annotation, annotationPath) => Object(annotation, "beforeToken tag", path: annotationPath));
                });
                Nullable(segment.GetProperty("words"), words => Array(words, $"{path}/words", (word, wordPath) => Object(word, "text start end synthetic", path: wordPath)));
                Object(segment.GetProperty("provenance"), "provider endpoint model voiceId consentRecordId requestId seed createdAt" + (projectVersion >= 3 ? " region" : ""), "pace", path: $"{path}/provenance");
                if (segment.GetProperty("provenance").TryGetProperty("pace", out var pace)) Number(pace, $"{path}/provenance/pace", VoiceLabPace.Minimum, VoiceLabPace.Maximum);
                Object(segment.GetProperty("qa"), "transcriptMatch lufsJumpLu peakDbfs speakerScore", path: $"{path}/qa");
                Array(segment.GetProperty("candidates"), $"{path}/candidates", (candidate, candidatePath) =>
                {
                    Object(candidate, "assetId score rejected", projectVersion >= 3 ? "recipe" : "", path: candidatePath);
                    var recipePath = $"{candidatePath}/recipe";
                    if (candidate.TryGetProperty("recipe", out var recipe)) RenderRecipe(recipe, recipePath);
                    else if (projectVersion >= 3 && candidate.GetProperty("rejected").ValueKind == JsonValueKind.Null)
                        throw Problem(recipePath, "missing required field");
                });
            });
            if (projectVersion >= 3)
            {
                Object(voice.GetProperty("cleanAudio"), "mode assetId mix", path: "voiceLab/cleanAudio");
                Choice(voice.GetProperty("cleanAudio").GetProperty("mode"), "voiceLab/cleanAudio/mode", "off", "on");
                Array(voice.GetProperty("voices"), "voiceLab/voices", (item, path) => { Object(item, "id provider voiceId consentRecordId displayName status", path: path); Choice(item.GetProperty("status"), $"{path}/status", "active", "deleted"); });
                Array(voice.GetProperty("videoAssets"), "voiceLab/videoAssets", (item, path) => Object(item, "id file sha256 durationSeconds frameRate width height", path: path));
            }
        }
        if (root.TryGetProperty("contextDemo", out var demo))
        {
            Object(demo, "format version projectId planId revision sourceContentKey narration assets placements", path: "contextDemo");
            Array(demo.GetProperty("assets"), "contextDemo/assets", (asset, path) =>
            {
                ExpectObject(asset, path);
                if (!asset.TryGetProperty("target", out var target)) throw Problem($"{path}/target", "missing required field");
                Object(target, "kind displayName locator", path: $"{path}/target");
                Choice(target.GetProperty("kind"), $"{path}/target/kind", "desktopApp", "codeProject", "webPage");
            });
            ContextDemoDocument context;
            // The demo decodes as its own document, so its error paths start inside `contextDemo`.
            try { context = ContextDemoCodec.Decode(System.Text.Encoding.UTF8.GetBytes(demo.GetRawText())); }
            catch (JsonException exception)
            {
                var inner = FieldPath(exception.Path);
                throw Problem(inner.Length == 0 ? "contextDemo" : $"contextDemo/{inner}", "invalid value");
            }
            Require(context.ProjectId == root.GetProperty("id").GetString() && context.SourceContentKey == source.GetProperty("contentKey").GetString());
        }
        if (root.TryGetProperty("motionCues", out var cues)) MotionCue.ValidateWire(cues, supportsAgentFields);
        if (root.TryGetProperty("music", out var music)) VoxClip.Core.Domain.Music.MusicProject.ValidateWire(music, supportsTimelineEdits);
        if (root.TryGetProperty("clipEffects", out var effects)) VoxClip.Core.Domain.Effects.ClipEffects.ValidateWire(effects, supportsTimelineEdits, supportsScenes);
        if (root.TryGetProperty("scenes", out var scenes)) VoxClip.Core.Domain.Scenes.ProjectScenes.ValidateWire(scenes);
        if (root.TryGetProperty("clipControls", out var controls)) ClipControlsProject.ValidateWire(controls);
        if (root.TryGetProperty("captionTranslations", out var translations)) VoxClip.Core.Domain.Captions.CaptionTranslations.ValidateWire(translations);
    }

    private static void RenderRecipe(JsonElement recipe, string path)
    {
        Object(recipe, "audio words outDuration seed chunks roomTone seams video qa provenance cost voiceSource voiceRefId consentVerifiedAt", "edgeGain", path: path);
        Object(recipe.GetProperty("audio"), "assetId trimStart trimEnd stretch gainDb", "tiltDbPerOctave", path: $"{path}/audio");
        Nullable(recipe.GetProperty("words"), words => Array(words, $"{path}/words", (word, wordPath) => Object(word, "text start end synthetic", path: wordPath)));
        Array(recipe.GetProperty("chunks"), $"{path}/chunks", (item, itemPath) => Object(item, "sourceStartSample sourceEndSample requestId seed assetId assetSha256 assembledStartFrame assembledEndFrame", path: itemPath));
        Nullable(recipe.GetProperty("roomTone"), item => Object(item, "sourceStartSample sourceEndSample gainDb", "endGainDb", path: $"{path}/roomTone"));
        var seams = recipe.GetProperty("seams"); Object(seams, "in out", path: $"{path}/seams");
        foreach (var side in new[] { "in", "out" })
        {
            var seam = seams.GetProperty(side);
            var seamPath = $"{path}/seams/{side}";
            Object(seam, "kind fadeSamples sourceHandleSamples assetHandleFrames", "microPause", path: seamPath);
            if (seam.TryGetProperty("microPause", out var pause)) Object(pause, "wordStartSeconds wordEndSeconds", path: $"{seamPath}/microPause");
        }
        if (recipe.TryGetProperty("edgeGain", out var gains))
        {
            Object(gains, "", "in out", path: $"{path}/edgeGain");
            foreach (var side in new[] { "in", "out" })
                if (gains.TryGetProperty(side, out var gain))
                {
                    var gainPath = $"{path}/edgeGain/{side}";
                    Object(gain, "gainDb wordSeconds", path: gainPath);
                    Object(gain.GetProperty("wordSeconds"), "wordStartSeconds wordEndSeconds", path: $"{gainPath}/wordSeconds");
                }
        }
        Choice(seams.GetProperty("in").GetProperty("kind"), $"{path}/seams/in/kind", "none", "gap", "hard", "synthToSynth");
        Choice(seams.GetProperty("out").GetProperty("kind"), $"{path}/seams/out/kind", "none", "gap", "hard", "synthToSynth");
        var video = recipe.GetProperty("video");
        Object(video, "mode sourceStartSample sourceEndSample outputSamples retimeFactor zoom faceX faceY assetId provider model requestId windowStartSample windowEndSample syncMode", "cuts", path: $"{path}/video");
        if (video.TryGetProperty("cuts", out var cuts)) Array(cuts, $"{path}/video/cuts", (cut, cutPath) => Object(cut, "startSample endSample", path: cutPath));
        Choice(video.GetProperty("mode"), $"{path}/video/mode", "source", "cut", "retimed", "zoomCover", "lipsync");
        Choice(recipe.GetProperty("voiceSource"), $"{path}/voiceSource", "own", "stock");
        var qa = recipe.GetProperty("qa");
        Object(qa, "transcriptTokens transcriptExact transcriptMatch lufsJumpLu peakDbfs speakerScore speakerThreshold speakerModel speakerPassed", "shortSpeech joinAdvisory outputSpeakerCheckSkipped", path: $"{path}/qa");
        if (qa.TryGetProperty("outputSpeakerCheckSkipped", out var skipped)) Require(skipped.ValueKind == JsonValueKind.True, $"{path}/qa/outputSpeakerCheckSkipped");
        if (qa.TryGetProperty("joinAdvisory", out var advisory))
        {
            Object(advisory, "seams acceptedAt", path: $"{path}/qa/joinAdvisory");
            Array(advisory.GetProperty("seams"), $"{path}/qa/joinAdvisory/seams", (seam, seamPath) => {
                Object(seam, "side excessLu", path: seamPath);
                Choice(seam.GetProperty("side"), $"{seamPath}/side", "left", "right");
                Number(seam.GetProperty("excessLu"), $"{seamPath}/excessLu", 2);
            });
            Timestamp(advisory.GetProperty("acceptedAt"), $"{path}/qa/joinAdvisory/acceptedAt");
        }
        if (qa.TryGetProperty("shortSpeech", out var shortSpeech))
        {
            Object(shortSpeech, "mode recordId consentMethod voicedFrames takeCount", path: $"{path}/qa/shortSpeech");
            Choice(shortSpeech.GetProperty("mode"), $"{path}/qa/shortSpeech/mode", "pooled", "unmeasured");
            Text(shortSpeech.GetProperty("recordId"), $"{path}/qa/shortSpeech/recordId", 0, int.MaxValue);
            Choice(shortSpeech.GetProperty("consentMethod"), $"{path}/qa/shortSpeech/consentMethod", "recordedStatement", "projectAttestation");
            Number(shortSpeech.GetProperty("voicedFrames"), $"{path}/qa/shortSpeech/voicedFrames", 0, int.MaxValue, true);
            Number(shortSpeech.GetProperty("takeCount"), $"{path}/qa/shortSpeech/takeCount", 0, int.MaxValue, true);
        }
        Object(recipe.GetProperty("provenance"), "provider endpoint model voiceId consentRecordId requestId seed createdAt region", "pace", path: $"{path}/provenance");
        if (recipe.GetProperty("provenance").TryGetProperty("pace", out var pace)) Number(pace, $"{path}/provenance/pace", VoiceLabPace.Minimum, VoiceLabPace.Maximum);
        Object(recipe.GetProperty("cost"), "quoteId usd", path: $"{path}/cost");
    }

    private static void Transcript(JsonElement transcript, bool normalizeWordText, string path)
    {
        Object(transcript, "schemaVersion words language languageProbability durationSeconds engine verbatim refined pipelineVersion rawKey createdAt", path: path);
        Number(transcript.GetProperty("schemaVersion"), $"{path}/schemaVersion", 1, 1, true);
        Nullable(transcript.GetProperty("language"), value => String(value, $"{path}/language", "[a-z]{2,3}(?:-[A-Za-z0-9]{2,8})*")); Nullable(transcript.GetProperty("languageProbability"), value => Number(value, $"{path}/languageProbability", 0, 1));
        Number(transcript.GetProperty("durationSeconds"), $"{path}/durationSeconds", 0); Boolean(transcript.GetProperty("verbatim"), $"{path}/verbatim"); Boolean(transcript.GetProperty("refined"), $"{path}/refined"); Number(transcript.GetProperty("pipelineVersion"), $"{path}/pipelineVersion", 1, int.MaxValue, true);
        String(transcript.GetProperty("rawKey"), $"{path}/rawKey", Hash); Timestamp(transcript.GetProperty("createdAt"), $"{path}/createdAt");
        var engine = transcript.GetProperty("engine"); Object(engine, "id modelId modelSha256 engineVersion locale", path: path + "/engine"); Choice(engine.GetProperty("id"), $"{path}/engine/id", "elevenlabs", "whispercpp", "apple-speech");
        Nullable(engine.GetProperty("modelId"), value => Text(value, $"{path}/engine/modelId", 0, 128)); Nullable(engine.GetProperty("modelSha256"), value => String(value, $"{path}/engine/modelSha256", Hash));
        Text(engine.GetProperty("engineVersion"), $"{path}/engine/engineVersion", 1, 128); Nullable(engine.GetProperty("locale"), value => Text(value, $"{path}/engine/locale", 0, 35));
        var ids = new HashSet<string>(StringComparer.Ordinal);
        var previousStart = double.NegativeInfinity;
        Array(transcript.GetProperty("words"), path + "/words", (word, wordPath) =>
        {
            Object(word, "id text kind start end rawStart rawEnd conf speaker timing", path: wordPath); String(word.GetProperty("id"), $"{wordPath}/id", Id); WordText(word.GetProperty("text"), normalizeWordText, $"{wordPath}/text"); Choice(word.GetProperty("kind"), $"{wordPath}/kind", "word", "event", "unlabeledSpeech");
            Number(word.GetProperty("start"), $"{wordPath}/start", 0); Number(word.GetProperty("end"), $"{wordPath}/end", 0);
            var start = word.GetProperty("start").GetDouble();
            Require(start >= previousStart && word.GetProperty("end").GetDouble() > start && ids.Add(word.GetProperty("id").GetString()!));
            previousStart = start;
            Nullable(word.GetProperty("rawStart"), value => Number(value, $"{wordPath}/rawStart", 0)); Nullable(word.GetProperty("rawEnd"), value => Number(value, $"{wordPath}/rawEnd", 0)); Nullable(word.GetProperty("conf"), value => Number(value, $"{wordPath}/conf", 0, 1));
            Nullable(word.GetProperty("speaker"), value => Text(value, $"{wordPath}/speaker", 0, 64)); Choice(word.GetProperty("timing"), $"{wordPath}/timing", "native", "dtw", "tokenGrouped", "runGrouped", "detected");
        });
    }

    private static void WordText(JsonElement value, bool normalizeWordText, string path)
    {
        Require(value.ValueKind == JsonValueKind.String, path);
        var text = value.GetString()!;
        if (normalizeWordText) text = EditingAlgorithms.Nfc(text);
        Require(text.EnumerateRunes().Count() is >= 1 and <= 200, path);
        Require(text == EditingAlgorithms.JsTrim(text) && string.Equals(EditingAlgorithms.Nfc(text), text, StringComparison.Ordinal), path);
    }

    private static void Position(JsonElement position, string path)
    {
        Object(position, "x y", path: path);
        Number(position.GetProperty("x"), $"{path}/x", 0, 1); Number(position.GetProperty("y"), $"{path}/y", 0, 1);
    }

    private static void At(string path, Action validate)
    {
        try { validate(); }
        catch (JsonException) { throw Problem(path, "invalid value"); }
    }

    // "$.a.b[0]['key']" (System.Text.Json) as "a/b/0/key"; empty when unknown.
    // The path stops before the first key that is not a plain identifier, so a rejected key is never printed.
    internal static string FieldPath(string? jsonPath)
    {
        if (jsonPath is not { Length: > 1 } || jsonPath[0] != '$') return "";
        var segments = new List<string>();
        foreach (Match match in Regex.Matches(jsonPath[1..], @"\.([^.\[]+)|\[(\d+)\]|\['(.*?)'\]"))
        {
            var segment = match.Groups[1].Success ? match.Groups[1].Value : match.Groups[2].Success ? match.Groups[2].Value : match.Groups[3].Value;
            if (!PathKey.IsMatch(segment)) break;
            segments.Add(segment);
        }
        return string.Join('/', segments);
    }

    private static void Timestamp(JsonElement value, string path)
        => Require(value.ValueKind == JsonValueKind.String && UtcTimestamp.TryParse(value.GetString(), out _), path);

    private static VoxClipException Problem(string path, string reason) => new(VoxClipErrorCode.ProjectUnreadable, $"{path}: {reason}");

    private static void ExpectObject(JsonElement value, string path)
    {
        if (value.ValueKind != JsonValueKind.Object) throw Problem(path, "expected object");
    }

    /// <summary>Below v10 (ADR-R60, ADR-R61) a turn is never queued (#112), its aim names no picture mark (no mark kind, shape or
    /// source frame) and its change rows name no clip, previous label, versions (#114) or decision stamp (#113).</summary>
    // An explicit null is not an absent field (Mac AgentThreadWire): decoding would drop it and the next save lose it in silence.
    private static void RejectNullLinkFields(JsonElement thread)
    {
        if (!thread.TryGetProperty("turns", out var turns) || turns.ValueKind != JsonValueKind.Array) return;
        foreach (var (turn, t) in turns.EnumerateArray().Select((turn, t) => (turn, t)))
            if (turn.ValueKind == JsonValueKind.Object && turn.TryGetProperty("links", out var links) && links.ValueKind == JsonValueKind.Array)
                foreach (var (link, l) in links.EnumerateArray().Select((link, l) => (link, l)))
                    foreach (var field in (string[])["url", "start", "end", "source"])
                        if (link.ValueKind == JsonValueKind.Object && link.TryGetProperty(field, out var value) && value.ValueKind == JsonValueKind.Null)
                            throw Problem($"agentThread/turns/{t}/links/{l}/{field}", "expected a value, not null");
    }

    private static void RejectAgentFields(JsonElement thread)
    {
        if (!thread.TryGetProperty("turns", out var turns) || turns.ValueKind != JsonValueKind.Array) return;
        foreach (var (turn, t) in turns.EnumerateArray().Select((turn, t) => (turn, t)))
        {
            if (turn.ValueKind != JsonValueKind.Object) continue;
            if (turn.TryGetProperty("state", out var state) && state.ValueKind == JsonValueKind.String && state.GetString() == "queued")
                throw Problem("agentThread", "queued chat turns need schema version 10");
            if (turn.TryGetProperty("request", out var request) && request.ValueKind == JsonValueKind.Object &&
                request.TryGetProperty("aim", out var aim) && aim.ValueKind == JsonValueKind.Object &&
                (aim.TryGetProperty("kind", out var kind) && kind.ValueKind == JsonValueKind.String && kind.GetString() == "mark" ||
                    aim.TryGetProperty("shape", out _) || aim.TryGetProperty("sourceSeconds", out _)))
                throw Problem("agentThread", "picture marks need schema version 10");
            if (turn.TryGetProperty("links", out var links) && links.ValueKind == JsonValueKind.Array)
                foreach (var (link, l) in links.EnumerateArray().Select((link, l) => (link, l)))
                    foreach (var field in (string[])["url", "start", "end", "source"])
                        if (link.ValueKind == JsonValueKind.Object && link.TryGetProperty(field, out _))
                            throw Problem($"agentThread/turns/{t}/links/{l}", "unknown field");
            if (turn.TryGetProperty("offers", out var offers) && offers.ValueKind == JsonValueKind.Array)
                foreach (var (offer, o) in offers.EnumerateArray().Select((offer, o) => (offer, o)))
                    if (offer.ValueKind == JsonValueKind.Object && offer.TryGetProperty("musicShape", out _))
                        throw Problem($"agentThread/turns/{t}/offers/{o}", "unknown field");
            if (!turn.TryGetProperty("changes", out var changes) || changes.ValueKind != JsonValueKind.Array) continue;
            foreach (var (change, c) in changes.EnumerateArray().Select((change, c) => (change, c)))
                foreach (var field in (string[])["clipId", "previousLabel", "alternates", "chosenAlternate", "decidedAt"])
                    if (change.ValueKind == JsonValueKind.Object && change.TryGetProperty(field, out _))
                        throw Problem($"agentThread/turns/{t}/changes/{c}", "unknown field");
        }
    }

    private static void Object(JsonElement value, string required, string optional = "", string path = "/")
    {
        ExpectObject(value, path);
        var keys = required.Split(' ', StringSplitOptions.RemoveEmptyEntries);
        foreach (var key in keys)
        {
            if (value.TryGetProperty(key, out _)) continue;
            throw Problem(path == "/" ? key : path + "/" + key, "missing required field");
        }
        var allowed = keys.Concat(optional.Split(' ', StringSplitOptions.RemoveEmptyEntries)).ToHashSet(StringComparer.Ordinal);
        foreach (var property in value.EnumerateObject())
        {
            if (allowed.Contains(property.Name)) continue;
            throw Problem(path, "unknown field");
        }
    }

    private static void Array(JsonElement value, string path, Action<JsonElement, string> validate)
    {
        if (value.ValueKind != JsonValueKind.Array) throw Problem(path, "expected array");
        var index = 0;
        foreach (var item in value.EnumerateArray())
        {
            var itemPath = $"{path}/{index++}";
            At(itemPath, () => validate(item, itemPath));
        }
    }

    // A key that fails its pattern is reported at the map; an accepted key names its entry only when it is a plain identifier.
    private static void Dictionary(JsonElement value, string path, Action<string, JsonElement, string> validate, string? keyPattern = null)
    {
        ExpectObject(value, path);
        foreach (var property in value.EnumerateObject())
        {
            if (keyPattern is not null) Pattern(property.Name, path, keyPattern);
            var entryPath = Entry(path, property.Name);
            At(entryPath, () => validate(property.Name, property.Value, entryPath));
        }
    }

    private static readonly Regex PathKey = new(@"\A[A-Za-z0-9._:-]{1,128}\z", RegexOptions.CultureInvariant);
    private static string Entry(string parent, string key) => PathKey.IsMatch(key) ? $"{parent}/{key}" : parent;

    private static void UniqueStrings(JsonElement value, string pattern, string path)
    {
        var found = new HashSet<string>(StringComparer.Ordinal);
        Array(value, path, (item, itemPath) => { String(item, itemPath, pattern); Require(found.Add(item.GetString()!)); });
    }

    private static void UniqueIds(IEnumerable<string> ids)
    {
        var found = new HashSet<string>(StringComparer.Ordinal);
        foreach (var id in ids) Require(found.Add(id));
    }

    private static void Nullable(JsonElement value, Action<JsonElement> validate) { if (value.ValueKind != JsonValueKind.Null) validate(value); }
    private static void ValidateListenThrough(JsonElement clip, string path)
    {
        if (!clip.TryGetProperty("listenThrough", out var verdict)) return;
        Object(verdict, "holdsTogether", "reason notChecked", path + "/listenThrough");
        Boolean(verdict.GetProperty("holdsTogether"), path + "/listenThrough/holdsTogether");
        if (verdict.TryGetProperty("notChecked", out var skipped))
        {
            Choice(skipped, path + "/listenThrough/notChecked", "unavailable", "metered");
            if (verdict.GetProperty("holdsTogether").GetBoolean() || verdict.TryGetProperty("reason", out _))
                throw Problem(path + "/listenThrough/notChecked", "invalid unchecked verdict");
        }
        if (verdict.TryGetProperty("reason", out var reason)) Text(reason, path + "/listenThrough/reason", 1, 486);
    }

    private static void Boolean(JsonElement value, string path) => Require(value.ValueKind is JsonValueKind.True or JsonValueKind.False, path);
    private static void Text(JsonElement value, string path, int minimum, int maximum)
    {
        Require(value.ValueKind == JsonValueKind.String, path);
        var length = value.GetString()!.EnumerateRunes().Count();
        Require(length >= minimum && length <= maximum, path);
    }
    private static void String(JsonElement value, string path, string pattern) { Require(value.ValueKind == JsonValueKind.String, path); Pattern(value.GetString()!, path, pattern); }
    private static void Pattern(string value, string path, string pattern) => Require(Regex.IsMatch(value, "\\A(?:" + pattern + ")\\z",
        RegexOptions.CultureInvariant | RegexOptions.NonBacktracking, Regex.InfiniteMatchTimeout), path);
    private static void Choice(JsonElement value, string path, params string[] choices) => Require(value.ValueKind == JsonValueKind.String && choices.Contains(value.GetString(), StringComparer.Ordinal), path);
    private static void Number(JsonElement value, string path, double minimum, double maximum = double.MaxValue, bool integer = false)
    {
        Require(value.ValueKind == JsonValueKind.Number && value.TryGetDouble(out _), path);
        var number = value.GetDouble();
        Require(double.IsFinite(number) && number >= minimum && number <= maximum && (!integer || Math.Truncate(number) == number), path);
    }
    private static void Require(bool condition) { if (!condition) throw new JsonException("Project schema validation failed."); }
    private static void Require(bool condition, string path) { if (!condition) throw Problem(path, "invalid value"); }
    private static void RejectDuplicateKeys(JsonElement element)
    {
        if (element.ValueKind == JsonValueKind.Object)
        {
            var keys = new HashSet<string>(StringComparer.Ordinal);
            foreach (var property in element.EnumerateObject()) { Require(keys.Add(property.Name)); RejectDuplicateKeys(property.Value); }
        }
        else if (element.ValueKind == JsonValueKind.Array) foreach (var item in element.EnumerateArray()) RejectDuplicateKeys(item);
    }
}
