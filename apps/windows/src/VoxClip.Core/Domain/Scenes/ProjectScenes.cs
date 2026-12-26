using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Domain.Scenes;

/// <summary>The schema-v11 <c>scenes</c> field (editing §10.12, doc/spec/scenes.md): graphics a clip owns, a page drawn under,
/// behind and in front of the person. Only the Mac app draws them yet: Windows opens, validates and saves each scene
/// unchanged as its JSON, plays and exports the clip without it, and says so before an export (<see cref="MacOnlyMessage"/>).
/// The rules match the Mac Core's ProjectScenes and the shared vectors in shared/fixtures/scenes/v11-cases.json.</summary>
public static class ProjectScenes
{
    /// <summary>What Windows says before exporting a clip that has a scene.</summary>
    public const string MacOnlyMessage = "This clip has graphics that only the Mac app can draw yet";
    /// <summary>A variant's <see cref="Weight"/> may be at most this: about 256 KB of compact JSON.</summary>
    public const int MaximumVariantWeight = 262_144;
    /// <summary>At most this many beats per scene.</summary>
    public const int MaximumBeats = 64;
    /// <summary>A beat's start and end offsets lie within ± this many seconds.</summary>
    public const double MaximumOffset = 10;
    /// <summary>Titles and names have at most this many Unicode scalars.</summary>
    public const int MaximumTitle = 200;
    private const string Identifier = "[A-Za-z0-9][A-Za-z0-9._:-]{0,63}";
    private static readonly string[] Shapes = ["16:9", "9:16", "1:1", "4:5"];
    private static readonly string[] Layers = ["under", "behind", "front"];

    /// <summary>The keys of a scene in the file, in its order: its wire names are these names in camel case
    /// (<see cref="Wire"/>), as the Mac Core's ProjectScene.CodingKeys.</summary>
    private enum SceneKey { Id, ClipId, Title, Enabled, Asset, Layers, Captions, Beats, Variants }

    private static string Wire(SceneKey key) => JsonNamingPolicy.CamelCase.ConvertName(key.ToString());

    /// <summary>A variant's size measured the same way on every platform: a string is its UTF-8 bytes plus 2, a number 8, true
    /// and null 4, false 5; an array or object 2 plus its items, one comma between items, and for an object each key (as a
    /// string) and one colon.</summary>
    public static int Weight(JsonElement value) => value.ValueKind switch
    {
        JsonValueKind.String => Encoding.UTF8.GetByteCount(value.GetString()!) + 2,
        JsonValueKind.Number => 8,
        JsonValueKind.True or JsonValueKind.Null => 4,
        JsonValueKind.False => 5,
        JsonValueKind.Array => 2 + value.EnumerateArray().Sum(Weight) + Math.Max(0, value.GetArrayLength() - 1),
        JsonValueKind.Object => 2 + value.EnumerateObject().Sum(field => Encoding.UTF8.GetByteCount(field.Name) + 3 + Weight(field.Value))
            + Math.Max(0, value.EnumerateObject().Count() - 1),
        _ => throw Problem("scenes", "invalid value")
    };

    /// <summary>The largest whole number a variant's data may hold: the integers a double keeps exactly, the same for both
    /// readers. 2^53 itself is refused, because a reader that parses numbers as doubles reads 2^53 + 1 as 2^53.</summary>
    public const double MaximumWholeNumber = 9_007_199_254_740_991d;
    /// <summary>How deep a variant's data may nest: the variant itself is level 1, each object or array inside it one more.</summary>
    public const int MaximumDepth = 32;

    /// <summary>Why both readers might not keep <paramref name="value"/> exactly, in words, or null: a number that is not
    /// finite, a whole number beyond ±<see cref="MaximumWholeNumber"/>, or nesting deeper than <see cref="MaximumDepth"/>.</summary>
    public static string? DataProblem(JsonElement value, int depth = 1) => value.ValueKind switch
    {
        JsonValueKind.Number => !value.TryGetDouble(out var number) || !double.IsFinite(number) ? "expected a finite number"
            : Math.Round(number) == number && Math.Abs(number) > MaximumWholeNumber ? "a whole number beyond ±9007199254740991" : null,
        JsonValueKind.Array => depth > MaximumDepth ? "nested deeper than 32 levels"
            : value.EnumerateArray().Select(item => DataProblem(item, depth + 1)).FirstOrDefault(problem => problem is not null),
        JsonValueKind.Object => depth > MaximumDepth ? "nested deeper than 32 levels"
            : value.EnumerateObject().OrderBy(field => field.Name, StringComparer.Ordinal)
                .Select(field => DataProblem(field.Value, depth + 1)).FirstOrDefault(problem => problem is not null),
        _ => null,
    };

    /// <summary>The wire shape before decoding: exact keys and JSON types, the limits, and one scene per clip.</summary>
    internal static void ValidateWire(JsonElement value)
    {
        Require(value.ValueKind == JsonValueKind.Array, "scenes", "expected array");
        var ids = new HashSet<string>(StringComparer.Ordinal);
        var clips = new HashSet<string>(StringComparer.Ordinal);
        var index = 0;
        foreach (var scene in value.EnumerateArray())
        {
            var path = $"scenes/{index++}";
            Keys(scene, path, [.. Enum.GetValues<SceneKey>().Select(Wire)]);
            Require(ids.Add(Text(scene.GetProperty("id"), path + "/id", Identifier)), path, "duplicate scene id");
            Require(clips.Add(Text(scene.GetProperty("clipId"), path + "/clipId", Identifier)), path, "a second scene for one clip");
            Text(scene.GetProperty("title"), path + "/title");
            Require(scene.GetProperty("enabled").ValueKind is JsonValueKind.True or JsonValueKind.False, path + "/enabled", "expected boolean");
            Text(scene.GetProperty("asset"), path + "/asset", "[0-9a-f]{64}");
            var layers = scene.GetProperty("layers");
            Require(layers.ValueKind == JsonValueKind.Array, path + "/layers", "expected array");
            var order = layers.EnumerateArray().Select(layer => layer.ValueKind == JsonValueKind.String ? Array.IndexOf(Layers, layer.GetString()) : -1).ToArray();
            Require(order.All(position => position >= 0), path + "/layers", "invalid value");
            Require(order.Length > 0 && order.Zip(order.Skip(1)).All(pair => pair.First < pair.Second), path + "/layers",
                "layers must be some of under, behind, front, in that order");
            var captionsKey = Wire(SceneKey.Captions);
            var captions = scene.GetProperty(captionsKey);
            Require(captions.ValueKind == JsonValueKind.String && captions.GetString() is "shown" or "hidden", path + "/" + captionsKey, "invalid value");
            var beats = scene.GetProperty("beats");
            Require(beats.ValueKind == JsonValueKind.Array, path + "/beats", "expected array");
            Require(beats.GetArrayLength() <= MaximumBeats, path + "/beats", "too many beats");
            var beatIds = new HashSet<string>(StringComparer.Ordinal);
            var b = 0;
            foreach (var beat in beats.EnumerateArray())
            {
                var at = $"{path}/beats/{b++}";
                Keys(beat, at, ["id", "name", "firstWordId", "lastWordId", "startOffset", "endOffset"]);
                Require(beatIds.Add(Text(beat.GetProperty("id"), at + "/id", Identifier)), at, "duplicate beat id");
                Text(beat.GetProperty("name"), at + "/name");
                Text(beat.GetProperty("firstWordId"), at + "/firstWordId", maximum: 128);
                Text(beat.GetProperty("lastWordId"), at + "/lastWordId", maximum: 128);
                foreach (var key in new[] { "startOffset", "endOffset" })
                {
                    var seconds = beat.GetProperty(key);
                    Require(seconds.ValueKind == JsonValueKind.Number && double.IsFinite(seconds.GetDouble()) && Math.Abs(seconds.GetDouble()) <= MaximumOffset,
                        $"{at}/{key}", "expected a number from -10 to 10");
                }
            }
            var variants = scene.GetProperty("variants");
            Require(variants.ValueKind == JsonValueKind.Object, path + "/variants", "expected object");
            Require(variants.EnumerateObject().Any(), path + "/variants", "expected at least one variant");
            foreach (var variant in variants.EnumerateObject())
            {
                Require(Shapes.Contains(variant.Name, StringComparer.Ordinal), path + "/variants", "unknown shape");
                Require(variant.Value.ValueKind == JsonValueKind.Object, $"{path}/variants/{variant.Name}", "expected object");
                Require(Weight(variant.Value) <= MaximumVariantWeight, $"{path}/variants/{variant.Name}", "variant over 256 KB");
                if (DataProblem(variant.Value) is { } problem) throw Problem($"{path}/variants/{variant.Name}", problem);
            }
        }
    }

    /// <summary>Rules that need the rest of the project: every scene's clip exists. The version is checked on the wire only.</summary>
    public static void Validate(Project project)
    {
        if (project.Scenes.Count == 0) return;
        var clips = project.Edits.Clips.Select(clip => clip.Id).ToHashSet(StringComparer.Ordinal);
        var index = 0;
        foreach (var scene in project.Scenes)
        {
            Require(scene.ValueKind == JsonValueKind.Object && scene.TryGetProperty("clipId", out var clip) && clip.ValueKind == JsonValueKind.String &&
                clips.Contains(clip.GetString()!), $"scenes/{index}/clipId", "no such clip");
            index++;
        }
    }

    /// <summary>The scene of <paramref name="clipId"/>, if any.</summary>
    public static JsonElement? SceneOf(Project project, string? clipId)
    {
        if (clipId is null) return null;
        foreach (var scene in project.Scenes)
            if (scene.GetProperty("clipId").GetString() == clipId) return scene;
        return null;
    }

    /// <summary>What to say before exporting <paramref name="clipId"/>: <see cref="MacOnlyMessage"/> when the clip has a scene that
    /// is switched on, otherwise null. The export goes on without the scene.</summary>
    public static string? MacOnlyNotice(Project project, string? clipId) =>
        SceneOf(project, clipId) is { } scene && scene.GetProperty("enabled").ValueKind == JsonValueKind.True ? MacOnlyMessage : null;

    /// <summary>What to say before exporting <paramref name="clipIds"/> (null: the full video, which has no scene): the clip's
    /// <see cref="MacOnlyMessage"/> for one clip with a scene, a plural line when several targets include one, otherwise null.</summary>
    public static string? MacOnlyNoticeForTargets(Project project, IReadOnlyList<string?> clipIds)
    {
        var withScene = clipIds.Count(id => MacOnlyNotice(project, id) is not null);
        return withScene == 0 ? null : clipIds.Count == 1 ? MacOnlyMessage : "Some of these clips have graphics that only the Mac app can draw yet";
    }

    /// <summary>What Windows says before exporting <paramref name="clipIds"/>, each line a sentence: the graphics' line and the
    /// sounds' line (<see cref="ClipEffects.MacOnlySoundsNoticeForTargets"/>), for what only the Mac app makes yet. The export
    /// window shows them and the command line writes them on stderr.</summary>
    public static IReadOnlyList<string> MacOnlyNotes(Project project, IReadOnlyList<string?> clipIds) =>
        new[] { MacOnlyNoticeForTargets(project, clipIds), ClipEffects.MacOnlySoundsNoticeForTargets(project, clipIds) }
            .OfType<string>().Select(note => note + ".").ToArray();

    /// <summary>The scenes of the clips in <paramref name="clipIds"/>: a clip's scene goes with the clip (editing §10.12). The
    /// same list when every scene's clip is there, so an edit that keeps the clips keeps the list.</summary>
    public static IReadOnlyList<JsonElement> Pruned(IReadOnlyList<JsonElement> scenes, IReadOnlySet<string> clipIds)
    {
        bool Kept(JsonElement scene) => clipIds.Contains(scene.GetProperty("clipId").GetString()!);
        return scenes.All(Kept) ? scenes : scenes.Where(Kept).ToArray();
    }

    private static void Keys(JsonElement value, string path, string[] keys)
    {
        Require(value.ValueKind == JsonValueKind.Object, path, "expected object");
        foreach (var key in keys) Require(value.TryGetProperty(key, out _), $"{path}/{key}", "missing required field");
        Require(value.EnumerateObject().All(field => keys.Contains(field.Name, StringComparer.Ordinal)), path, "unknown field");
    }

    private static string Text(JsonElement value, string path, string? pattern = null, int maximum = MaximumTitle)
    {
        Require(value.ValueKind == JsonValueKind.String, path, "expected text");
        var text = value.GetString()!;
        var scalars = text.EnumerateRunes().Count();
        Require(scalars >= 1 && scalars <= maximum, path, "expected text");
        if (pattern is not null)
            Require(Regex.IsMatch(text, "\\A(?:" + pattern + ")\\z", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1)), path, "invalid value");
        return text;
    }

    private static VoxClipException Problem(string path, string reason) => new(VoxClipErrorCode.ProjectUnreadable, $"{path}: {reason}");
    private static void Require(bool condition, string path, string reason) { if (!condition) throw Problem(path, reason); }
}
