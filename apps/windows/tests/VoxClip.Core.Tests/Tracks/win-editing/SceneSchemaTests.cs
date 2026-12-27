using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Scenes;
using VoxClip.Core.Domain.Shared;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

/// <summary>Schema v11 (ADR-R64, editing §10.12): scenes and generated sounds, replayed from shared/fixtures/scenes/v11-cases.json
/// as the Mac Core does. Windows keeps both unchanged, draws and plays neither, and says so before an export.</summary>
public sealed class SceneSchemaTests
{
    private static readonly string Folder = Path.Combine(FixtureLoader.SharedRoot, "fixtures");
    private static JsonNode Vectors() => JsonNode.Parse(File.ReadAllText(Path.Combine(Folder, "scenes", "v11-cases.json")))!;
    private static string Golden() => File.ReadAllText(Path.Combine(Folder, "scenes", "v11-project.voxclip"));

    /// <summary>Sets (or with null removes) the value at a JSON pointer; setting at an array's length appends.</summary>
    private static void Edit(JsonNode document, string pointer, JsonNode? value)
    {
        var keys = pointer.Split('/')[1..];
        var parent = keys[..^1].Aggregate(document, (node, key) => node is JsonArray array ? array[int.Parse(key, CultureInfo.InvariantCulture)]! : node[key]!);
        if (parent is JsonArray items)
        {
            var index = int.Parse(keys[^1], CultureInfo.InvariantCulture);
            if (value is null) items.RemoveAt(index);
            else if (index == items.Count) items.Add(value);
            else items[index] = value;
        }
        else if (value is null) parent.AsObject().Remove(keys[^1]);
        else parent[keys[^1]] = value;
    }

    [Fact]
    public void ScenesAndGeneratedSoundsNeedV11()
    {
        var vectors = Vectors();
        int version = vectors["version"]!.GetValue<int>(), previous = vectors["previous"]!.GetValue<int>();
        foreach (var vector in vectors["cases"]!.AsArray())
        {
            var name = vector!["name"]!.GetValue<string>();
            var keep = vector["keep"]!.AsArray().Select(item => item!.GetValue<string>()).ToHashSet(StringComparer.Ordinal);
            foreach (var schemaVersion in new[] { previous, version })
            {
                var document = JsonNode.Parse(Golden())!;
                document["schemaVersion"] = schemaVersion;
                foreach (var (field, pointer) in vectors["fields"]!.AsObject())
                    if (!keep.Contains(field)) Edit(document, pointer!.GetValue<string>(), null);
                var json = document.ToJsonString();
                if (vector["writes"]!.GetValue<int>() > schemaVersion)
                {
                    Assert.True(Record.Exception(() => ProjectSerialization.Deserialize(json)) is VoxClipException, $"{name} read at v{schemaVersion}");
                    continue;
                }
                var project = ProjectSerialization.Deserialize(json);
                var written = ProjectSerialization.Serialize(project);
                var reread = ProjectSerialization.Deserialize(written);
                Assert.True(vector["writes"]!.GetValue<int>() == reread.SchemaVersion, $"{name} written from v{schemaVersion}");
                // Nothing is lost: each scene and effect comes back as the same JSON.
                Assert.True(project.Scenes.Count == reread.Scenes.Count && project.Scenes.Zip(reread.Scenes).All(pair => JsonElement.DeepEquals(pair.First, pair.Second)), name);
                Assert.True(project.ClipEffects.Count == reread.ClipEffects.Count &&
                    project.ClipEffects.Zip(reread.ClipEffects).All(pair => JsonElement.DeepEquals(pair.First, pair.Second)), name);
                Assert.Equal(written, ProjectSerialization.Serialize(reread));
            }
        }
        Assert.Equal(VoxClipErrorCode.ProjectTooNew,
            Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(Golden(), previous)).Code);
    }

    /// <summary>The golden scene survives a Windows save field for field, compared with the file as a JSON tree.</summary>
    [Fact]
    public void WindowsSavesTheSceneWithoutLosingAnything()
    {
        var original = JsonNode.Parse(Golden())!;
        var saved = JsonNode.Parse(ProjectSerialization.Serialize(ProjectSerialization.Deserialize(Golden())))!;
        Assert.True(JsonNode.DeepEquals(original["scenes"], saved["scenes"]));
        Assert.True(JsonNode.DeepEquals(original["clipEffects"], saved["clipEffects"]));
        Assert.Equal(11, saved["schemaVersion"]!.GetValue<int>());
    }

    [Fact]
    public void MalformedScenesAndSoundsAreRefused()
    {
        var cases = Vectors()["malformed"]!["cases"]!.AsArray();
        Assert.True(cases.Count >= 30);
        foreach (var vector in cases)
        {
            var document = JsonNode.Parse(Golden())!;
            foreach (var pointer in vector!["remove"]!.AsArray().Select(item => item!.GetValue<string>())) Edit(document, pointer, null);
            foreach (var (pointer, value) in vector["set"]!.AsObject()) Edit(document, pointer, value!.DeepClone());
            Assert.True(Record.Exception(() => ProjectSerialization.Deserialize(document.ToJsonString())) is VoxClipException or JsonException,
                vector["name"]!.GetValue<string>());
        }
    }

    /// <summary>Both readers read each accepted edit (a tick in the shortest timeline item, package 6c).</summary>
    [Fact]
    public void AcceptedScenesAndSoundsAreRead()
    {
        var cases = Vectors()["accepted"]!["cases"]!.AsArray();
        Assert.NotEmpty(cases);
        foreach (var vector in cases)
        {
            var document = JsonNode.Parse(Golden())!;
            foreach (var pointer in vector!["remove"]!.AsArray().Select(item => item!.GetValue<string>())) Edit(document, pointer, null);
            foreach (var (pointer, value) in vector["set"]!.AsObject()) Edit(document, pointer, value!.DeepClone());
            var name = vector["name"]!.GetValue<string>();
            Project? read = null;
            var exception = Record.Exception(() => read = ProjectSerialization.Deserialize(document.ToJsonString()));
            Assert.True(exception is null, $"{name}: {exception?.Message}");
            // Saved and read again by Core (review of 6c): each sound's settings come back as they were written.
            var again = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(read!));
            Assert.Equal(Settings(read!), Settings(again));
            Assert.Equal(document["clipEffects"]!.AsArray().Select(effect => effect!["sound"]?["settings"]?.ToJsonString()), Settings(again));
        }
        static IEnumerable<string?> Settings(Project project) => project.ClipEffects.Select(effect =>
            effect.TryGetProperty("sound", out var sound) && sound.TryGetProperty("settings", out var settings)
                ? JsonNode.Parse(settings.GetRawText())!.ToJsonString() : null).ToArray();
    }

    /// <summary>An old project never fails to open over a title (review of 6c, finding 2): a bundled sound's title over 200
    /// Unicode scalars is shortened while reading, at a whole character, saved so and read back the same.</summary>
    [Fact]
    public void ALongLegacySoundTitleIsShortenedWhileReading()
    {
        var cases = Vectors()["legacyTitles"]!["cases"]!.AsArray();
        Assert.Equal(2, cases.Count);
        foreach (var vector in cases)
        {
            var name = vector!["name"]!.GetValue<string>();
            var title = vector["title"]!.GetValue<string>();
            var document = JsonNode.Parse(Golden())!;
            foreach (var pointer in vector["remove"]!.AsArray().Select(item => item!.GetValue<string>())) Edit(document, pointer, null);
            foreach (var (pointer, value) in vector["set"]!.AsObject()) Edit(document, pointer, value!.DeepClone());
            Project? read = null;
            var exception = Record.Exception(() => read = ProjectSerialization.Deserialize(document.ToJsonString()));
            Assert.True(exception is null, $"{name}: {exception?.Message}");
            Assert.Equal(10, read!.SchemaVersion);
            Assert.True(string.Equals(title, Title(read), StringComparison.Ordinal), name);
            var again = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(read));
            Assert.True(string.Equals(title, Title(again), StringComparison.Ordinal), name);
        }
        static string Title(Project project) => project.ClipEffects[0].GetProperty("sound").GetProperty("title").GetString()!;
    }

    [Fact]
    public void TheHeaviestVariantIsReadAndOneMoreCharacterIsNot()
    {
        var heaviest = Vectors()["heaviestVariant"]!;
        string Project(int length)
        {
            var document = JsonNode.Parse(Golden())!;
            Edit(document, heaviest["pointer"]!.GetValue<string>(),
                new JsonObject { [heaviest["key"]!.GetValue<string>()] = string.Concat(Enumerable.Repeat(heaviest["char"]!.GetValue<string>(), length)) });
            return document.ToJsonString();
        }
        var length = heaviest["length"]!.GetValue<int>();
        var read = ProjectSerialization.Deserialize(Project(length));
        var variant = read.Scenes[0].GetProperty("variants").GetProperty("1:1");
        Assert.Equal(ProjectScenes.MaximumVariantWeight, ProjectScenes.Weight(variant));
        Assert.Equal(heaviest["weight"]!.GetValue<int>(), ProjectScenes.Weight(variant));
        Assert.True(JsonElement.DeepEquals(read.Scenes[0], ProjectSerialization.Deserialize(ProjectSerialization.Serialize(read)).Scenes[0]));
        Assert.IsType<VoxClipException>(Record.Exception(() => ProjectSerialization.Deserialize(Project(length + 1))));
    }

    /// <summary>What both readers keep exactly: whole numbers within ±(2^53 − 1), fractions and 32 levels are read, saved and
    /// read back the same; a number no double holds is refused, and so is a save of 2^53.</summary>
    [Fact]
    public void TheKeptVariantComesBackTheSame()
    {
        var kept = Vectors()["keptVariant"]!;
        var document = JsonNode.Parse(Golden())!;
        Edit(document, kept["pointer"]!.GetValue<string>(), kept["value"]!.DeepClone());
        var read = ProjectSerialization.Deserialize(document.ToJsonString());
        var variant = read.Scenes[0].GetProperty("variants").GetProperty("1:1");
        Assert.True(JsonNode.DeepEquals(kept["value"], JsonNode.Parse(variant.GetRawText())));
        var reread = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(read));
        Assert.True(JsonElement.DeepEquals(variant, reread.Scenes[0].GetProperty("variants").GetProperty("1:1")));
        var tooBig = document.ToJsonString().Replace("9007199254740991", "1e400", StringComparison.Ordinal);
        Assert.True(Record.Exception(() => ProjectSerialization.Deserialize(tooBig)) is VoxClipException or JsonException);
        var scene = JsonNode.Parse(read.Scenes[0].GetRawText())!;
        scene["variants"]!["1:1"] = new JsonObject { ["ref"] = 9_007_199_254_740_992L };
        var edited = read with { Scenes = [JsonDocument.Parse(scene.ToJsonString()).RootElement.Clone()] };
        Assert.True(Record.Exception(() => ProjectSerialization.Serialize(edited)) is VoxClipException);
    }

    [Fact]
    public void WeightCountsLikeCompactJson()
    {
        using var document = JsonDocument.Parse("""{"a":[1,true,false,null],"é":"x"}""");
        Assert.Equal(2 + (1 + 3 + (2 + 8 + 4 + 5 + 4 + 3)) + 1 + (2 + 3 + 3), ProjectScenes.Weight(document.RootElement));
    }

    /// <summary>Removing a clip takes its scene in the same step, so the file stays valid.</summary>
    [Fact]
    public void RemovingAClipTakesItsScene()
    {
        var project = EditingEngine.ApplyEditing(ProjectSerialization.Deserialize(Golden()), new EditOperation.RemoveClip("clip-main"));
        Assert.Empty(project.Scenes);
        Assert.Empty(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(project)).Scenes);
    }

    /// <summary>A new transcript takes the scenes with the clips: their beats named the old words, and a scene without its
    /// clip would make the file unreadable.</summary>
    [Fact]
    public void ANewTranscriptTakesTheScenes()
    {
        var project = ProjectSerialization.Deserialize(Golden());
        var replaced = VoxClip.Core.Services.Project.ProjectStore.ReplaceTranscript(project, project.Transcript!);
        Assert.Empty(replaced.Edits.Clips);
        Assert.Empty(replaced.Scenes);
        Assert.Empty(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(replaced)).Scenes);
    }

    /// <summary>Before an export of a clip with a scene Windows says the graphics need the Mac; other clips say nothing.</summary>
    [Fact]
    public void AnExportOfASceneClipSaysOnlyTheMacDrawsIt()
    {
        var project = ProjectSerialization.Deserialize(Golden());
        Assert.Equal("This clip has graphics that only the Mac app can draw yet", ProjectScenes.MacOnlyNotice(project, "clip-main"));
        Assert.Null(ProjectScenes.MacOnlyNotice(project, "clip-two"));
        Assert.Null(ProjectScenes.MacOnlyNotice(project, (string?)null));
        Assert.Equal(ProjectScenes.MacOnlyMessage, ProjectScenes.MacOnlyNoticeForTargets(project, ["clip-main"]));
        Assert.Equal("Some of these clips have graphics that only the Mac app can draw yet",
            ProjectScenes.MacOnlyNoticeForTargets(project, ["clip-main", "clip-two"]));
        Assert.Null(ProjectScenes.MacOnlyNoticeForTargets(project, ["clip-two", null]));
        var off = JsonNode.Parse(Golden())!;
        off["scenes"]![0]!["enabled"] = false;
        Assert.Null(ProjectScenes.MacOnlyNotice(ProjectSerialization.Deserialize(off.ToJsonString()), "clip-main"));
    }

    /// <summary>A generated sound has no file on Windows: it renders silent, and the list of silent sounds, the export window
    /// and the command line say only the Mac makes it (package 6c, decision 6), beside the graphics' line.</summary>
    [Fact]
    public void GeneratedSoundsRenderSilentAndSaySo()
    {
        var project = ProjectSerialization.Deserialize(Golden());
        var input = ClipEffectsRenderInput.Resolve(project, "clip-main", Path.GetTempPath(), FixtureLoader.SharedRoot);
        Assert.NotNull(input);
        Assert.Empty(input!.SoundPaths);
        Assert.Equal(["fx-riser-1"], input.SilentSounds.Select(effect => effect.Id));
        Assert.Equal("This clip has sounds that only the Mac app can make yet", input.SilentSoundsNotice);
        Assert.Equal(ClipEffects.MacOnlySoundsMessage, ClipEffects.MacOnlySoundsNotice(project, "clip-main"));
        Assert.Null(ClipEffects.MacOnlySoundsNotice(project, "clip-two"));
        Assert.Null(ClipEffects.MacOnlySoundsNotice(project, null));
        Assert.Equal(ClipEffects.MacOnlySoundsMessage, ClipEffects.MacOnlySoundsNoticeForTargets(project, ["clip-main"]));
        Assert.Equal("Some of these clips have sounds that only the Mac app can make yet",
            ClipEffects.MacOnlySoundsNoticeForTargets(project, ["clip-main", "clip-two"]));
        Assert.Null(ClipEffects.MacOnlySoundsNoticeForTargets(project, ["clip-two", null]));
        Assert.Equal(["This clip has graphics that only the Mac app can draw yet.", "This clip has sounds that only the Mac app can make yet."],
            ProjectScenes.MacOnlyNotes(project, ["clip-main"]));
        Assert.Empty(ProjectScenes.MacOnlyNotes(project, ["clip-two"]));
        // A bundled sound plays here: nothing to say.
        var bundled = JsonNode.Parse(Golden())!;
        bundled["clipEffects"]![0]!["sound"] = JsonNode.Parse("""{"source": "bundled", "id": "whoosh", "durationSeconds": 1, "title": "Whoosh", "license": "cc0"}""");
        var plain = ProjectSerialization.Deserialize(bundled.ToJsonString());
        Assert.Null(ClipEffects.MacOnlySoundsNotice(plain, "clip-main"));
        Assert.Null(ClipEffectsRenderInput.Resolve(plain, "clip-main", Path.GetTempPath(), FixtureLoader.SharedRoot)?.SilentSoundsNotice);
    }
}
