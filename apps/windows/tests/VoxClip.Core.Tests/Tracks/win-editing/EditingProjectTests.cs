using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class EditingProjectTests
{
    public static IEnumerable<TheoryDataRow<string>> Projects() => ProjectStoreTests.Projects();

    [Fact]
    public void CutEdgesOpenTheV8FrameWithoutAThread()
    {
        var project = ProjectSerialization.Deserialize(File.ReadAllText(TestStorage.ProjectPath("interview-take.voxclip")));
        Assert.Equal(1, project.SchemaVersion);
        Assert.Contains("w2", project.Edits.CutWordIds);
        var v8 = ProjectSerialization.Serialize(project with { Edits = project.Edits with { CutEdges = new Dictionary<string, double> { ["w2"] = 0.66 } } });
        var reloaded = ProjectSerialization.Deserialize(v8);
        Assert.Equal(8, reloaded.SchemaVersion);
        Assert.Null(reloaded.AgentThread);
        Assert.Equal(0.66, reloaded.Edits.CutEdges!["w2"]);
        Assert.Equal(v8, ProjectSerialization.Serialize(reloaded));
        Assert.Equal(VoxClipErrorCode.ProjectTooNew, Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(v8, 7)).Code);
        var left = ProjectSerialization.Serialize(reloaded with { Edits = reloaded.Edits with { CutEdges = new Dictionary<string, double>() } });
        Assert.Equal(TimelineEditFields.Version, ProjectSerialization.Deserialize(left).SchemaVersion);
        Assert.DoesNotContain("cutEdges", left);
        Assert.DoesNotContain("agentThread", left);
        var document = JsonNode.Parse(v8)!;
        document["schemaVersion"] = 6;
        Assert.Equal(VoxClipErrorCode.ProjectUnreadable, Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(document.ToJsonString())).Code);
    }

    [Fact]
    public void ASpokenProjectLeavesV8AtV7AndKeepsAThreadAtV8()
    {
        var v7 = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "recordings", "two-recordings.voxclip"));
        var spoken = ProjectSerialization.Deserialize(v7);
        var words = spoken.Transcript!.Words.ToArray();
        words[1] = words[1] with { Start = 0.5 };
        spoken = spoken with { Transcript = spoken.Transcript with { Words = words },
            Edits = spoken.Edits with { CutWordIds = ["w2", "r2.w2"], CutEdges = new Dictionary<string, double> { ["w2"] = 0.48 } } };
        var cut = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(spoken));
        Assert.Equal(8, cut.SchemaVersion);
        Assert.Null(cut.AgentThread);
        var restored = cut with { Edits = cut.Edits with { CutEdges = null } };
        Assert.Equal(7, ProjectSerialization.Deserialize(ProjectSerialization.Serialize(restored)).SchemaVersion);
        var threaded = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(restored with { AgentThread = new("th-kept", AgentMode.Propose, []) }));
        Assert.Equal(8, threaded.SchemaVersion);
        Assert.Equal(7, ProjectSerialization.Deserialize(v7).SchemaVersion);
    }

    [Fact]
    public void AnUnchangedV8ProjectSavesIdenticalBytes()
    {
        var fixture = File.ReadAllBytes(Path.Join(FixtureLoader.SharedRoot, "fixtures", "projects", "writer", "pending-turn.windows.voxclip"));
        var opened = ProjectSerialization.Deserialize(System.Text.Encoding.UTF8.GetString(fixture));
        Assert.Equal(8, opened.SchemaVersion);
        Assert.Empty(opened.Notes ?? []);
        var saved = System.Text.Encoding.UTF8.GetBytes(ProjectSerialization.SerializeForSave(opened));
        Assert.Equal(fixture, saved);
    }

    [Fact]
    public void ChangeRowClipsWriteAndReadOnlySchemaVersion10()
    {
        var vector = JsonNode.Parse(File.ReadAllText(Path.Join(FixtureLoader.SharedRoot, "fixtures", "agent-chat", "change-clip-versions.json")))!;
        var golden = File.ReadAllText(Path.Join(FixtureLoader.SharedRoot, vector["project"]!.GetValue<string>()));
        var opened = ProjectSerialization.Deserialize(golden);
        Assert.Equal(10, opened.SchemaVersion);
        Assert.Equal("clip-main", opened.AgentThread!.Turns[0].Changes[0].ClipId);
        JsonObject Variant(JsonNode item, int version)
        {
            var raw = JsonNode.Parse(golden)!.AsObject();
            var change = raw["agentThread"]!["turns"]![0]!["changes"]![0]!.AsObject();
            change.Remove("clipId");
            change.Remove("previousLabel");
            if (item["clipId"]!.GetValue<bool>()) change["clipId"] = "clip-main";
            if (item["previousLabel"]!.GetValue<bool>()) change["previousLabel"] = "Captions on";
            raw["schemaVersion"] = version;
            return raw;
        }
        foreach (var item in vector["writer"]!.AsArray())
        {
            var name = item!["name"]!.GetValue<string>();
            var raw = Variant(item, 10);
            if (item["notes"]!.GetValue<bool>()) raw["notes"] = new JsonArray(vector["note"]!.DeepClone());
            var project = ProjectSerialization.Deserialize(raw.ToJsonString());
            var saved = ProjectSerialization.Deserialize(ProjectSerialization.SerializeForSave(project));
            Assert.True(item["written"]!.GetValue<int>() == saved.SchemaVersion, $"{name}: {saved.SchemaVersion}");
            Assert.Equal(project.AgentThread!.Turns[0].Changes[0].ClipId, saved.AgentThread!.Turns[0].Changes[0].ClipId);
            Assert.Equal(project.AgentThread.Turns[0].Changes[0].PreviousLabel, saved.AgentThread.Turns[0].Changes[0].PreviousLabel);
        }
        foreach (var item in vector["reader"]!.AsArray())
        {
            var name = item!["name"]!.GetValue<string>();
            var json = Variant(item, item["schemaVersion"]!.GetValue<int>()).ToJsonString();
            var exception = Record.Exception(() => ProjectSerialization.Deserialize(json));
            Assert.True(item["opens"]!.GetValue<bool>() == exception is null, $"{name}: {exception?.Message}");
            if (item["tooNew"]?.GetValue<bool>() == true)
                Assert.Equal(VoxClipErrorCode.ProjectTooNew, Assert.IsType<VoxClipException>(exception).Code);
        }
    }

    [Fact]
    public async Task SavingAfterDeletingTheOnlyNoteUsesTheCurrentBaseline()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/projects/recording-notes.json"))!;
        var wire = JsonNode.Parse(FixtureLoader.ReadText("fixtures/recordings/two-recordings.voxclip"))!;
        Assert.Equal(7, wire["schemaVersion"]!.GetValue<int>());
        wire["schemaVersion"] = 9;
        wire["notes"] = fixture["notes"]!.DeepClone();
        var project = ProjectSerialization.Deserialize(wire.ToJsonString()) with { SchemaVersion = 7 };
        var path = Path.Join(Path.GetTempPath(), $"voxclip-notes-{Guid.NewGuid():N}.voxclip");
        var token = TestContext.Current.CancellationToken;
        try
        {
            var store = new ProjectStore("0.1.0");
            await store.SaveAsync(project, path, token);
            Assert.Equal(9, ProjectSerialization.Deserialize(await File.ReadAllTextAsync(path, token)).SchemaVersion);
            await store.SaveAsync(project with { Notes = [] }, path, token);
            Assert.Equal(8, ProjectSerialization.Deserialize(await File.ReadAllTextAsync(path, token)).SchemaVersion);
        }
        finally { File.Delete(path); }
    }

    [Fact]
    public void RecordingNotesPromoteOnlyOnUse()
    {
        var legacy = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "recordings", "two-recordings.voxclip"));
        var fixture = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "projects", "recording-notes.json"));
        var notes = JsonNode.Parse(fixture)!["notes"]!;
        var wire = JsonNode.Parse(legacy)!.AsObject();
        wire["schemaVersion"] = 9;
        wire["notes"] = notes.DeepClone();
        var data = wire.ToJsonString();
        Assert.Equal(VoxClipErrorCode.ProjectTooNew,
            Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(data, 8)).Code);
        var loaded = ProjectSerialization.Deserialize(data) with { SchemaVersion = 7 };
        var written = JsonNode.Parse(ProjectSerialization.Serialize(loaded))!;
        Assert.Equal(9, written["schemaVersion"]!.GetValue<int>());
        Assert.True(JsonNode.DeepEquals(notes, written["notes"]));
        var removable = ProjectSerialization.Deserialize(written.ToJsonString());
        removable = removable with { Edits = removable.Edits with { Clips = [], ActiveClipId = null, CutWordIds = [], CutPauseIds = [], Corrections = new Dictionary<string, string>() } };
        var recording = Assert.Single(removable.Notes!).RecordingKey;
        var removed = Assert.IsType<RecordingEditResult.Applied>(RecordingEdits.Apply(new RecordingEdit.RemoveSpokenSource(recording), removable)).Project;
        Assert.Empty(removed.Notes ?? []);
        Assert.Equal(8, ProjectSerialization.Deserialize(ProjectSerialization.Serialize(removed)).SchemaVersion);
        wire.Remove("notes");
        wire["schemaVersion"] = 7;
        Assert.Equal(7, ProjectSerialization.Deserialize(ProjectSerialization.Serialize(ProjectSerialization.Deserialize(wire.ToJsonString()))).SchemaVersion);
    }

    [Fact]
    public void AgentThreadPromotesOnlyOnUse()
    {
        var legacy = ProjectSerialization.Serialize(ContextDemoProject.UpgradeToV4(TestStorage.ProjectFixture()));
        Assert.Equal(legacy, ProjectSerialization.Serialize(ProjectSerialization.Deserialize(legacy)));
        var document = JsonNode.Parse(legacy)!;
        document["schemaVersion"] = 8;
        document["agentThread"] = new JsonObject { ["id"] = "th-test", ["mode"] = "propose", ["turns"] = new JsonArray() };
        var wire = document.ToJsonString();
        var roundTrip = ProjectSerialization.Serialize(ProjectSerialization.Deserialize(wire));
        Assert.Equal(roundTrip, ProjectSerialization.Serialize(ProjectSerialization.Deserialize(roundTrip)));
        Assert.Equal(VoxClipErrorCode.ProjectTooNew,
            Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(wire, 7)).Code);
        var spoken = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "recordings", "two-recordings.voxclip")));
        var v7 = ProjectSerialization.Serialize(spoken);
        Assert.Equal(7, ProjectSerialization.Deserialize(v7).SchemaVersion);
        Assert.Equal(v7, ProjectSerialization.Serialize(ProjectSerialization.Deserialize(v7)));
        var v8 = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(spoken with { AgentThread = new("th-companions", AgentMode.Propose, []) }));
        Assert.Equal(8, v8.SchemaVersion);
        Assert.Equal(spoken.Media.SpokenSources!.Select(source => source.SourceKey), v8.Media.SpokenSources!.Select(source => source.SourceKey));
    }

    [Fact]
    public async Task ProjectOpenStopsRunningTurnsWithoutReplayingPendingEdits()
    {
        var project = ProjectSerialization.Deserialize(AgentFixture());
        var running = Assert.Single(project.AgentThread!.Turns) with { Id = "t2", State = AgentTurnState.Running, Changes = [] };
        project = project with { AgentThread = project.AgentThread with { Turns = [.. project.AgentThread.Turns, running] } };
        var wire = ProjectSerialization.Serialize(project);
        Assert.Equal(wire, ProjectSerialization.Serialize(ProjectSerialization.Deserialize(wire)));
        using var storage = new TestStorage();
        var path = storage.PathFor("agent-thread.voxclip");
        await File.WriteAllTextAsync(path, wire, TestContext.Current.CancellationToken);
        var loaded = (await new ProjectStore().LoadAsync(path, TestContext.Current.CancellationToken)).Project;
        Assert.Equal([AgentTurnState.Pending, AgentTurnState.Stopped], loaded.AgentThread!.Turns.Select(turn => turn.State));
        Assert.Equal(AgentChangeState.Applied, Assert.Single(loaded.AgentThread.Turns[0].Changes).State);
        Assert.Equal(project.Captions.StyleId, loaded.Captions.StyleId);
    }

    [Fact]
    public void StrictAgentWireRejectsUnknownKeysAndVersionMismatch()
    {
        var original = JsonNode.Parse(AgentFixture())!;
        var invalid = original.DeepClone();
        invalid["schemaVersion"] = 6;
        Assert.Equal(VoxClipErrorCode.ProjectUnreadable, Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(invalid.ToJsonString())).Code);
        invalid = original.DeepClone();
        invalid["agentThread"] = null;
        Assert.Equal(VoxClipErrorCode.ProjectUnreadable, Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(invalid.ToJsonString())).Code);
        var patch = original["agentThread"]!["turns"]![0]!["changes"]![0]!["patch"]![0]!;
        patch["unknown"] = true;
        Assert.Equal(VoxClipErrorCode.ProjectUnreadable, Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(original.ToJsonString())).Code);
    }

    private static string AgentFixture() => File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "agent-chat", "pending-turn.voxclip"));

    [Fact]
    public void SpokenSourcesRequireV7AndV6ReaderRefusesThem()
    {
        var original = ContextDemoProject.UpgradeToV4(TestStorage.ProjectFixture());
        var document = JsonNode.Parse(ProjectSerialization.Serialize(original))!;
        document["schemaVersion"] = 6;
        var legacy = ProjectSerialization.Deserialize(document.ToJsonString());
        Assert.Equal(6, ProjectSerialization.Deserialize(ProjectSerialization.Serialize(legacy)).SchemaVersion);
        var media = document["media"]!;
        var companion = (JsonObject)media["source"]!.DeepClone();
        var key = new string('b', 64);
        companion["contentKey"] = key;
        companion.Remove("recordingHash");
        media["additionalSources"] = new JsonArray(companion);
        media["spokenSources"] = new JsonArray(new JsonObject { ["sourceKey"] = key, ["offsetSeconds"] = 10_000,
            ["wordIdPrefix"] = "r2.", ["transcript"] = document["transcript"]!.DeepClone() });
        Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(document.ToJsonString()));
        document["schemaVersion"] = 7;
        Assert.Equal(VoxClipErrorCode.ProjectTooNew,
            Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(document.ToJsonString(), 6)).Code);
        var spoken = ProjectSerialization.Deserialize(document.ToJsonString());
        Assert.True(JsonNode.DeepEquals(media, JsonNode.Parse(ProjectSerialization.Serialize(spoken))!["media"]));
    }

    /// <summary>The v10 step (ADR-R61): picture marks read only at v10 and recording notes from v9, the writer picks the lowest
    /// version the kept fields need, and an older reader refuses v10 as too new.</summary>
    [Fact]
    public void PictureMarksNeedV10AndOlderReadersRefuseIt()
    {
        var folder = Path.Combine(FixtureLoader.SharedRoot, "fixtures");
        var vectors = JsonNode.Parse(File.ReadAllText(Path.Combine(folder, "agent-chat", "v10-cases.json")))!;
        var golden = File.ReadAllText(Path.Combine(folder, vectors["project"]!.GetValue<string>()));
        int version = vectors["version"]!.GetValue<int>(), previous = vectors["previous"]!.GetValue<int>();
        // The canonical cases, then a file another producer wrote: a clip aim left with a mark's source time or shape (V9).
        var sets = new[] { vectors, vectors["noncanonical"]! };
        foreach (var (set, vector) in sets.SelectMany(set => set["cases"]!.AsArray().Select(vector => (set, vector))))
        {
            var source = File.ReadAllText(Path.Combine(folder, set["project"]!.GetValue<string>()));
            var name = vector!["name"]!.GetValue<string>();
            var keep = vector["keep"]!.AsArray().Select(item => item!.GetValue<string>()).ToHashSet(StringComparer.Ordinal);
            foreach (var schemaVersion in new[] { previous, version })
            {
                var document = JsonNode.Parse(source)!;
                document["schemaVersion"] = schemaVersion;
                foreach (var (field, pointer) in set["fields"]!.AsObject())
                {
                    if (keep.Contains(field)) continue;
                    var keys = pointer!.GetValue<string>().Split('/')[1..];
                    var parent = keys[..^1].Aggregate(document, (node, key) => node is JsonArray array ? array[int.Parse(key, System.Globalization.CultureInfo.InvariantCulture)]! : node[key]!);
                    if (parent is JsonArray items) items.RemoveAt(int.Parse(keys[^1], System.Globalization.CultureInfo.InvariantCulture));
                    else parent.AsObject().Remove(keys[^1]);
                }
                var json = document.ToJsonString();
                if (vector["writes"]!.GetValue<int>() > schemaVersion)
                {
                    Assert.True(Record.Exception(() => ProjectSerialization.Deserialize(json)) is VoxClipException, $"{name} read at v{schemaVersion}");
                    continue;
                }
                var written = ProjectSerialization.Serialize(ProjectSerialization.Deserialize(json));
                Assert.True(vector["writes"]!.GetValue<int>() == ProjectSerialization.Deserialize(written).SchemaVersion, $"{name} written from v{schemaVersion}");
                Assert.Equal(written, ProjectSerialization.Serialize(ProjectSerialization.Deserialize(written)));
            }
        }
        Assert.Equal(VoxClipErrorCode.ProjectTooNew,
            Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(golden, previous)).Code);
    }

    /// <summary>Malformed v10 version sets (#114 S7): both readers refuse each one, as the project schema does.</summary>
    [Fact]
    public void TheLongestAddressCountsUnicodeScalars()
    {
        // 2,048 scalars ending in an emoji, so 2,049 UTF-16 units: the Mac and the schema keep it, so Windows opens it too.
        var folder = Path.Combine(FixtureLoader.SharedRoot, "fixtures");
        var cases = JsonNode.Parse(File.ReadAllText(Path.Combine(folder, "agent-chat", "v10-cases.json")))!;
        var longest = cases["longestAddress"]!;
        var address = longest["value"]!.GetValue<string>();
        Assert.Equal(2048, address.EnumerateRunes().Count());
        Assert.Equal(2049, address.Length);
        var document = JsonNode.Parse(File.ReadAllText(Path.Combine(folder, cases["malformed"]!["project"]!.GetValue<string>())))!;
        document["agentThread"]!["turns"]![0]!["links"]![1]!["url"] = address;
        var project = ProjectSerialization.Deserialize(document.ToJsonString());
        Assert.Equal(address, project.AgentThread!.Turns[0].Links![1].Url);
        Assert.Equal(address, ProjectSerialization.Deserialize(ProjectSerialization.Serialize(project)).AgentThread!.Turns[0].Links![1].Url);
    }

    [Fact]
    public void MalformedV10VersionSetsAreRefused()
    {
        var folder = Path.Combine(FixtureLoader.SharedRoot, "fixtures");
        var malformed = JsonNode.Parse(File.ReadAllText(Path.Combine(folder, "agent-chat", "v10-cases.json")))!["malformed"]!;
        var source = File.ReadAllText(Path.Combine(folder, malformed["project"]!.GetValue<string>()));
        var cases = malformed["cases"]!.AsArray();
        Assert.NotEmpty(cases);
        foreach (var vector in cases)
        {
            var document = JsonNode.Parse(source)!;
            JsonNode Parent(string[] keys) => keys[..^1].Aggregate(document, (node, key) =>
                node is JsonArray array ? array[int.Parse(key, System.Globalization.CultureInfo.InvariantCulture)]! : node[key]!);
            foreach (var pointer in vector!["remove"]!.AsArray().Select(item => item!.GetValue<string>()))
            {
                var keys = pointer.Split('/')[1..];
                if (Parent(keys) is JsonArray items) items.RemoveAt(int.Parse(keys[^1], System.Globalization.CultureInfo.InvariantCulture));
                else Parent(keys).AsObject().Remove(keys[^1]);
            }
            foreach (var (pointer, value) in vector["set"]!.AsObject())
            {
                var keys = pointer.Split('/')[1..];
                var parent = Parent(keys);
                // A vector's null sets an explicit JSON null.
                if (parent is JsonArray items) items[int.Parse(keys[^1], System.Globalization.CultureInfo.InvariantCulture)] = value?.DeepClone();
                else parent[keys[^1]] = value?.DeepClone();
            }
            var json = document.ToJsonString();
            Assert.True(Record.Exception(() => ProjectSerialization.Deserialize(json)) is VoxClipException, vector["name"]!.GetValue<string>());
        }
    }

    [Fact]
    public void StoryPartsRoundTripInPlayOrder()
    {
        var baseProject = ProjectSerialization.Deserialize(File.ReadAllText(TestStorage.ProjectPath("interview-take.voxclip")));
        var document = JsonNode.Parse(ProjectSerialization.Serialize(ContextDemoProject.UpgradeToV4(baseProject)))!;
        document["schemaVersion"] = 4;
        var legacy = ProjectSerialization.Deserialize(document.ToJsonString());
        Assert.Equal(4, ProjectSerialization.Deserialize(ProjectSerialization.Serialize(legacy)).SchemaVersion);
        document["schemaVersion"] = 5;
        document["edits"]!["clips"] = JsonNode.Parse("""
            [{"id":"story","startWordId":"w1","endWordId":"w4","title":null,"origin":"manual","aiResultId":null,
              "aiClipIndex":null,"selected":true,"kind":"story","parts":[
                {"id":"closing","startWordId":"w4","endWordId":"w4"},{"id":"opening","startWordId":"w1","endWordId":"w2"}]}]
            """);
        var story = ProjectSerialization.Deserialize(document.ToJsonString());
        Assert.Single(story.Edits.Clips);
        var roundTrip = JsonNode.Parse(ProjectSerialization.Serialize(story))!;
        Assert.Equal(5, roundTrip["schemaVersion"]!.GetValue<int>());
        Assert.True(JsonNode.DeepEquals(document["edits"]!["clips"], roundTrip["edits"]!["clips"]));
    }

    [Fact]
    public void PartCommandsKeepCutsAndWriteOnlyNecessaryVersions()
    {
        var project = ContextDemoProject.UpgradeToV4(ProjectSerialization.Deserialize(File.ReadAllText(TestStorage.ProjectPath("interview-take.voxclip"))));
        ClipPart opening = new("opening", "w1", "w2");
        ClipPart closing = new("closing", "w4", "w4", new("face", 1, 0.3, 0.5));
        project = EditingEngine.ApplyEditing(project, new EditOperation.AddClip(new("story", "w1", "w4", null, ClipOrigin.Manual, null, null, true, Parts: [closing, opening])));
        Assert.Equal(5, project.SchemaVersion);
        Assert.Equal(new[] { closing, opening }, Assert.Single(project.Edits.Clips).PlayParts);
        project = EditingEngine.ApplyEditing(project, new EditOperation.SetWordCuts(["w2"], true));
        Assert.Same(project, EditingEngine.ApplyEditing(project, new EditOperation.UpdateClip("story", 0, 1)));
        project = EditingEngine.ApplyEditing(project, new EditOperation.MakeClipOfPart("story", "opening"));
        Assert.Equal("w2", Assert.Single(project.Edits.Clips[^1].PlayParts).EndWordId);
        project = EditingEngine.ApplyEditing(project, new EditOperation.SetClipParts("story", [opening]));
        Assert.Equal(4, project.SchemaVersion);
        Assert.Equal(new[] { "w2", "w6" }, project.Edits.CutWordIds);
    }

    [Theory]
    [MemberData(nameof(Projects))]
    public void SharedProjectsRoundTripThePersistedEditSubset(string name)
    {
        var project = ProjectSerialization.Deserialize(File.ReadAllText(TestStorage.ProjectPath(name)));
        var state = Assert.IsType<EditState>(EditingEngine.FromProject(project));
        Assert.Same(project.Transcript, state.Transcript);
        Assert.Equal(project.Edits.CutWordIds, state.Transcript.Words.Where(word => state.CutWordIds.Contains(word.Id)).Select(word => word.Id));
        Assert.Equal(project.Edits.CutPauseIds, state.Pauses.Where(pause => state.CutPauseIds.Contains(pause.Id)).Select(pause => pause.Id));
        var result = EditingEngine.ApplyToProject(project, state);
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(ProjectSerialization.Serialize(project)), JsonNode.Parse(ProjectSerialization.Serialize(result))));
        var restored = Assert.IsType<EditState>(EditingEngine.FromProject(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(result))));
        Assert.Equal(state.Pauses, restored.Pauses);
        Assert.Equal(state.Clips, restored.Clips);
        using var json = JsonDocument.Parse(ProjectSerialization.Serialize(result));
        Assert.Equal(new[] { "activeClipId", "clips", "corrections", "cutPauseIds", "cutWordIds", "pauseKeepSeconds", "pauseThresholdSeconds" },
            json.RootElement.GetProperty("edits").EnumerateObject().Select(property => property.Name).Order(StringComparer.Ordinal));
    }

    [Fact]
    public void ProjectsWithoutTranscriptsHaveNoEditingState()
        => Assert.Null(EditingEngine.FromProject(TestStorage.ProjectFixture() with { Transcript = null }));

    [Theory]
    [MemberData(nameof(Projects))]
    public void RemovingClipsDropsOnlyTheirShareCaptionsAndPreservesOtherSections(string name)
    {
        var project = ProjectSerialization.Deserialize(File.ReadAllText(TestStorage.ProjectPath(name)));
        var clip = new ClipRange("bridge-clip", project.Transcript!.Words[0].Id, project.Transcript.Words[^1].Id, null, ClipOrigin.Manual, null, null, true);
        project = project with { Edits = project.Edits with { Clips = project.Edits.Clips.Append(clip).ToArray() },
            Share = new(new Dictionary<string, string> { ["full"] = "full caption", [clip.Id] = "clip caption" }) };
        var state = EditingEngine.FromProject(project)!;
        var result = EditingEngine.ApplyToProject(project, EditingEngine.Reduce(state, new EditOperation.RemoveClip(clip.Id)));
        Assert.DoesNotContain(result.Edits.Clips, existing => existing.Id == clip.Id);
        Assert.Equal("full caption", Assert.Single(result.Share.Captions).Value);
        Assert.Same(project.Ai, result.Ai);
        Assert.Same(project.Media, result.Media);
        Assert.Same(project.Transcript, result.Transcript);
        Assert.Same(project.Captions, result.Captions);
        Assert.Same(project.Export, result.Export);
        Assert.Same(project.VoiceLab, result.VoiceLab);
        Assert.Same(project.Extensions, result.Extensions);
    }

    [Fact]
    public void BridgeUsesTheSameStaleReferenceCleanupAsTheProjectStore()
    {
        var project = TestStorage.ProjectFixture();
        project = project with { Edits = project.Edits with { CutWordIds = ["missing"], CutPauseIds = ["missing"],
            Corrections = new Dictionary<string, string> { ["missing"] = "text" },
            Clips = [project.Edits.Clips[0] with { StartWordId = "missing" }], ActiveClipId = "missing" } };
        var state = EditingEngine.FromProject(project)!;
        Assert.Empty(state.CutWordIds);
        Assert.Empty(state.CutPauseIds);
        Assert.Empty(state.Corrections);
        Assert.Empty(state.Clips);
        Assert.Null(state.ActiveClipId);
        var result = EditingEngine.ApplyToProject(project, state);
        Assert.DoesNotContain(result.Share.Captions.Keys, key => key != "full");
    }

    [Fact]
    public void ApplyingTranscriptReplacementClearsDependentAiAndShareData()
    {
        var project = TestStorage.ProjectFixture();
        var state = EditingEngine.FromProject(project)!;
        var replacement = state.Transcript with { Refined = false };
        state = EditingEngine.Reduce(state, new EditOperation.ReplaceTranscript(replacement));
        var result = EditingEngine.ApplyToProject(project, state);
        Assert.Same(replacement, result.Transcript);
        Assert.Equal(1, result.Edits.PauseThresholdSeconds);
        Assert.Empty(result.Edits.Clips);
        Assert.Empty(result.Edits.Corrections);
        Assert.Empty(result.Ai.Results);
        Assert.Empty(result.Share.Captions);
        Assert.Same(project.Media, result.Media);
        Assert.Same(project.Captions, result.Captions);
    }
}
