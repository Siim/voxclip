using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using VoxClip.Core.Domain.Scenes;

namespace VoxClip.Core.Services.Project;

/// <summary>The one switch for the chat's scene and music tools (scene plan package 5), off in every build. Windows lists none
/// of the tools; while the switch is on, a call to one is checked as on the Mac and hears that graphics need the Mac app.
/// While it is off, every call to these names is an unknown tool, as before. A chat session reads it once, when it is made.</summary>
public static class AgentScenes
{
    /// <summary>Whether the scene and music tools answer.</summary>
    public static bool Enabled => Override.Value ?? false;

    /// <summary>Only tests turn the switch on.</summary>
    internal static readonly AsyncLocal<bool?> Override = new();
}

/// <summary>The scene and music tools' argument rules, the same as the Mac's SceneToolArguments
/// (shared/fixtures/agent-chat/scene-tool-cases.json).</summary>
public static class SceneToolArguments
{
    /// <summary>The tools' names, as the Mac lists them.</summary>
    public static IReadOnlyList<string> Names { get; } = ["scene_guide", "write_scene", "edit_scene", "read_scene", "music_facts", "place_music_moment"];

    /// <summary>What a well-formed call hears on Windows.</summary>
    public const string NeedsMacText = "This step needs VoxClip for Mac: graphics written as a page, and music placed on a word, aren't available on Windows.";

    /// <summary>The JSON keys, each written once.</summary>
    private enum Key
    {
        clipId, title, files, pictures, fonts, layers, captions, beats, data, replace, set, file, offset, trackId, wordId,
        trackSeconds, cuts, name, text, id, family, weight, find, with, shape, pointer, value, firstWordId, lastWordId,
        startOffset, endOffset, start, end
    }

    private static readonly string[] Shapes = ["9:16", "16:9", "4:5", "1:1"];
    private static readonly string[] Layers = ["under", "behind", "front"];
    private static readonly HashSet<string> TextExtensions = new(["html", "css", "js", "svg", "json", "txt"], StringComparer.Ordinal);
    private static readonly HashSet<string> FontExtensions = new(["ttf", "otf", "woff", "woff2"], StringComparer.Ordinal);
    private const int MaximumFileBytes = 409_600;
    private const int MaximumCallSize = 1_048_576;
    private const string FileNameRule = "use letters, digits, . _ - and / between parts; no part may be empty or start with a dot, at most 8 parts.";
    private const string TextOnly = "text files only: .html .css .js .svg .json .txt.";
    private const string Id = @"\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z";

    /// <summary>Throws the refusal the Mac gives when <paramref name="arguments"/> break a rule of <paramref name="tool"/>.</summary>
    public static void Check(string tool, JsonElement arguments)
    {
        var size = 0;
        switch (tool)
        {
            case "scene_guide":
                Object(arguments);
                break;
            case "write_scene":
            {
                Object(arguments, Key.clipId, Key.title, Key.files, Key.pictures, Key.fonts, Key.layers, Key.captions, Key.beats, Key.data);
                Clip(arguments);
                if (Field(arguments, Key.title) is { } title) Line(title, "title");
                var names = new FolderNames();
                var files = List(Field(arguments, Key.files), 1, 64, "files", "one to 64 files, index.html among them.");
                for (var index = 0; index < files.Length; index++)
                {
                    var at = $"files/{index}";
                    Entry(files[index], at, "a name and its text.", Key.name, Key.text);
                    if (Field(files[index], Key.name) is not { ValueKind: JsonValueKind.String } name ||
                        Field(files[index], Key.text) is not { ValueKind: JsonValueKind.String } text)
                        throw Fail(at, "a name and its text.");
                    FileName(name.GetString()!, $"{at}/name", TextExtensions, TextOnly);
                    if (name.GetString()!.ToLowerInvariant() == "scene.json") throw Fail($"{at}/name", "scene.json comes from data.");
                    names.Add(name.GetString()!, $"{at}/name");
                    var bytes = Encoding.UTF8.GetByteCount(text.GetString()!);
                    if (bytes > MaximumFileBytes) throw Fail($"{at}/text", "over 400 KB.");
                    size += bytes;
                }
                if (!files.Any(file => Field(file, Key.name) is { ValueKind: JsonValueKind.String } name && name.GetString() == "index.html"))
                    throw Fail("files", "index.html is missing.");
                Pictures(Field(arguments, Key.pictures), names);
                if (Field(arguments, Key.fonts) is { } fonts)
                {
                    var list = List(fonts, 0, 8, "fonts", "at most 8, each a family, a weight and a name.");
                    for (var index = 0; index < list.Length; index++)
                    {
                        var at = $"fonts/{index}";
                        Entry(list[index], at, "a family, a weight and a name.", Key.family, Key.weight, Key.name);
                        if (Field(list[index], Key.family) is not { ValueKind: JsonValueKind.String } family ||
                            !Regex.IsMatch(family.GetString()!, @"\A[A-Za-z0-9][A-Za-z0-9 ]{0,99}\z"))
                            throw Fail($"{at}/family", "a bundled family, as propose_timeline lists them.");
                        if (Field(list[index], Key.weight) is not { ValueKind: JsonValueKind.Number } weight ||
                            weight.GetDouble() is var number && (Math.Round(number) != number || number < 100 || number > 1000))
                            throw Fail($"{at}/weight", "a whole number from 100 to 1000.");
                        if (Field(list[index], Key.name) is not { ValueKind: JsonValueKind.String } name) throw Fail($"{at}/name", FileNameRule);
                        FileName(name.GetString()!, $"{at}/name", FontExtensions, ".ttf, .otf, .woff or .woff2, as the bundled file.");
                        names.Add(name.GetString()!, $"{at}/name");
                    }
                }
                var layers = List(Field(arguments, Key.layers), 1, 3, "layers", "some of under, behind, front, in that order.")
                    .Select(layer => layer.ValueKind == JsonValueKind.String ? Array.IndexOf(Layers, layer.GetString()) : -1).ToArray();
                if (layers.Any(place => place < 0) || layers.Zip(layers.Skip(1)).Any(pair => pair.First >= pair.Second))
                    throw Fail("layers", "some of under, behind, front, in that order.");
                Captions(Field(arguments, Key.captions));
                var ids = Beats(Field(arguments, Key.beats));
                if (Field(arguments, Key.data) is not { ValueKind: JsonValueKind.Object } data || !data.EnumerateObject().Any() ||
                    data.EnumerateObject().Any(shape => !Shapes.Contains(shape.Name)))
                    throw Fail("data", "scene.json for some of 9:16, 16:9, 4:5 and 1:1.");
                foreach (var shape in Shapes)
                    if (data.TryGetProperty(shape, out var variant)) size += Variant(variant, $"data/{shape}", ids);
                break;
            }
            case "edit_scene":
            {
                Object(arguments, Key.clipId, Key.replace, Key.set, Key.beats, Key.pictures, Key.captions);
                Clip(arguments);
                if (arguments.EnumerateObject().Count() < 2) throw new HarnessException("Say what to change: replace, set, beats, pictures or captions.");
                if (Field(arguments, Key.replace) is { } replace)
                {
                    var list = List(replace, 1, 32, "replace", "one to 32 replacements.");
                    for (var index = 0; index < list.Length; index++)
                    {
                        var at = $"replace/{index}";
                        Entry(list[index], at, "a file, the text to find and the text to put in its place.", Key.file, Key.find, Key.with);
                        if (Field(list[index], Key.file) is not { ValueKind: JsonValueKind.String } file ||
                            Field(list[index], Key.find) is not { ValueKind: JsonValueKind.String } find ||
                            Field(list[index], Key.with) is not { ValueKind: JsonValueKind.String } with)
                            throw Fail(at, "a file, the text to find and the text to put in its place.");
                        FileName(file.GetString()!, $"{at}/file", TextExtensions, TextOnly);
                        if (file.GetString()!.ToLowerInvariant() == "scene.json") throw Fail($"{at}/file", "scene.json comes from data; change it with set.");
                        if (find.GetString()!.Length == 0) throw Fail($"{at}/find", "the exact text to change, found once in the file.");
                        var findBytes = Encoding.UTF8.GetByteCount(find.GetString()!);
                        var withBytes = Encoding.UTF8.GetByteCount(with.GetString()!);
                        if (findBytes > MaximumFileBytes) throw Fail($"{at}/find", "over 400 KB.");
                        if (withBytes > MaximumFileBytes) throw Fail($"{at}/with", "over 400 KB.");
                        size += findBytes + withBytes;
                    }
                }
                if (Field(arguments, Key.set) is { } set)
                {
                    var list = List(set, 1, 64, "set", "one to 64 values.");
                    for (var index = 0; index < list.Length; index++)
                    {
                        var at = $"set/{index}";
                        var item = list[index];
                        if (item.ValueKind != JsonValueKind.Object ||
                            !item.EnumerateObject().Select(field => field.Name).Order(StringComparer.Ordinal)
                                .SequenceEqual(new[] { $"{Key.pointer}", $"{Key.shape}", $"{Key.value}" }))
                            throw Fail(at, "a shape, a pointer and a value.");
                        if (Field(item, Key.shape) is not { ValueKind: JsonValueKind.String } shape || !Shapes.Contains(shape.GetString()))
                            throw Fail($"{at}/shape", "9:16, 16:9, 4:5 or 1:1.");
                        if (Field(item, Key.pointer) is not { ValueKind: JsonValueKind.String } pointer || Pointer(pointer.GetString()!) is not { } parts)
                            throw Fail($"{at}/pointer", "a JSON pointer into the data, such as /beats/0/text.");
                        if (parts.Count == 3 && parts[0] == $"{Key.beats}" && (parts[2] == $"{Key.start}" || parts[2] == $"{Key.end}"))
                            throw Fail($"{at}/pointer", "VoxClip writes start and end from the words; change the beat's words or offsets.");
                        size += ProjectScenes.Weight(item.GetProperty($"{Key.value}"));
                    }
                }
                if (Field(arguments, Key.beats) is { } beats) Beats(beats);
                Pictures(Field(arguments, Key.pictures), new FolderNames());
                if (Field(arguments, Key.captions) is { } captions) Captions(captions);
                break;
            }
            case "read_scene":
            {
                Object(arguments, Key.clipId, Key.file, Key.offset);
                Clip(arguments);
                var file = Field(arguments, Key.file);
                if (file is { } name)
                {
                    if (name.ValueKind != JsonValueKind.String) throw Fail("file", FileNameRule);
                    FileName(name.GetString()!, "file", null, FileNameRule);
                }
                if (Field(arguments, Key.offset) is { } offset)
                {
                    if (file is null) throw Fail("offset", "only with file.");
                    if (offset.ValueKind != JsonValueKind.Number || offset.GetDouble() is var bytes && (Math.Round(bytes) != bytes || bytes < 0 || bytes >= 1e15))
                        throw Fail("offset", "a whole number from 0.");
                }
                break;
            }
            case "music_facts":
                Object(arguments, Key.clipId, Key.trackId);
                Clip(arguments);
                Track(arguments);
                break;
            case "place_music_moment":
            {
                Object(arguments, Key.clipId, Key.wordId, Key.trackSeconds, Key.trackId, Key.cuts);
                Clip(arguments);
                Word(Field(arguments, Key.wordId), "wordId");
                if (Field(arguments, Key.trackSeconds) is not { ValueKind: JsonValueKind.Number } seconds ||
                    seconds.GetDouble() is var value && (!double.IsFinite(value) || value < 0))
                    throw Fail("trackSeconds", "seconds into the track, 0 or more.");
                Track(arguments);
                if (Field(arguments, Key.cuts) is { } cuts && !(cuts.ValueKind == JsonValueKind.String && cuts.GetString() is "bars" or "quietSpots"))
                    throw Fail("cuts", "bars or quietSpots.");
                break;
            }
            default:
                throw new HarnessException($"Unknown tool: {tool}");
        }
        if (size > MaximumCallSize) throw new HarnessException("The call is over 1 MB: send the page in smaller steps.");
    }

    /// <summary>The parts of an RFC 6901 pointer below the root, or null when it isn't one.</summary>
    internal static IReadOnlyList<string>? Pointer(string text)
    {
        if (!text.StartsWith('/') || Encoding.UTF8.GetByteCount(text) > 512) return null;
        var parts = new List<string>();
        foreach (var raw in text[1..].Split('/'))
        {
            var part = new StringBuilder();
            for (var index = 0; index < raw.Length; index++)
            {
                if (raw[index] != '~') { part.Append(raw[index]); continue; }
                if (index + 1 >= raw.Length || raw[index + 1] is not ('0' or '1')) return null;
                part.Append(raw[++index] == '0' ? '~' : '/');
            }
            parts.Add(part.ToString());
        }
        return parts;
    }

    private static HarnessException Fail(string path, string reason) => new($"{path}: {reason}");

    private static JsonElement? Field(JsonElement value, Key key) =>
        value.ValueKind == JsonValueKind.Object && value.TryGetProperty($"{key}", out var field) ? field : null;

    private static void Object(JsonElement arguments, params Key[] keys) => HarnessTimeline.RequireObject(arguments, [.. keys.Select(key => $"{key}")]);

    /// <summary>An object with only <paramref name="keys"/>, none of them null; the required ones are checked by the caller.</summary>
    private static void Entry(JsonElement value, string path, string reason, params Key[] keys)
    {
        var allowed = keys.Select(key => $"{key}").ToHashSet(StringComparer.Ordinal);
        if (value.ValueKind != JsonValueKind.Object || value.EnumerateObject().Any(field => !allowed.Contains(field.Name) || field.Value.ValueKind == JsonValueKind.Null))
            throw Fail(path, reason);
    }

    private static JsonElement[] List(JsonElement? value, int minimum, int maximum, string path, string reason)
    {
        if (value is not { ValueKind: JsonValueKind.Array } list || list.GetArrayLength() < minimum || list.GetArrayLength() > maximum) throw Fail(path, reason);
        return [.. list.EnumerateArray()];
    }

    private static void Clip(JsonElement arguments)
    {
        if (Field(arguments, Key.clipId) is not { ValueKind: JsonValueKind.String } clip || !Regex.IsMatch(clip.GetString()!, Id))
            throw Fail("clipId", "name the clip by its id from read_clips.");
    }

    private static void Track(JsonElement arguments)
    {
        if (Field(arguments, Key.trackId) is { } track && !(track.ValueKind == JsonValueKind.String && Regex.IsMatch(track.GetString()!, Id)))
            throw Fail("trackId", "a track id from find_music, or none for the clip's own music.");
    }

    private static void Word(JsonElement? value, string path)
    {
        if (value is not { ValueKind: JsonValueKind.String } word || word.GetString() is not { Length: > 0 } text || text.EnumerateRunes().Count() > 128)
            throw Fail(path, "a word id from read_transcript.");
    }

    private static void Line(JsonElement value, string path)
    {
        try { HarnessChatTools.Text(value, ProjectScenes.MaximumTitle); }
        catch (HarnessException) { throw Fail(path, "one line of at most 200 characters."); }
    }

    private static void Captions(JsonElement? value)
    {
        if (value is not { ValueKind: JsonValueKind.String } text || text.GetString() is not ("shown" or "hidden")) throw Fail($"{Key.captions}", "shown or hidden.");
    }

    /// <summary>A file name in the folder: ASCII letters, digits, <c>.</c>, <c>_</c>, <c>-</c>, parts split by <c>/</c>, none
    /// empty or starting with a dot, at most 8 parts, and the last part's extension in <paramref name="extensions"/> (any when
    /// null).</summary>
    private static void FileName(string name, string path, HashSet<string>? extensions, string wrongType)
    {
        var parts = name.Split('/');
        if (Encoding.UTF8.GetByteCount(name) > 255 || !Regex.IsMatch(name, @"\A[A-Za-z0-9._/-]+\z") || parts.Length > 8 ||
            parts.Any(part => part.Length == 0 || part.StartsWith('.')))
            throw Fail(path, FileNameRule);
        if (extensions is null) return;
        var last = parts[^1];
        var dot = last.LastIndexOf('.');
        if (dot < 0 || !extensions.Contains(last[(dot + 1)..])) throw Fail(path, wrongType);
    }

    private static void Pictures(JsonElement? value, FolderNames names)
    {
        if (value is not { } pictures) return;
        var list = List(pictures, 0, 32, "pictures", "at most 32, each an id and a name.");
        for (var index = 0; index < list.Length; index++)
        {
            var at = $"pictures/{index}";
            Entry(list[index], at, "an id and a name.", Key.id, Key.name);
            if (Field(list[index], Key.id) is not { ValueKind: JsonValueKind.String } picture || !Regex.IsMatch(picture.GetString()!, Id))
                throw Fail($"{at}/id", "a picture id from read_scene.");
            if (Field(list[index], Key.name) is not { ValueKind: JsonValueKind.String } name) throw Fail($"{at}/name", FileNameRule);
            FileName(name.GetString()!, $"{at}/name", ["png"], "name pictures .png; VoxClip copies each as a PNG.");
            names.Add(name.GetString()!, $"{at}/name");
        }
    }

    /// <summary>The beats' ids, in order.</summary>
    private static List<string> Beats(JsonElement? value)
    {
        var ids = new List<string>();
        var list = List(value, 1, ProjectScenes.MaximumBeats, "beats", "one to 64.");
        for (var index = 0; index < list.Length; index++)
        {
            var at = $"beats/{index}";
            const string reason = "an id, a name, firstWordId, lastWordId and offsets.";
            Entry(list[index], at, reason, Key.id, Key.name, Key.firstWordId, Key.lastWordId, Key.startOffset, Key.endOffset);
            if (new[] { Key.id, Key.name, Key.firstWordId, Key.lastWordId }.Any(key => Field(list[index], key) is null)) throw Fail(at, reason);
            if (Field(list[index], Key.id) is not { ValueKind: JsonValueKind.String } id || !Regex.IsMatch(id.GetString()!, @"\A[A-Za-z0-9][A-Za-z0-9._:-]{0,63}\z"))
                throw Fail($"{at}/id", "letters, digits and . _ : - only, at most 64, starting with a letter or digit.");
            if (ids.Contains(id.GetString()!)) throw Fail($"{at}/id", "another beat has this id.");
            ids.Add(id.GetString()!);
            Line(Field(list[index], Key.name)!.Value, $"{at}/name");
            Word(Field(list[index], Key.firstWordId), $"{at}/firstWordId");
            Word(Field(list[index], Key.lastWordId), $"{at}/lastWordId");
            foreach (var key in new[] { Key.startOffset, Key.endOffset })
                if (Field(list[index], key) is { } offset &&
                    (offset.ValueKind != JsonValueKind.Number || offset.GetDouble() is var seconds && (!double.IsFinite(seconds) || Math.Abs(seconds) > ProjectScenes.MaximumOffset)))
                    throw Fail($"{at}/{key}", "seconds from -10 to 10.");
        }
        return ids;
    }

    /// <summary>One shape's data: an object of at most 256 KB whose beats are the scene's beats, once each, without times.
    /// Its weight.</summary>
    private static int Variant(JsonElement value, string path, List<string> ids)
    {
        if (value.ValueKind != JsonValueKind.Object) throw Fail(path, "an object, as scene.json.");
        var weight = ProjectScenes.Weight(value);
        if (weight > ProjectScenes.MaximumVariantWeight) throw Fail(path, "over 256 KB a shape.");
        const string every = "every beat once, by the ids in beats.";
        if (Field(value, Key.beats) is not { ValueKind: JsonValueKind.Array } entries) throw Fail($"{path}/beats", every);
        var seen = new List<string>();
        var index = 0;
        foreach (var entry in entries.EnumerateArray())
        {
            if (entry.ValueKind != JsonValueKind.Object || Field(entry, Key.id) is not { ValueKind: JsonValueKind.String } id) throw Fail($"{path}/beats", every);
            if (Field(entry, Key.start) is not null || Field(entry, Key.end) is not null)
                throw Fail($"{path}/beats/{index}", "leave out start and end; VoxClip writes them from the words.");
            seen.Add(id.GetString()!);
            index++;
        }
        if (seen.Count != ids.Count || !seen.ToHashSet(StringComparer.Ordinal).SetEquals(ids)) throw Fail($"{path}/beats", every);
        return weight;
    }

    /// <summary>The names in one folder, compared without case as the Mac's disks do: no two files, and no file where another
    /// file's folder is.</summary>
    private sealed class FolderNames
    {
        private readonly HashSet<string> files = new(StringComparer.Ordinal);
        private readonly HashSet<string> folders = new(StringComparer.Ordinal);

        internal void Add(string name, string path)
        {
            var lower = name.ToLowerInvariant();
            var parts = lower.Split('/');
            var prefixes = Enumerable.Range(1, Math.Max(0, parts.Length - 1)).Select(count => string.Join('/', parts.Take(count))).ToArray();
            if (files.Contains(lower) || folders.Contains(lower) || prefixes.Any(files.Contains)) throw Fail(path, "another file has this name.");
            files.Add(lower);
            folders.UnionWith(prefixes);
        }
    }
}
