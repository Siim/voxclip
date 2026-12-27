using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Domain.Effects;

/// <summary>The schema-v4 <c>clipEffects</c> field (doc/spec/ai.md §18.2): Ask Claude's censoring, overlays, freeze frames
/// and sound effects. Windows opens, validates and saves each entry unchanged as its JSON, and renders them in preview and
/// export through <see cref="ClipEffect"/> (ai.md §18.5). The rules match the Mac Core's ClipEffects (Swift) and the shared
/// vectors in shared/fixtures/clip-effects.</summary>
public static class ClipEffects
{
    /// <summary>The effects a render of <paramref name="clipId"/> (null: the full video) draws: every censor effect, and the
    /// others of that clip.</summary>
    public static IReadOnlyList<ClipEffect> Rendered(Project project, string? clipId)
        => project.ClipEffects.Select(ClipEffect.Parse).Where(effect => effect.IsCensor || effect.ClipId == clipId).ToArray();

    private const string Identifier = "[A-Za-z0-9][A-Za-z0-9._:-]{0,63}";
    private const string SoundFile = "[0-9a-f-]{36}/sfx-[a-z0-9][a-z0-9_-]{0,57}\\.(mp3|m4a|wav|aif|aiff|flac|ogg)";
    private static readonly string[] Common = ["id", "clipId", "kind", "start", "end"];
    private static readonly HashSet<string> Censor = new(["bleep", "mute", "blur", "pixelate"], StringComparer.Ordinal);
    private static readonly string[] BundledSounds = ["whoosh", "pop", "ding"];
    private static readonly string[] GeneratedSettings = ["lengthSeconds", "brightness", "pitchSemitones", "pan", "peakDb", "variation"];

    /// <summary>What Windows says about a clip whose render holds sounds the Mac makes from their settings (schema v11).</summary>
    public const string MacOnlySoundsMessage = "This clip has sounds that only the Mac app can make yet";

    /// <summary>What to say before exporting <paramref name="clipId"/> (null: the full video): <see cref="MacOnlySoundsMessage"/>
    /// when its render holds a sound the Mac makes, otherwise null. The export goes on with them silent.</summary>
    public static string? MacOnlySoundsNotice(Project project, string? clipId) =>
        Rendered(project, clipId).Any(effect => effect.Kind == "sound" && effect.Sound?.Source == "generated") ? MacOnlySoundsMessage : null;

    /// <summary>What to say before exporting <paramref name="clipIds"/>: <see cref="MacOnlySoundsMessage"/> for one target with
    /// such sounds, a plural line when several targets include one, otherwise null.</summary>
    public static string? MacOnlySoundsNoticeForTargets(Project project, IReadOnlyList<string?> clipIds)
    {
        var withSounds = clipIds.Count(id => MacOnlySoundsNotice(project, id) is not null);
        return withSounds == 0 ? null : clipIds.Count == 1 ? MacOnlySoundsMessage : "Some of these clips have sounds that only the Mac app can make yet";
    }

    /// <summary>The most Unicode scalars a sound's title has.</summary>
    public const int MaximumSoundTitleScalars = 200;

    /// <summary><paramref name="effects"/> with each bundled or library sound's title over <see cref="MaximumSoundTitleScalars"/>
    /// shortened (<see cref="ShortenedTitle"/>), as the Mac reads it (review of 6c, finding 2): an older project never fails to
    /// open over a title. A sound VoxClip makes keeps the strict rule; every other entry stays the JSON it was.</summary>
    internal static IReadOnlyList<JsonElement> ShortenedTitles(IReadOnlyList<JsonElement> effects)
    {
        JsonElement[]? result = null;
        for (var index = 0; index < effects.Count; index++)
        {
            var effect = effects[index];
            if (effect.ValueKind != JsonValueKind.Object || !effect.TryGetProperty("sound", out var sound) || sound.ValueKind != JsonValueKind.Object ||
                !sound.TryGetProperty("source", out var source) || source.ValueKind != JsonValueKind.String || source.GetString() == "generated" ||
                !sound.TryGetProperty("title", out var title) || title.ValueKind != JsonValueKind.String) continue;
            var text = title.GetString()!;
            var shortened = ShortenedTitle(text);
            if (string.Equals(shortened, text, StringComparison.Ordinal)) continue;
            var node = JsonNode.Parse(effect.GetRawText())!;
            node["sound"]!["title"] = shortened;
            result ??= effects.ToArray();
            using var document = JsonDocument.Parse(node.ToJsonString());
            result[index] = document.RootElement.Clone();
        }
        return result ?? effects;
    }

    /// <summary><paramref name="title"/> cut after its last whole character (text element) within
    /// <see cref="MaximumSoundTitleScalars"/> scalars, at a scalar only when its first character alone is longer.</summary>
    internal static string ShortenedTitle(string title)
    {
        if (title.EnumerateRunes().Count() <= MaximumSoundTitleScalars) return title;
        var kept = new StringBuilder();
        var scalars = 0;
        var elements = StringInfo.GetTextElementEnumerator(title);
        while (elements.MoveNext())
        {
            var element = (string)elements.Current;
            scalars += element.EnumerateRunes().Count();
            if (scalars > MaximumSoundTitleScalars) break;
            kept.Append(element);
        }
        if (kept.Length == 0) foreach (var rune in title.EnumerateRunes().Take(MaximumSoundTitleScalars)) kept.Append(rune.ToString());
        return kept.ToString();
    }

    /// <summary>The sounds the Mac makes from their settings (schema v11), with the lengths each kind can have. Windows keeps
    /// them and renders them silent; the Mac makes them in every preview and export.</summary>
    public static (double Min, double Max)? GeneratedLengthRange(string? kind) => kind switch
    {
        "hit" => (0.3, 4), "riser" => (0.25, 30), "whoosh" => (0.15, 3), "tick" => (0.01, 0.15), "pop" => (0.05, 0.5), "chime" => (0.5, 6),
        _ => null
    };
    private static readonly string[] Positions = ["top", "center", "bottom", "topLeft", "topRight", "bottomLeft", "bottomRight"];

    /// <summary>A whole number however it is written (1, 1.0 or 1e0), as the Mac reads one; null for a fraction or a number past
    /// the integers a double keeps.</summary>
    private static long? WholeNumber(JsonElement value) =>
        value.ValueKind == JsonValueKind.Number && value.TryGetDouble(out var number) && double.IsFinite(number) && Math.Floor(number) == number
            && Math.Abs(number) <= 9_007_199_254_740_991 ? (long)number : null;

    /// <summary>The keys a kind writes besides id, clipId, kind, start and end; null for an unknown kind.</summary>
    public static string[]? KindKeys(string kind) => kind switch
    {
        "bleep" or "mute" => ["wordIds"],
        "blur" or "pixelate" => ["rect", "tracking", "track"],
        "title" or "lowerThird" => ["text", "position"],
        "motionTemplate" => ["template"],
        "sticker" => ["text", "position", "scale"],
        "arrow" or "circle" => ["rect"],
        "progress" => ["position"],
        "freeze" => [],
        "sound" => ["sound", "gainDb"],
        "colourLook" => ["look"],
        "speedForPart" => ["rate"],
        "illustration" => ["imageFile"],
        _ => null
    };

    /// <summary>True for the kinds that render wherever their range plays (every clip and the full video).</summary>
    public static bool IsCensor(string kind) => Censor.Contains(kind);

    private static bool Matches(string? value, string pattern) => value is not null &&
        Regex.IsMatch(value, "\\A(?:" + pattern + ")\\z", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    /// <summary>Strict wire shape: a non-empty list (absent when empty), exact keys per kind and JSON types.</summary>
    internal static bool UsesTimelineEditFields(JsonElement entry)
    {
        if (entry.ValueKind != JsonValueKind.Object) return false;
        if (new[] { "fadeInSeconds", "fadeOutSeconds", "mediaOffsetSeconds", "gainPoints" }.Any(key => entry.TryGetProperty(key, out _))) return true;
        return entry.TryGetProperty("kind", out var kind) && kind.ValueKind == JsonValueKind.String && kind.GetString() == "sound" &&
            entry.TryGetProperty("sound", out var sound) && sound.ValueKind == JsonValueKind.Object &&
            sound.TryGetProperty("durationSeconds", out var duration) && TimelineEditFields.IsNumber(duration) &&
            entry.TryGetProperty("start", out var start) && TimelineEditFields.IsNumber(start) &&
            entry.TryGetProperty("end", out var end) && TimelineEditFields.IsNumber(end) &&
            Math.Abs(end.GetDouble() - start.GetDouble() - duration.GetDouble()) >= 1e-6;
    }

    internal static void ValidateWire(JsonElement value, bool timelineEdits, bool generatedSounds = false)
    {
        Require(value.ValueKind == JsonValueKind.Array && value.GetArrayLength() is >= 1 and <= 500);
        foreach (var entry in value.EnumerateArray()) ValidateWireEntry(entry, timelineEdits, generatedSounds);
    }

    private static void ValidateWireEntry(JsonElement entry, bool timelineEdits = true, bool generatedSounds = true)
    {
        {
            Require(entry.ValueKind == JsonValueKind.Object);
            Require(entry.TryGetProperty("kind", out var kindValue) && kindValue.ValueKind == JsonValueKind.String);
            var keys = KindKeys(kindValue.GetString()!);
            Require(keys is not null);
            var kind = kindValue.GetString()!;
            var fields = Common.Concat(keys!);
            if (kind is "title" or "lowerThird" && entry.TryGetProperty("rect", out var anchor))
            {
                Require(RectIsValid(anchor));
                fields = fields.Append("rect");
            }
            if (entry.TryGetProperty("animation", out var animation) && kind is "title" or "lowerThird" or "sticker")
            {
                Require(animation.ValueKind == JsonValueKind.String && animation.GetString() == (kind == "sticker" ? "pop" : "rise"));
                fields = fields.Append("animation");
            }
            if (timelineEdits && kind is not ("bleep" or "mute" or "speedForPart" or "freeze"))
                foreach (var key in new[] { "fadeInSeconds", "fadeOutSeconds" })
                    if (entry.TryGetProperty(key, out var fade))
                    {
                        Require(TimelineEditFields.IsNumber(fade) && fade.GetDouble() is >= 0 and <= 5);
                        fields = fields.Append(key);
                    }
            if (timelineEdits && kind == "sound")
            {
                if (entry.TryGetProperty("mediaOffsetSeconds", out var offset))
                {
                    Require(TimelineEditFields.IsNumber(offset));
                    fields = fields.Append("mediaOffsetSeconds");
                }
                if (entry.TryGetProperty("gainPoints", out var points))
                {
                    Require(ItemShape.ValidGainPointsWire(points) && ItemShape.ValidGainPoints(ItemShape.ReadGainPoints(points)));
                    fields = fields.Append("gainPoints");
                }
            }
            Object(entry, fields);
            Require(entry.GetProperty("id").ValueKind == JsonValueKind.String);
            Require(entry.GetProperty("clipId").ValueKind is JsonValueKind.String or JsonValueKind.Null);
            Number(entry.GetProperty("start")); Number(entry.GetProperty("end"));
            if (kind == "motionTemplate") Require(MotionTemplate.Read(entry.GetProperty("template")) is not null);
            if (entry.TryGetProperty("wordIds", out var words))
            {
                Require(words.ValueKind == JsonValueKind.Array);
                foreach (var word in words.EnumerateArray()) Require(word.ValueKind == JsonValueKind.String);
            }
            if (entry.TryGetProperty("rect", out var rect)) Rect(rect, false);
            if (entry.TryGetProperty("tracking", out var tracking)) Require(tracking.ValueKind == JsonValueKind.String);
            if (entry.TryGetProperty("track", out var track))
            {
                Require(track.ValueKind == JsonValueKind.Array);
                foreach (var sample in track.EnumerateArray()) Rect(sample, true);
            }
            foreach (var key in new[] { "text", "position", "look", "imageFile" })
                if (entry.TryGetProperty(key, out var text)) Require(text.ValueKind == JsonValueKind.String);
            foreach (var key in new[] { "scale", "gainDb", "rate" })
                if (entry.TryGetProperty(key, out var number)) Number(number);
            if (entry.TryGetProperty("sound", out var sound))
            {
                Require(sound.ValueKind == JsonValueKind.Object && sound.TryGetProperty("source", out var source) && source.ValueKind == JsonValueKind.String);
                var bundled = sound.GetProperty("source").GetString() == "bundled";
                var generated = sound.GetProperty("source").GetString() == "generated";
                Require(bundled || sound.GetProperty("source").GetString() == "library" || (generated && generatedSounds));
                Object(sound, bundled ? ["source", "id", "durationSeconds", "title", "license"]
                    : generated ? ["source", "kind", "settings", "durationSeconds", "title", "license"]
                    : ["source", "file", "sha256", "durationSeconds", "title", "creator", "license", "attribution", "sourceUrl"]);
                Number(sound.GetProperty("durationSeconds"));
                foreach (var key in bundled ? new[] { "id", "title", "license" } : generated ? ["kind", "title", "license"] : ["file", "sha256", "title", "license"])
                    Require(sound.GetProperty(key).ValueKind == JsonValueKind.String);
                if (generated)
                {
                    var settings = sound.GetProperty("settings");
                    Object(settings, GeneratedSettings);
                    foreach (var key in GeneratedSettings) Number(settings.GetProperty(key));
                    Require(WholeNumber(settings.GetProperty("variation")) is not null);
                }
                else if (!bundled)
                    foreach (var key in new[] { "creator", "attribution", "sourceUrl" })
                        Require(sound.GetProperty(key).ValueKind is JsonValueKind.String or JsonValueKind.Null);
            }
        }
    }

    /// <summary>The typed rules: v4 only, unique ids, the clip and words exist, and each kind's own limits.</summary>
    public static void Validate(Project project)
    {
        if (project.ClipEffects.Count == 0) return;
        Require(project.SchemaVersion >= 4 && project.ClipEffects.Count <= 500);
        var clips = project.Edits.Clips.Select(clip => clip.Id).ToHashSet(StringComparer.Ordinal);
        var words = ProjectClock.Build(project).Words.Select(word => word.Id).ToHashSet(StringComparer.Ordinal);
        var identities = new HashSet<string>(StringComparer.Ordinal);
        var timelineEdits = project.SchemaVersion >= TimelineEditFields.Version;
        foreach (var effect in project.ClipEffects)
        {
            ValidateWireEntry(effect, timelineEdits);
            Require(timelineEdits || !UsesTimelineEditFields(effect));
            Validate(effect, project.Id, timelineEdits);
            Require(identities.Add(effect.GetProperty("id").GetString()!));
            var clip = effect.GetProperty("clipId");
            Require(clip.ValueKind == JsonValueKind.Null || clips.Contains(clip.GetString()!));
            if (effect.TryGetProperty("wordIds", out var ids))
                foreach (var id in ids.EnumerateArray()) Require(words.Contains(id.GetString()!));
        }
    }

    private static void Validate(JsonElement effect, string projectId, bool timelineEdits)
    {
        var kind = effect.GetProperty("kind").GetString()!;
        var start = effect.GetProperty("start").GetDouble();
        var end = effect.GetProperty("end").GetDouble();
        Require(Matches(effect.GetProperty("id").GetString(), Identifier));
        var clip = effect.GetProperty("clipId");
        Require(clip.ValueKind == JsonValueKind.Null || Matches(clip.GetString(), Identifier));
        Require(start >= 0 && end > start && end - start <= 600 + 1e-9);
        if (kind is "colourLook" or "speedForPart" or "illustration") Require(clip.ValueKind == JsonValueKind.String);
        if (kind == "colourLook") Require(effect.GetProperty("look").GetString() is "original" or "muted" or "warm" or "bw");
        if (kind == "speedForPart") Require(effect.GetProperty("rate").GetDouble() is >= 0.5 and <= 2);
        if (kind == "illustration")
        {
            var image = effect.GetProperty("imageFile").GetString();
            Require(Matches(image, @"[0-9a-f-]{36}/illustration-[0-9a-f]{64}\.png") && image!.StartsWith(projectId + "/", StringComparison.Ordinal));
        }
        if (effect.TryGetProperty("wordIds", out var words))
        {
            var ids = words.EnumerateArray().Select(word => word.GetString()!).ToArray();
            Require(ids.Length is >= 1 and <= 200 && ids.Distinct(StringComparer.Ordinal).Count() == ids.Length && ids.All(id => Matches(id, Identifier)));
        }
        if (effect.TryGetProperty("rect", out var rect)) Require(RectIsValid(rect));
        if (effect.TryGetProperty("track", out var track))
        {
            var tracking = effect.GetProperty("tracking").GetString();
            Require(tracking is "none" or "face" or "saliency" && track.GetArrayLength() <= 2401 && (tracking != "none" || track.GetArrayLength() == 0));
            var previous = double.NegativeInfinity;
            foreach (var sample in track.EnumerateArray())
            {
                var t = sample.GetProperty("t").GetDouble();
                Require(t > previous && RectIsValid(sample));
                previous = t;
            }
        }
        if (effect.TryGetProperty("text", out var textValue))
        {
            var text = textValue.GetString()!;
            var scalars = text.EnumerateRunes().Count();
            Require(text.Length > 0 && scalars <= (kind == "sticker" ? 16 : 80) && text == text.Trim() &&
                !text.EnumerateRunes().Any(rune => Rune.GetUnicodeCategory(rune) == UnicodeCategory.Control));
        }
        if (effect.TryGetProperty("position", out var position))
        {
            var value = position.GetString();
            Require(Positions.Contains(value) && (kind != "progress" || value is "top" or "bottom"));
        }
        if (effect.TryGetProperty("scale", out var scale)) Require(scale.GetDouble() is >= 0.5 and <= 3);
        if (kind == "freeze") Require(end - start <= 5 + 1e-9);
        if (effect.TryGetProperty("sound", out var sound))
        {
            var gain = effect.GetProperty("gainDb").GetDouble();
            var duration = sound.GetProperty("durationSeconds").GetDouble();
            var title = sound.GetProperty("title").GetString()!;
            var license = sound.GetProperty("license").GetString();
            // Unicode scalars, as the Mac counts them: a letter outside the BMP is one, not two UTF-16 units.
            Require(gain is >= -30 and <= 6 && duration is > 0 and <= 10 && title.EnumerateRunes().Count() is >= 1 and <= MaximumSoundTitleScalars);
            var length = end - start;
            if (timelineEdits)
            {
                var offset = effect.TryGetProperty("mediaOffsetSeconds", out var mediaOffset) ? mediaOffset.GetDouble() : 0;
                var tolerance = Math.Min(1e-9, Math.BitIncrement(end) - end);
                // A sound VoxClip makes may be shorter than the shortest item: it lies in a 0.05 s item (package 6c).
                var item = sound.GetProperty("source").GetString() == "generated" ? Math.Max(duration, 0.05) : duration;
                Require(offset >= 0 && offset < duration && length >= 0.05 - tolerance && length <= item - offset + tolerance);
            }
            else Require(Math.Abs(length - duration) < 1e-6);
            if (sound.GetProperty("source").GetString() == "bundled")
                Require(BundledSounds.Contains(sound.GetProperty("id").GetString()) && license == "cc0");
            else if (sound.GetProperty("source").GetString() == "generated")
            {
                var settings = sound.GetProperty("settings");
                var range = GeneratedLengthRange(sound.GetProperty("kind").GetString());
                var seconds = settings.GetProperty("lengthSeconds").GetDouble();
                Require(range is { } kindRange && seconds >= kindRange.Min && seconds <= kindRange.Max && duration == seconds && license == "cc0");
                Require(settings.GetProperty("brightness").GetDouble() is >= 0 and <= 1 && settings.GetProperty("pitchSemitones").GetDouble() is >= -12 and <= 12 &&
                    settings.GetProperty("pan").GetDouble() is >= -1 and <= 1 && settings.GetProperty("peakDb").GetDouble() is >= -60 and <= -1 &&
                    WholeNumber(settings.GetProperty("variation")) is >= 0 and <= int.MaxValue);
            }
            else
            {
                var file = sound.GetProperty("file").GetString();
                Require(Matches(file, SoundFile) && file!.StartsWith(projectId + "/", StringComparison.Ordinal));
                Require(Matches(sound.GetProperty("sha256").GetString(), "[0-9a-f]{64}") && license is "cc0" or "by" or "pdm");
                var attribution = sound.GetProperty("attribution");
                Require(license != "by" || (attribution.ValueKind == JsonValueKind.String && attribution.GetString()!.Length is >= 1 and <= 1000));
                var creator = sound.GetProperty("creator");
                Require(creator.ValueKind == JsonValueKind.Null || creator.GetString()!.Length is >= 1 and <= 200);
                var url = sound.GetProperty("sourceUrl");
                Require(url.ValueKind == JsonValueKind.String && url.GetString()!.Length <= 2048 && Matches(url.GetString(), "https://[^\\s]+"));
            }
        }
    }

    /// <summary>Whether one entry passes the wire shape and its kind's rules (ids, ranges, rects, text, sounds) for
    /// <paramref name="projectId"/>; the project-level checks (clip and words exist, unique ids) are <see cref="Validate(Project)"/>'s.</summary>
    public static bool IsValidEntry(JsonElement entry, string projectId)
    {
        try { ValidateWireEntry(entry); Validate(entry, projectId, UsesTimelineEditFields(entry)); return true; }
        catch (Exception exception) when (exception is VoxClipException or InvalidOperationException or KeyNotFoundException or FormatException) { return false; }
    }

    /// <summary>The first free id <c>fx-{kind}-{n}</c>, n from 1. Twin of the Mac <c>nextID</c>.</summary>
    public static string NextId(string kind, IReadOnlySet<string> existing)
    {
        var index = 1;
        while (existing.Contains(Id(kind, index))) index++;
        return Id(kind, index);
        static string Id(string kind, int index) => string.Concat("fx-", kind, "-", index.ToString(CultureInfo.InvariantCulture));
    }

    /// <summary>The project with these effects added (an existing id replaced in place), promoted to v4 on its first effect.</summary>
    public static Project Adding(IReadOnlyList<JsonElement> effects, Project project)
    {
        if (effects.Count == 0) return project;
        var result = project.SchemaVersion == 4 ? project : ContextDemoProject.UpgradeToV4(project);
        var list = result.ClipEffects.ToList();
        foreach (var effect in effects)
        {
            var id = effect.GetProperty("id").GetString();
            var index = list.FindIndex(item => item.GetProperty("id").GetString() == id);
            if (index >= 0) list[index] = effect.Clone(); else list.Add(effect.Clone());
        }
        result = result with { ClipEffects = list };
        result = TimelineEditFields.Promoting(result);
        Validate(result);
        return result;
    }

    /// <summary>Keeps effects whose clip still exists (full-video effects stay) and whose words are still in the transcript.</summary>
    public static IReadOnlyList<JsonElement> Pruned(IReadOnlyList<JsonElement> effects, IEnumerable<string> clipIds, IEnumerable<string>? wordIds = null)
    {
        var clips = clipIds.ToHashSet(StringComparer.Ordinal);
        var words = wordIds?.ToHashSet(StringComparer.Ordinal);
        return effects.Where(effect =>
        {
            var clip = effect.GetProperty("clipId");
            if (clip.ValueKind == JsonValueKind.String && !clips.Contains(clip.GetString()!)) return false;
            if (words is not null && effect.TryGetProperty("wordIds", out var ids) && ids.EnumerateArray().Any(id => !words.Contains(id.GetString()!))) return false;
            return true;
        }).ToArray();
    }

    /// <summary>The mark aim's region on a motion cue or footage placement: a normalized source box inside the frame.</summary>
    internal static bool RegionIsValid(JsonElement region) =>
        region.ValueKind == JsonValueKind.Object &&
        region.EnumerateObject().Select(property => property.Name).ToHashSet(StringComparer.Ordinal).SetEquals(["x", "y", "width", "height"]) &&
        region.EnumerateObject().All(property => property.Value.ValueKind == JsonValueKind.Number &&
            property.Value.TryGetDouble(out var number) && double.IsFinite(number)) &&
        RectIsValid(region);

    internal static bool RectIsValid(JsonElement rect)
    {
        double Get(string key) => rect.GetProperty(key).GetDouble();
        var (x, y, width, height) = (Get("x"), Get("y"), Get("width"), Get("height"));
        return x >= 0 && y >= 0 && width >= 0.01 && height >= 0.01 && x + width <= 1 + 1e-9 && y + height <= 1 + 1e-9;
    }

    private static void Rect(JsonElement value, bool sample)
    {
        Object(value, sample ? ["t", "x", "y", "width", "height"] : ["x", "y", "width", "height"]);
        foreach (var property in value.EnumerateObject()) Number(property.Value);
    }

    private static void Object(JsonElement value, IEnumerable<string> keys)
    {
        Require(value.ValueKind == JsonValueKind.Object);
        Require(value.EnumerateObject().Select(property => property.Name).ToHashSet(StringComparer.Ordinal).SetEquals(keys));
    }

    private static void Number(JsonElement value) =>
        Require(value.ValueKind == JsonValueKind.Number && value.TryGetDouble(out var number) && double.IsFinite(number));

    private static void Require([DoesNotReturnIf(false)] bool condition)
    {
        if (!condition) throw new VoxClipException(VoxClipErrorCode.ProjectUnreadable, "Invalid clip effects.");
    }
}
