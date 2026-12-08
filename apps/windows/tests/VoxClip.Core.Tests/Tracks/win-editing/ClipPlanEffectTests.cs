using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Effects;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class ClipPlanEffectTests
{
    [Fact]
    public void LegacyProjectKeepsMotionTemplatePositions()
    {
        var wire = JsonNode.Parse(FixtureProject())!.AsObject();
        wire["clipEffects"] = JsonNode.Parse(FixtureLoader.ReadText("fixtures/clip-effects/legacy-motion-templates.json"));
        var project = ProjectSerialization.Deserialize(wire.ToJsonString());
        var positions = project.ClipEffects.Select(effect => ClipEffect.Parse(effect).Template!.Placement(null, null).Position);
        Assert.Equal(new[] { "bottom", "center", "center" }, positions);
    }

    [Fact]
    public void AuthoredMotionTemplateReopensFaceSafe()
    {
        var vectors = JsonNode.Parse(FixtureLoader.ReadText("fixtures/clip-effects/motion-template-placement.json"))!.AsArray();
        var entry = Assert.IsType<ClipPlanEffect>(ClipPlanEffect.ProviderEntry(vectors[0]!["plan"]));
        var operation = entry.Operation("new-counter", "clip-main", new WordSpan(9, 10),
            word => word == 9 ? (0.3, 0.8) : (0.8, 1.3), _ => false, new HashSet<string>());
        var overlay = Assert.IsType<ClipAutopilotAction.Effect>(operation?.Action);
        var project = ProjectSerialization.Deserialize(FixtureProject()) with { ClipEffects = [overlay.Value] };
        var saved = ProjectSerialization.Serialize(project);
        using var wire = JsonDocument.Parse(saved);
        var reopened = ProjectSerialization.Deserialize(saved);
        var stored = wire.RootElement.GetProperty("clipEffects")[0].GetProperty("template");
        Assert.Equal(("auto", true), (stored.TryGetProperty("position", out var position) ? position.GetString() : null,
            ClipEffect.Parse(Assert.Single(reopened.ClipEffects)).Template!.UsesFaceSafePlacement));
    }

    private static string FixtureProject() => FixtureLoader.ReadText("fixtures/clip-effects/effects-project.voxclip");

    [Fact]
    public void SharedMotionTemplatePlacement()
    {
        var vectors = JsonNode.Parse(FixtureLoader.ReadText("fixtures/clip-effects/motion-template-placement.json"))!.AsArray();
        static ClipEffectRect? Rect(JsonNode? node) => node is null ? null : new((double)node["x"]!, (double)node["y"]!, (double)node["width"]!, (double)node["height"]!);
        Assert.All(vectors, vector =>
        {
            var entry = Assert.IsType<ClipPlanEffect>(ClipPlanEffect.ProviderEntry(vector!["plan"]));
            var operation = entry.Operation("test", "clip", new WordSpan(9, 10), word => (word, word + 0.5), _ => false, new HashSet<string>());
            var overlay = Assert.IsType<ClipAutopilotAction.Effect>(operation?.Action);
            var template = Assert.IsType<MotionTemplate>(ClipEffect.Parse(overlay.Value).Template);
            var placement = template.Placement(Rect(vector["crop"]), Rect(vector["face"]), Rect(vector["motionCrop"]), Rect(vector["caption"]));
            Assert.Equal((string)vector["position"]!, placement.Position);
            var top = placement.TopEdge(placement.Position == "bottom" ? 0.67 : 0.13, 0.1);
            Assert.True(Math.Abs(top - (double)vector["top"]!) < 0.00001, $"{vector["id"] ?? vector["position"]}: got {top}");
        });
    }

    public static IEnumerable<object[]> MotionTemplates() =>
        JsonNode.Parse(FixtureLoader.ReadText("fixtures/clip-effects/motion-template-cases.json"))!.AsArray()
            .Select(vector => new object[] { (string)vector!["template"]!["name"]!, vector.ToJsonString() });

    [Theory, MemberData(nameof(MotionTemplates))]
    public void ReplaysHarnessTemplateAsAClipScopedProjectEffect(string name, string raw)
    {
        const string clipId = "clip-2f1c";
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var vector = JsonNode.Parse(raw)!;
        var entry = ClipPlanEffect.Read(vector);
        Assert.NotNull(entry);
        var words = project.Transcript!.Words;
        var clip = Assert.Single(project.Edits.Clips, clip => clip.Id == clipId);
        var scope = new WordSpan(words.ToList().FindIndex(word => word.Id == clip.StartWordId),
            words.ToList().FindIndex(word => word.Id == clip.EndWordId));
        var cut = project.Edits.CutWordIds.ToHashSet();
        var operation = entry.Operation("harness-test", clipId, scope, words, cut, new HashSet<int>(), new HashSet<string>());
        var overlay = Assert.IsType<ClipAutopilotAction.Effect>(operation?.Action);
        Assert.Equal(ClipAutopilotDecision.Overlay, operation!.Decision);
        var updated = ClipEffects.Adding([overlay.Value], project);
        var saved = ProjectSerialization.Serialize(updated);
        var restored = ProjectSerialization.Deserialize(saved);
        var effect = Assert.Single(ClipEffects.Rendered(restored, clipId));
        Assert.Equal("motionTemplate", effect.Kind);
        Assert.Equal(name, effect.Template?.Name);
        Assert.Equal(5.9, effect.Start);
        Assert.Equal(6.24, effect.End);
        Assert.True(JsonNode.DeepEquals(vector["template"], JsonNode.Parse(saved)!["clipEffects"]![0]!["template"]), name);
        Assert.Empty(ClipEffects.Rendered(restored, null));
        Assert.Null(entry.Operation("harness-test", clipId, scope, words, new HashSet<string> { "w11" },
            new HashSet<int>(), new HashSet<string>()));
    }

    [Fact]
    public void RejectsTheSharedMalformedMotionTemplates()
    {
        var invalid = JsonNode.Parse(FixtureLoader.ReadText("fixtures/clip-effects/motion-template-invalid-cases.json"))!.AsArray();
        foreach (var template in invalid)
        {
            var plan = new JsonObject { ["kind"] = "motionTemplate", ["startWord"] = 9, ["endWord"] = 10,
                ["reason"] = "Try a malformed template.", ["template"] = template!.DeepClone() };
            Assert.Null(ClipPlanEffect.Read(plan));
            if (template!.AsObject().ContainsKey("position")) Assert.Null(ClipPlanEffect.ProviderEntry(plan));
        }
    }

    [Fact]
    public void ReadsSharedFootageEntries()
    {
        var vectors = JsonNode.Parse(FixtureLoader.ReadText("fixtures/clip-effects/footage-cases.json"))!.AsArray();
        foreach (var item in vectors.Select(item => item!.AsObject()))
        {
            var valid = (bool?)item["invalid"] != true;
            var entry = new JsonObject(item.Where(pair => pair.Key is not ("invalid" or "duration" or "placement" or "editedLength" or "editedFits"))
                .Select(pair => KeyValuePair.Create(pair.Key, pair.Value?.DeepClone())));
            var parsed = ClipPlanEffect.Read(entry);
            Assert.Equal(valid, parsed is not null);
            Assert.Null(parsed?.Operation("extra", "clip", new(0, 1), index => (index / 2.0, index / 2.0 + 0.5),
                _ => false, new HashSet<string>()));
            var placement = parsed?.FootagePlacement("extra", "clip", new(0, 1), index => (index / 2.0, index / 2.0 + 0.5),
                _ => false, new Dictionary<string, double> { ["demo"] = (double?)item["duration"] ?? 0 });
            Assert.Equal((bool?)item["placement"] == true, placement is not null);
            if (item["editedLength"] is { } length)
            {
                var selection = item["footage"]!;
                var footprint = new ProjectFootage("extra", "clip", item["kind"]!.GetValue<string>(), 0, 1,
                    new(selection["sourceKey"]!.GetValue<string>(), selection["start"]!.GetValue<double>()));
                Assert.Equal(item["editedFits"]!.GetValue<bool>(), footprint.Fits(item["duration"]!.GetValue<double>(), length.GetValue<double>()));
            }
        }
    }

    public static IEnumerable<object[]> Cases()
    {
        var vectors = JsonNode.Parse(FixtureLoader.ReadText("fixtures/clip-effects/clip-plan-effect-cases.json"))!;
        return vectors["cases"]!.AsArray().Select(vector => new object[] { (string)vector!["id"]!, vector.ToJsonString(), vectors["words"]!.ToJsonString() });
    }

    [Theory, MemberData(nameof(Cases))]
    public void ReplaysSharedSourceTimeMotionAndOverlays(string name, string raw, string rawWords)
    {
        var vector = JsonNode.Parse(raw)!;
        var words = JsonNode.Parse(rawWords)!.AsArray();
        var cut = vector["cutWords"]?.AsArray().Select(index => (int)index!).ToHashSet() ?? [];
        var entry = ClipPlanEffect.Read(vector["entry"]);
        Assert.True((entry is null) == ((bool?)vector["invalid"] == true), name);
        var operation = entry?.Operation("plan-fx", "clip", new(0, words.Count - 1),
            index => ((double)words[index]!["start"]!, (double)words[index]!["end"]!), cut.Contains, new HashSet<string> { "🔥" });
        var expected = vector["placement"];
        Assert.True((operation is null) == (expected is null), name);
        if (operation is null || expected is null) return;
        Assert.Equal(entry!.Reason, operation.Reason);
        if (operation.Action is ClipAutopilotAction.Motion motion)
        {
            Assert.Equal((double)expected["start"]!, motion.Cue.SourceStart);
            Assert.Equal((double)expected["end"]!, motion.Cue.SourceEnd);
            Assert.Equal(expected["scales"]!.AsArray().Select(scale => (double)scale!), motion.Cue.Keyframes.Select(frame => frame.Scale));
        }
        else if (expected["asset"] is { } asset)
        {
            var request = Assert.IsType<ClipAutopilotAction.Asset>(operation.Action);
            Assert.Equal((double)expected["start"]!, request.Start);
            Assert.Equal((double)expected["end"]!, request.End);
            Assert.Equal((string)asset!, request.Text);
        }
        else
        {
            var stored = Assert.IsType<ClipAutopilotAction.Effect>(operation.Action).Value;
            Assert.True(ClipEffects.IsValidEntry(stored, "b2ccf00a-0000-0000-0000-000000000001"));
            var overlay = ClipEffect.Parse(stored);
            Assert.Equal((double)expected["start"]!, overlay.Start);
            Assert.Equal((double)expected["end"]!, overlay.End);
            Assert.Equal((string)expected["overlayKind"]!, overlay.Kind);
            Assert.Equal((string?)expected["position"], overlay.Position);
            Assert.Equal((string?)expected["animation"], overlay.Animation);
            Assert.Equal((string?)expected["look"], stored.TryGetProperty("look", out var look) ? look.GetString() : null);
            Assert.Equal((double?)expected["rate"], stored.TryGetProperty("rate", out var rate) ? rate.GetDouble() : null);
        }
    }

    [Fact]
    public void BlurAllowsSixSecondSpanRejectsOutOfBoundsRectAndBundledSoundPreservesFades()
    {
        var longBlur = ClipPlanEffect.Read(new JsonObject
        {
            ["kind"] = "blur", ["startWord"] = 0, ["endWord"] = 1, ["reason"] = "Blur the face across 6 s.",
            ["rect"] = new JsonObject { ["x"] = 0.2, ["y"] = 0.15, ["width"] = 0.2, ["height"] = 0.3 }
        });
        Assert.NotNull(longBlur);
        var op = longBlur!.Operation("fx-blur-1", "clip", new(0, 1), i => i == 0 ? (12.0, 15.0) : (15.0, 18.0), _ => false, new HashSet<string>());
        var placed = ClipEffect.Parse(Assert.IsType<ClipAutopilotAction.Effect>(op?.Action).Value);
        Assert.Equal(("blur", 12.0, 18.0), (placed.Kind, placed.Start, placed.End));

        Assert.Null(ClipPlanEffect.Read(new JsonObject
        {
            ["kind"] = "blur", ["startWord"] = 0, ["endWord"] = 0, ["reason"] = "Out of bounds.",
            ["rect"] = new JsonObject { ["x"] = 0.85, ["y"] = 0.2, ["width"] = 0.25, ["height"] = 0.2 }
        }));

        var fadedPop = ClipPlanEffect.Read(new JsonObject
        {
            ["kind"] = "soundEffect", ["startWord"] = 0, ["endWord"] = 0, ["query"] = "pop",
            ["reason"] = "Pop with fade.", ["fadeIn"] = 0.05
        });
        var soundOp = fadedPop!.Operation("fx-sound-1", "clip", new(0, 1), _ => (2.0, 3.0), _ => false, new HashSet<string>());
        var sound = ClipEffect.Parse(Assert.IsType<ClipAutopilotAction.Effect>(soundOp?.Action).Value);
        Assert.Equal(("sound", "bundled", "pop", 0.05), (sound.Kind, sound.Sound?.Source, sound.Sound?.Id, sound.FadeInSeconds));
    }
}
