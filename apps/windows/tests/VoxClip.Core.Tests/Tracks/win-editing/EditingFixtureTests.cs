using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Frames;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;
using TranscriptModel = VoxClip.Core.Domain.Transcript.Transcript;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class EditingFixtureTests
{
    [Fact]
    public void JoinWireRoundTripsAndChecksBounds()
    {
        var vectors = JsonNode.Parse(FixtureLoader.ReadText("fixtures/story-clips/join-wire.json"))!.AsArray();
        var source = FixtureLoader.ReadText("fixtures/story-clips/story-project.voxclip");
        string[] joinKeys = ["transition", "transitionSeconds", "audioOffsetSeconds"];
        foreach (var vector in vectors)
        {
            var fields = vector!["fields"]!.AsObject();
            var input = JsonNode.Parse(source)!;
            var part = input["edits"]!["clips"]![0]!["parts"]![1]!.AsObject();
            foreach (var field in fields) part[field.Key] = field.Value?.DeepClone();
            if (!vector["valid"]!.GetValue<bool>())
            {
                Assert.ThrowsAny<Exception>(() => ProjectSerialization.Deserialize(input.ToJsonString()));
                continue;
            }
            var project = ProjectSerialization.Deserialize(input.ToJsonString());
            var saved = JsonNode.Parse(ProjectSerialization.Serialize(project))!;
            var savedPart = saved["edits"]!["clips"]![0]!["parts"]![1]!.AsObject();
            foreach (var key in joinKeys) Assert.True(JsonNode.DeepEquals(fields[key], savedPart[key]), key);
            Assert.Equal(5, saved["schemaVersion"]!.GetValue<int>());
        }
    }

    [Fact]
    public void StoryOpeningStartsInPlaybackOrder()
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/story-clips/story-project.voxclip"));
        var clip = Assert.Single(project.Edits.Clips);
        var opening = Assert.IsType<FrameClip>(ClipPicture.OpeningClip(project, clip.Id));
        var candidates = Assert.IsType<FrameClip>(FrameClip.Make(project.Transcript!, clip, new HashSet<string>()));
        Assert.Equal(clip.PlayParts[0].StartWordId, opening.Words[opening.First].Id);
        Assert.Equal(clip.PlayParts[0].EndWordId, opening.Words[opening.Last].Id);
        Assert.Equal(opening.Kept, candidates.Kept);
    }

    [Fact]
    public void StoryEffectsAndSavedLipSyncStopAtTheOwningPart()
    {
        var legacy = new RenderTimeline.Legacy(new EditPlan(48_000, 192_000, [],
            [new(144_000, 168_000), new(120_000, 144_000)], 48_000, []) { PartSeams = [24_000] });
        var effect = new ClipEffect("speed", "story", "speedForPart", 2.5, 3) { Rate = 2 };
        var timing = ClipSpeedTiming.ForEffects(1, legacy.MapTime, [effect], legacy.MapEndTime);
        Assert.Equal(.5, timing.Rendered(.5));
        Assert.Equal(.75, timing.Rendered(1));

        var second = new VoiceLabOutputPiece(VoiceLabOutputPieceKind.Synth, 120_000, 144_000, 24_000, 48_000, "speech", null, null);
        var first = new VoiceLabOutputPiece(VoiceLabOutputPieceKind.Source, 144_000, 168_000, 0, 24_000, null, null, null);
        var voice = new VoiceLabOutputPlan(48_000, 192_000, [first, second], [], VoiceLabOutputScope.Clip("story")) { PartSeams = [24_000] };
        Assert.Equal((24_000L, 48_000L), LipsyncRenderWindow.SavedOutputRange(120_000, 144_000, second, voice));
        Assert.Null(LipsyncRenderWindow.SavedOutputRange(120_000, 145_000, second, voice));
        var onlyPart = new VoiceLabOutputPlan(48_000, 192_000, [first], [], VoiceLabOutputScope.Clip("story"));
        Assert.Null(LipsyncRenderWindow.SavedOutputRange(143_999, 168_000, first, onlyPart, restrictToPart: true));
    }

    [Fact]
    public void StoryPlansReplay()
    {
        using var vectors = JsonDocument.Parse(FixtureLoader.ReadText("fixtures/story-clips/plan-vectors.json"));
        Assert.Equal(4, vectors.RootElement.GetArrayLength());
        foreach (var row in vectors.RootElement.EnumerateArray())
        {
            var document = JsonNode.Parse(FixtureLoader.ReadText("fixtures/" + row.GetProperty("base").GetString()))!;
            var clip = JsonNode.Parse(row.GetProperty("clip").GetRawText())!;
            var clipId = clip["id"]!.GetValue<string>();
            document["schemaVersion"] = 5;
            document["edits"]!["clips"] = new JsonArray(clip);
            document["edits"]!["activeClipId"] = clipId;
            document["edits"]!["cutWordIds"] = JsonNode.Parse(row.GetProperty("cuts").GetRawText());
            document["edits"]!["cutPauseIds"] = new JsonArray();
            if (row.GetProperty("edges").GetBoolean())
            {
                var words = document["transcript"]!["words"]!.AsArray();
                words[0]!["start"] = 0;
                words[^1]!["end"] = document["media"]!["source"]!["durationSeconds"]!.DeepClone();
            }
            if (row.GetProperty("reject").GetBoolean())
            {
                Assert.Throws<VoxClipException>(() => ProjectSerialization.Deserialize(document.ToJsonString()));
                continue;
            }
            var project = ProjectSerialization.Deserialize(document.ToJsonString());
            var state = EditingEngine.FromProject(project)!;
            var rate = row.GetProperty("rate").GetDouble();
            var plan = EditingEngine.BuildPlan(state, project.Media.Source.DurationSeconds, rate);
            IEnumerable<MediaInterval> Intervals(string key) => row.GetProperty(key).EnumerateArray().Select(pair => new MediaInterval(pair[0].GetInt64(), pair[1].GetInt64()));
            Assert.Equal(Intervals("kept"), plan.Kept);
            Assert.Equal(Intervals("complement"), plan.Cuts);
            Assert.Equal(row.GetProperty("seams").EnumerateArray().Select(seam => seam.GetInt64()), plan.PartSeams);
            var pieces = new TimelinePieces(new RenderTimeline.Legacy(plan));
            Assert.Equal(plan.PartSeams.Select(seam => seam / rate), Enumerable.Range(0, pieces.Pieces.Count).Where(pieces.IsPartSeam).Select(index => pieces.Pieces[index].Edited.Start));
            Assert.Equal(pieces.Pieces.Select(piece => piece.Source.Start).Order(), pieces.OnAxis(TimelineAxis.Source).Select(piece => piece.Source.Start));
            var captions = EditingEngine.CaptionWords(state, plan);
            var expected = row.GetProperty("captions").EnumerateArray().ToArray();
            Assert.Equal(expected.Select(word => word[0].GetString()), captions.Select(word => word.Id));
            foreach (var (caption, word) in captions.Zip(expected))
            {
                Assert.Equal(word[1].GetDouble(), caption.Start * rate, 6);
                Assert.Equal(word[2].GetDouble(), caption.End * rate, 6);
            }
            Assert.Equal(plan.PartSeams.Count, captions.Count(word => word.StartsPart == true));
            foreach (var probe in row.GetProperty("probes").EnumerateArray())
            {
                Assert.Equal(probe[1].GetDouble() / rate, plan.MapTime(probe[0].GetDouble() / rate));
                Assert.Equal(probe[0].GetDouble() / rate, plan.SourceTime(probe[1].GetDouble() / rate));
            }
            var fades = row.GetProperty("fades").EnumerateArray().ToArray();
            for (var index = 1; index < fades.Length; index++)
                Assert.Contains(new Join(fades[index][0].GetInt64(), fades[index - 1][2].GetInt64(), fades[index][1].GetInt64()), plan.Joins);
            if (row.TryGetProperty("voice", out var patch))
            {
                var timeline = Assert.IsType<RenderTimeline.VoiceLab>(RenderCallerInputs.Timeline(project, clipId));
                var piece = Assert.Single(timeline.Plan.Pieces, piece => piece.SegmentId == patch.GetProperty("segmentId").GetString());
                Assert.Equal(patch.GetProperty("source").GetInt64(), piece.SourceStartSample);
                Assert.Equal(patch.GetProperty("output").GetInt64(), piece.OutputStartSample);
                Assert.Equal(piece.OutputStartSample / rate, timeline.Plan.MapTime(piece.SourceStartSample / rate));
            }
            else
            {
                var rendered = Assert.IsType<RenderTimeline.Legacy>(RenderCallerInputs.Timeline(project, clipId));
                Assert.Equal(plan.Kept, rendered.Plan.Kept);
                Assert.Equal(plan.PartSeams, rendered.Plan.PartSeams);
            }
        }
    }

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        NumberHandling = JsonNumberHandling.AllowNamedFloatingPointLiterals
    };

    public static IEnumerable<TheoryDataRow<string>> Fixtures()
    {
        var root = Path.Combine(FixtureLoader.SharedRoot, "fixtures", "editing");
        foreach (var path in Directory.GetFiles(root, "*.json", SearchOption.AllDirectories).Order(StringComparer.Ordinal))
        {
            using var document = JsonDocument.Parse(File.ReadAllText(path));
            var relative = Path.GetRelativePath(root, path).Replace(Path.DirectorySeparatorChar, '/');
            var row = new TheoryDataRow<string>(relative);
            if (document.RootElement.GetProperty("kind").GetString() == "caption-text") row.Skip = "Informative VoxConvo caption transform; editing §11.1 requires this skip.";
            yield return row;
        }
    }

    [Theory]
    [MemberData(nameof(Fixtures))]
    public async Task EveryEditingFixtureConforms(string relative)
    {
        using var document = FixtureLoader.ReadJson(Path.Combine("fixtures", "editing", relative));
        var fixture = document.RootElement;
        Assert.Equal("voxclip-editing-fixture/1", fixture.GetProperty("schema").GetString());
        Assert.Equal(relative[..^5], fixture.GetProperty("id").GetString());
        var input = fixture.GetProperty("input");
        var expected = fixture.GetProperty("expected");
        var tolerance = expected.TryGetProperty("tolerance", out var value) ? Number(value) : 1e-9;
        object actual = fixture.GetProperty("kind").GetString() switch
        {
            "edit-plan" => Plan(input, expected),
            "join-fades" => Fades(input, expected),
            "edit-session" => Session(input),
            "pause-detection" => new { pauses = EditingAlgorithms.DetectPauses(Words(input), input.GetProperty("hasDecodedAudio").GetBoolean() ? 0.8 : 1.0) },
            "pause-label" => new { labels = input.GetProperty("durations").EnumerateArray().Select(duration => "pause " + EditingFormat.ToFixed1(Number(duration)) + "s").ToArray() },
            "filler-detection" => new { matches = input.GetProperty("words").EnumerateArray().Select(word => EditingAlgorithms.IsFillerText(word.GetString()!)).ToArray() },
            "transcript-alignment" => new { words = EditingAlgorithms.AlignTranscriptWords(RawWords(input.GetProperty("words")), input.GetProperty("finalText").GetString()!).Select(word => new { word = word.Text, start = word.Start, end = word.End }).ToArray() },
            "estimated-words" => new { words = EditingAlgorithms.EstimateTranscriptWords(input.GetProperty("text").GetString()!, Number(input.GetProperty("start")), Number(input.GetProperty("end"))).Select(word => new { word = word.Text, start = word.Start, end = word.End, conf = word.Conf }).ToArray() },
            "clip-range" => ClipRanges(input),
            "word-boundaries" => new { words = EditingAlgorithms.RefineWordBoundaries(Words(input), Audio(input.GetProperty("audio")), Number(input.GetProperty("audio").GetProperty("seconds"))) },
            "word-tightening" => new { words = EditingImport.TightenIntoSound(Words(input), Audio(input.GetProperty("audio")), Timing(input.GetProperty("timing").GetString()!), Number(input.GetProperty("audio").GetProperty("seconds"))) },
            "unlabeled-speech" => new { items = EditingImport.FindUnlabeledSpeech(Words(input), Audio(input.GetProperty("audio")), Number(input.GetProperty("audio").GetProperty("seconds"))) },
            "word-cleanup" => new { words = EditingImport.CleanWords(RawWords(input.GetProperty("rawWords"))) },
            "import-pipeline" => Pipeline(input),
            "text-whitespace" => new { trim = input.GetProperty("strings").EnumerateArray().Select(text => EditingAlgorithms.JsTrim(text.GetString()!)).ToArray(), split = input.GetProperty("strings").EnumerateArray().Select(text => EditingAlgorithms.SplitWords(text.GetString()!)).ToArray() },
            "content-key" => await ContentKeys(input),
            "project-plan" => await ProjectPlan(input),
            "cut-edges" => CutEdgeSeat(input, expected),
            "cut-edge-session" => CutEdgeSession(input, expected),
            "cut-edge-project" => CutEdgeProject(input, expected),
            "untranscribed-speech" => UntranscribedSpeech(input),
            "thin-transcript" => new { thin = TranscriptSpeechQuality.IsThin(Words(input)) },
            "retranscribe-spots" => RetranscribeSpots(input),
            _ => throw new InvalidOperationException("Unknown editing fixture kind: " + fixture.GetProperty("kind").GetString())
        };
        Compare(expected, JsonSerializer.SerializeToElement(actual, JsonOptions), tolerance);
    }

    private static object UntranscribedSpeech(JsonElement input)
    {
        var words = Words(input);
        var state = EditingEngine.Reduce(State(words), new EditOperation.CutFillers());
        var clipText = ClipText.Entries(words, new Dictionary<string, string>()).Select(entry => entry.Text).ToArray();
        return new { cut = words.Select(word => state.CutWordIds.Contains(word.Id)).ToArray(), clipText };
    }

    private static object Plan(JsonElement input, JsonElement expected)
    {
        var segments = Segments(input);
        var duration = Number(input.GetProperty("durationSeconds"));
        var rate = Number(input.GetProperty("sampleRate"));
        var keep = input.TryGetProperty("pauseKeepSeconds", out var breath) ? Number(breath) : 0.15;
        var plan = EditingEngine.BuildEditPlan(segments, duration, rate, keep);
        var cuts = segments.Select((segment, index) => (segment, index)).Where(pair => pair.segment.Cut && double.IsFinite(pair.segment.Start) && double.IsFinite(pair.segment.End) && pair.segment.End > pair.segment.Start)
            .Select(pair =>
            {
                var range = EditingEngine.CutRange(segments, pair.index, duration, keep);
                var start = Clamp(range.Start, rate, plan.TotalSamples);
                var end = Clamp(range.End, rate, plan.TotalSamples);
                return new { id = pair.segment.Id, rawStart = range.Start, rawEnd = range.End, startSample = start, endSample = end, empty = end <= start };
            }).ToArray();
        return new
        {
            totalSamples = plan.TotalSamples, outputSamples = plan.OutputSamples, durationSeconds = plan.Duration, segmentCuts = cuts,
            cuts = Ranges(plan.Cuts), kept = Ranges(plan.Kept), captions = EditingEngine.CaptionCopy(segments, plan),
            mapTime = expected.GetProperty("mapTime").EnumerateArray().Select(probe => new[] { Number(probe[0]), plan.MapTime(Number(probe[0])) }).ToArray(),
            sourceTime = expected.GetProperty("sourceTime").EnumerateArray().Select(probe => new[] { Number(probe[0]), plan.SourceTime(Number(probe[0])) }).ToArray(),
            previewSkip = expected.GetProperty("previewSkip").EnumerateArray().Select(probe => new double?[] { Number(probe[0]), plan.CutContaining(Number(probe[0])) is { } cut ? cut.EndSample / rate : null }).ToArray()
        };
    }

    private static object Fades(JsonElement input, JsonElement expected)
    {
        var plan = EditingEngine.BuildEditPlan(Segments(input), Number(input.GetProperty("durationSeconds")), Number(input.GetProperty("sampleRate")));
        long offset = 0;
        var parts = plan.Kept.Select(part =>
        {
            var length = part.EndSample - part.StartSample;
            var fade = Math.Min((long)Round(0.005 * plan.SampleRate), length / 2);
            var outputStart = offset;
            offset += length;
            return new { outputStart, length, fadeIn = part.StartSample > 0 ? fade : 0, fadeOut = part.EndSample < plan.TotalSamples ? fade : 0 };
        }).ToArray();
        foreach (var part in parts)
        {
            if (part.fadeIn > 0) Assert.Contains(plan.Joins, join => join.OutSample == part.outputStart && join.FadeInLen == part.fadeIn);
            if (part.fadeOut > 0) Assert.Contains(plan.Joins, join => join.OutSample == part.outputStart + part.length && join.FadeOutLen == part.fadeOut);
        }
        foreach (var probe in expected.GetProperty("gains").EnumerateArray())
            Assert.Equal(LeadParityTests.GainFromJoins(plan, probe[0].GetInt64()), plan.JoinGain(probe[0].GetInt64()));
        return new { kept = Ranges(plan.Kept), outputSamples = plan.OutputSamples, parts, joins = plan.Joins.Select(join => new[] { join.OutSample, join.FadeOutLen, join.FadeInLen }).ToArray(),
            gains = expected.GetProperty("gains").EnumerateArray().Select(probe => new[] { Number(probe[0]), plan.JoinGain(probe[0].GetInt64()) }).ToArray() };
    }

    private static object ClipRanges(JsonElement input)
    {
        var words = Words(input);
        return new { ranges = input.GetProperty("ranges").EnumerateArray().Select(range =>
        {
            var start = range[0].GetInt32(); var end = range[1].GetInt32();
            var times = EditingAlgorithms.ClipTimes(words, start, end);
            return new { startWord = start, endWord = end, start = times.Start, end = times.End };
        }).ToArray() };
    }

    private static object Pipeline(JsonElement input)
    {
        var audio = input.GetProperty("audio");
        var envelope = audio.ValueKind == JsonValueKind.Null ? null : Audio(audio);
        var result = EditingImport.Pipeline(RawWords(input.GetProperty("rawWords")), envelope, Timing(input.GetProperty("timing").GetString()!), input.GetProperty("verbatim").GetBoolean(), envelope is null ? null : Number(audio.GetProperty("seconds")));
        return new { words = result.Words, pauseThresholdSeconds = result.PauseThresholdSeconds, pauses = result.Pauses };
    }

    private static object Session(JsonElement input)
    {
        var duration = Number(input.GetProperty("durationSeconds"));
        var rate = Number(input.GetProperty("sampleRate"));
        var words = Words(input);
        var state = State(words, duration, input.GetProperty("hasDecodedAudio").GetBoolean());
        using var initial = JsonDocument.Parse("{\"op\":\"initial\"}");
        var steps = new List<object> { Step(initial.RootElement) };
        foreach (var operation in input.GetProperty("ops").EnumerateArray())
        {
            var name = operation.GetProperty("op").GetString();
            if (name == "previewClip")
            {
                var clip = operation.GetProperty("clip");
                if (clip.ValueKind == JsonValueKind.Null) state = EditingEngine.Reduce(state, new EditOperation.SetActiveClip(null));
                else
                {
                    var id = "preview-" + steps.Count;
                    state = EditingEngine.Reduce(state, new EditOperation.AddClip(new(id, words[clip[0].GetInt32()].Id, words[clip[1].GetInt32()].Id, null, ClipOrigin.Manual, null, null, true)));
                    state = EditingEngine.Reduce(state, new EditOperation.SetActiveClip(id));
                }
            }
            else
            {
                EditOperation op = name switch
                {
                    "toggle" => new EditOperation.Toggle(operation.GetProperty("id").GetString()!),
                    "cutSelection" => new EditOperation.CutSelection(operation.GetProperty("ids").EnumerateArray().Select(id => id.GetString()!).ToArray()),
                    "restoreSelection" => new EditOperation.RestoreSelection(operation.GetProperty("ids").EnumerateArray().Select(id => id.GetString()!).ToArray()),
                    "correct" => new EditOperation.Correct(operation.GetProperty("id").GetString()!, operation.GetProperty("text").GetString()!),
                    "cutFillers" => new EditOperation.CutFillers(), "tightenPauses" => new EditOperation.TightenPauses(), "restoreCuts" => new EditOperation.RestoreCuts(),
                    _ => throw new InvalidOperationException("Unknown session operation " + name)
                };
                state = EditingEngine.Reduce(state, op);
            }
            steps.Add(Step(operation));
        }
        return new { steps };

        object Step(JsonElement after)
        {
            var summary = EditingEngine.Summarize(state);
            var plan = EditingEngine.BuildEditPlan(EditingEngine.BuildSegments(state, duration), duration, rate, state.PauseKeepSeconds);
            var clip = state.Clips.FirstOrDefault(clip => clip.Id == state.ActiveClipId);
            var ids = words.Select(word => word.Id).ToList();
            return new
            {
                after = after.Clone(), cutWords = state.CutWordIds.Order(StringComparer.Ordinal).ToArray(), cutPauses = state.CutPauseIds.Order(StringComparer.Ordinal).ToArray(),
                texts = words.ToDictionary(word => word.Id, word => state.Corrections.GetValueOrDefault(word.Id, word.Text)),
                activeClip = clip is null ? null : new[] { ids.IndexOf(clip.StartWordId), ids.IndexOf(clip.EndWordId) },
                ui = new { cutFillersLabel = summary.FillerCount > 0 ? "Cut fillers · " + summary.FillerCount : "Cut fillers", cutFillersEnabled = summary.CanCutFillers,
                    tightenPausesEnabled = summary.CanTighten, restoreCutsVisible = summary.HasEdits,
                    status = summary.HasEdits ? summary.CutWordCount + (summary.CutWordCount == 1 ? " word" : " words") + " and " + summary.CutPauseCount + (summary.CutPauseCount == 1 ? " pause" : " pauses") + " cut. Preview before publishing." : null,
                    publishEnabled = summary.CanExport }, durationSeconds = plan.Duration, captions = EditingEngine.CaptionWords(state, plan)
            };
        }
    }

    private static async Task<object> ProjectPlan(JsonElement input)
    {
        var path = Path.Combine(Path.GetDirectoryName(FixtureLoader.SharedRoot)!, input.GetProperty("projectPath").GetString()!);
        var opened = await new ProjectStore().LoadAsync(path, CancellationToken.None);
        var project = opened.Project;
        Assert.Empty(opened.Warnings);
        var duration = project.Media.Source.DurationSeconds;
        var rate = project.Media.Source.Audio?.SampleRate ?? 48000;
        var state = EditingEngine.FromProject(project)! with { ActiveClipId = null };
        object Target(EditState snapshot)
        {
            var plan = EditingEngine.BuildEditPlan(EditingEngine.BuildSegments(snapshot, duration), duration, rate, snapshot.PauseKeepSeconds);
            return new { outputSamples = plan.OutputSamples, durationSeconds = plan.Duration, kept = Ranges(plan.Kept), captions = EditingEngine.CaptionWords(snapshot, plan) };
        }
        return new { sampleRate = rate, sourceDurationSeconds = duration, pauses = state.Pauses, take = Target(state), clips = state.Clips.Select(clip =>
        {
            var ids = state.Transcript.Words.Select(word => word.Id).ToList();
            var start = ids.IndexOf(clip.StartWordId); var end = ids.IndexOf(clip.EndWordId);
            var times = EditingAlgorithms.ClipTimes(state.Transcript.Words, start, end);
            var snapshot = state with { ActiveClipId = clip.Id };
            var plan = EditingEngine.BuildEditPlan(EditingEngine.BuildSegments(snapshot, duration), duration, rate, snapshot.PauseKeepSeconds);
            return new { id = clip.Id, startWord = start, endWord = end, sourceStart = times.Start, sourceEnd = times.End, outputSamples = plan.OutputSamples, durationSeconds = plan.Duration, kept = Ranges(plan.Kept), captions = EditingEngine.CaptionWords(snapshot, plan) };
        }).ToArray() };
    }

    /// <summary>The seat over one recording (editing §5.10), its normalized keys, the offer count and the plan they give.</summary>
    private static object CutEdgeSeat(JsonElement input, JsonElement expected)
    {
        var words = Words(input);
        var duration = Number(input.GetProperty("durationSeconds"));
        var rate = Number(input.GetProperty("sampleRate"));
        var cut = input.GetProperty("cutWordIds").EnumerateArray().Select(id => id.GetString()!).ToHashSet(StringComparer.Ordinal);
        var existing = input.TryGetProperty("existing", out var pins) ? Edges(pins) : new Dictionary<string, double>(StringComparer.Ordinal);
        var freeze = FreezeOf(input);
        // Fix cut edges and the offer cut nothing; a commit changed changedWordIds, by default the cut words.
        var changed = input.TryGetProperty("mode", out var mode) && mode.GetString() == "fix" ? new HashSet<string>(StringComparer.Ordinal)
            : (input.TryGetProperty("changedWordIds", out var flipped) ? flipped : input.GetProperty("cutWordIds")).EnumerateArray()
                .Select(id => id.GetString()!).ToHashSet(StringComparer.Ordinal);
        var seated = CutEdges.Seat(words, cut, Levels(input.GetProperty("envelope")), rate, freeze, existing, changedWords: changed);
        var merged = new Dictionary<string, double>(existing, StringComparer.Ordinal);
        foreach (var (id, edge) in seated.Edges) merged[id] = edge;
        var stored = CutEdges.Normalized(merged, words, cut, rate, freeze, changed);
        AssertEdges(expected.GetProperty("cutEdges"), stored, "cutEdges");
        var state = State(words, duration) with { CutWordIds = cut, CutEdges = stored };
        var plan = EditingEngine.BuildEditPlan(EditingEngine.BuildSegments(state, duration), duration, rate, state.PauseKeepSeconds);
        return new { cutEdges = stored, offerCount = seated.Edges.Count, frozen = seated.Frozen, cuts = Ranges(plan.Cuts) };
    }

    /// <summary>Toggles on a project with one loaded envelope, each committed through <see cref="CutEdges.Finalize"/> as the editor does.</summary>
    private static object RetranscribeSpots(JsonElement input)
    {
        var original = Words(input);
        var before = State(original, duration: 6) with
        {
            CutWordIds = input.GetProperty("cut").GetBoolean() ? new HashSet<string> { "spot", "after" } : new HashSet<string> { "after" },
            Corrections = new Dictionary<string, string> { ["before"] = "Orchard" },
            Clips = [new("clip", "before", input.GetProperty("boundary").GetBoolean() ? "spot" : "before", null, ClipOrigin.Manual, null, null, true)],
        };
        var cutPause = input.TryGetProperty("cutPause", out var cutPauseValue) && cutPauseValue.GetBoolean();
        var pauseId = "pause-after-" + (input.TryGetProperty("pauseMarker", out var pauseMarker) ? pauseMarker.GetString() : "spot");
        if (cutPause) before = before with
        {
            CutPauseIds = new HashSet<string> { pauseId },
            KeptPauseIds = new HashSet<string> { pauseId },
            Clips = [before.Clips[0] with { PacingPauseCuts = new Dictionary<string, bool> { [pauseId] = true } }],
        };
        var overlapBoundaries = input.TryGetProperty("overlapBoundaries", out var overlap);
        if (overlapBoundaries)
        {
            var laterClip = overlap.GetProperty("clip");
            var parts = overlap.GetProperty("storyParts").EnumerateArray().Select((part, index) =>
                new ClipPart($"part-{index}", part[0].GetString()!, part[1].GetString()!)).ToArray();
            before = before with
            {
                Clips = [before.Clips[0], new("later", laterClip[0].GetString()!, laterClip[1].GetString()!, null, ClipOrigin.Manual, null, null, true),
                    new("story", parts[0].StartWordId, parts[^1].EndWordId, null, ClipOrigin.Manual, null, null, true,
                        Parts: parts, Kind: StoryClipKind.Story)],
            };
        }
        var candidates = new Dictionary<string, IReadOnlyList<TimedWord>> { ["spot"] = Words(input.GetProperty("candidate")) };
        if (input.TryGetProperty("secondCandidate", out var second)) candidates["second"] = Words(second);
        var after = EditingEngine.Reduce(before, new EditOperation.MergeTranscribedSpots(candidates));
        var merged = after.Transcript.Words;
        static IEnumerable<TimeRange> Bounds(EditState state) => state.Clips.SelectMany(clip =>
            Assert.IsAssignableFrom<IReadOnlyList<(int Start, int End)>>(clip.PlayPartIndices(state.Transcript.Words))
                .Select(part => EditingAlgorithms.ClipTimes(state.Transcript.Words, part.Start, part.End)));
        static IEnumerable<MediaInterval> Cuts(EditState state) =>
            EditingEngine.BuildEditPlan(EditingEngine.BuildSegments(state, 6), 6, 1_000).Cuts;
        var unchangedCutRanges = false;
        if (overlapBoundaries)
        {
            var cutBefore = before with { CutWordIds = new HashSet<string> { overlap.GetProperty("cutWordId").GetString()! } };
            unchangedCutRanges = Cuts(cutBefore).SequenceEqual(Cuts(EditingEngine.Reduce(cutBefore, new EditOperation.MergeTranscribedSpots(candidates))));
        }
        EditState? reloaded = null;
        if (cutPause)
        {
            var project = ProjectSerialization.Deserialize(File.ReadAllText(TestStorage.ProjectPath("interview-take.voxclip")));
            project = EditingEngine.ApplyToProject(project, after);
            if (input.TryGetProperty("validateSave", out var validateSave) && validateSave.GetBoolean())
                project = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(project));
            reloaded = EditingEngine.FromProject(project);
        }
        return new
        {
            text = merged.Select(word => word.Text), unclear = merged.Any(word => word.IsUnclearSpeech),
            cutText = merged.Where(word => after.CutWordIds.Contains(word.Id)).Select(word => word.Text),
            unchangedWords = merged.Where(word => word.Id is "before" or "after").SequenceEqual(original.Where(word => word.Id is "before" or "after")),
            unchangedCorrection = after.Corrections.SequenceEqual(before.Corrections), unchangedClipTimes = Bounds(before).SequenceEqual(Bounds(after)),
            unchangedCutRanges,
            uniqueIds = merged.Select(word => word.Id).Distinct().Count() == merged.Count,
            pauseId = reloaded?.CutPauseIds.SingleOrDefault(),
            pauseIndex = after.Pauses.SingleOrDefault(pause => pause.Id == reloaded?.CutPauseIds.SingleOrDefault())?.AfterIndex,
            keptPause = after.KeptPauseIds.SingleOrDefault(),
            clipPause = after.Clips[0].PacingPauseCuts?.SingleOrDefault(pair => pair.Value).Key,
        };
    }

    private static object CutEdgeSession(JsonElement input, JsonElement expected)
    {
        var words = Words(input);
        var duration = Number(input.GetProperty("durationSeconds"));
        var opened = ContextDemoProject.UpgradeToV4(ProjectSerialization.Deserialize(File.ReadAllText(TestStorage.ProjectPath("interview-take.voxclip"))));
        var project = opened with
        {
            SchemaVersion = input.GetProperty("startVersion").GetInt32(),
            Transcript = opened.Transcript! with { Words = words, DurationSeconds = duration },
            Media = opened.Media with { Source = opened.Media.Source with { DurationSeconds = duration } },
            Edits = new(0.8, 0.15, [], [], new Dictionary<string, string>(StringComparer.Ordinal), [], null),
        };
        Assert.Equal(input.GetProperty("sampleRate").GetInt32(), project.Media.Source.Audio?.SampleRate);
        var envelopes = new Dictionary<string, AudioEnvelope>(StringComparer.Ordinal) { [project.Media.Source.ContentKey] = Levels(input.GetProperty("envelope")) };
        var original = JsonSerializer.Serialize(project.Edits, ProjectJsonContext.Default.ProjectEdits);
        var expectedSteps = expected.GetProperty("steps").EnumerateArray().ToArray();
        var operations = input.GetProperty("ops").EnumerateArray().ToArray();
        Assert.Equal(operations.Length + 1, expectedSteps.Length);
        var steps = new List<object>();
        for (var index = 0; index < expectedSteps.Length; index++)
        {
            if (index > 0)
            {
                var operation = operations[index - 1];
                Assert.Equal("toggle", operation.GetProperty("op").GetString());
                var next = EditingEngine.ApplyEditing(project, new EditOperation.Toggle(operation.GetProperty("id").GetString()!));
                // The paid scopes held at this commit, when the op names them.
                var freeze = new Dictionary<string, CutEdges.Freeze>(StringComparer.Ordinal) { [project.Media.Source.ContentKey] = FreezeOf(operation) };
                project = CutEdges.Finalize(project, next, envelopes, freeze);
            }
            AssertEdges(expectedSteps[index].GetProperty("cutEdges"), project.Edits.CutEdges, "step " + index + " cutEdges");
            steps.Add(new
            {
                after = expectedSteps[index].GetProperty("after").Clone(), cutWords = project.Edits.CutWordIds,
                cutEdges = project.Edits.CutEdges ?? new Dictionary<string, double>(), schemaVersion = project.SchemaVersion,
                editsEqualInitial = JsonSerializer.Serialize(project.Edits, ProjectJsonContext.Default.ProjectEdits) == original,
            });
        }
        return new { steps };
    }

    /// <summary>A project file with edits.cutEdges: refused, or opened, re-saved at its version and planned with each stored edge.</summary>
    private static object CutEdgeProject(JsonElement input, JsonElement expected)
    {
        var path = Path.Combine(Path.GetDirectoryName(FixtureLoader.SharedRoot)!, input.GetProperty("projectPath").GetString()!);
        var document = JsonNode.Parse(File.ReadAllText(path))!;
        foreach (var set in input.GetProperty("set").EnumerateArray())
            SetPointer(document, set.GetProperty("path").GetString()!, JsonNode.Parse(set.GetProperty("value").GetRawText()));
        if (!expected.GetProperty("valid").GetBoolean())
        {
            Assert.ThrowsAny<VoxClipException>(() => ProjectSerialization.Deserialize(document.ToJsonString()));
            // The refusal is the cut edge rule: the same file without its cut edges opens.
            document["edits"]!.AsObject().Remove("cutEdges");
            ProjectSerialization.Deserialize(document.ToJsonString());
            return new { valid = false, reason = expected.GetProperty("reason").GetString() };
        }
        var project = ProjectSerialization.Deserialize(document.ToJsonString());
        var planned = Planned(project, input, expected);
        if (!input.TryGetProperty("commit", out var commit)) return planned;
        // One commit toggling a word with the paid scopes held, as the editor makes it without levels, then the same checks.
        var next = EditingEngine.ApplyEditing(project, new EditOperation.Toggle(commit.GetProperty("toggle").GetString()!));
        var freeze = new Dictionary<string, CutEdges.Freeze>(StringComparer.Ordinal) { [project.Media.Source.ContentKey] = FreezeOf(commit) };
        var committed = CutEdges.Finalize(project, next, new Dictionary<string, AudioEnvelope>(StringComparer.Ordinal), freeze);
        var after = expected.GetProperty("committed");
        AssertEdges(after.GetProperty("cutEdges"), committed.Edits.CutEdges, "committed cutEdges");
        return planned with { Committed = Planned(committed, input, after) with { CutEdges = committed.Edits.CutEdges ?? new Dictionary<string, double>() } };
    }

    /// <summary>A cut edge project's written version, its full-take plan at each stored edge and, with <c>clip</c>, that clip's plan.</summary>
    private static PlannedProject Planned(Project project, JsonElement input, JsonElement expected)
    {
        var written = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(project)).SchemaVersion;
        var state = EditingEngine.FromProject(project)! with { ActiveClipId = null };
        var plan = EditingEngine.BuildPlan(state, project.Media.Source.DurationSeconds, project.Media.Source.Audio?.SampleRate ?? 48000);
        var boundaries = plan.Cuts.SelectMany(cut => new[] { cut.StartSample, cut.EndSample }).ToHashSet();
        var edgeSamples = expected.GetProperty("edgeSamples").EnumerateArray().Select(sample => sample.GetInt64()).Where(boundaries.Contains).ToArray();
        if (!input.TryGetProperty("clip", out var clip)) return new(written, edgeSamples);
        // That clip's plan, its words outside cut, with the stored edges.
        var duration = project.Media.Source.DurationSeconds;
        var scoped = state with { ActiveClipId = clip.GetString() };
        var clipPlan = EditingEngine.BuildEditPlan(EditingEngine.BuildSegments(scoped, duration), duration, project.Media.Source.Audio?.SampleRate ?? 48000, scoped.PauseKeepSeconds);
        return new(written, edgeSamples) { ClipCuts = Ranges(clipPlan.Cuts) };
    }

    /// <summary>What a cut edge project fixture expects of a project, named as the fixture names it (camel case).</summary>
    private sealed record PlannedProject(int WrittenVersion, long[] EdgeSamples)
    {
        public bool Valid { get; init; } = true;
        public IReadOnlyDictionary<string, double>? CutEdges { get; init; }
        public object? ClipCuts { get; init; }
        public PlannedProject? Committed { get; init; }
    }

    /// <summary>A fixture's <c>freeze</c> (voice ranges and paid scopes), or nothing frozen.</summary>
    private static CutEdges.Freeze FreezeOf(JsonElement owner)
    {
        if (!owner.TryGetProperty("freeze", out var frozen)) return CutEdges.Freeze.None;
        return new(frozen.TryGetProperty("voiceRanges", out var voice) ? voice.EnumerateArray().Select(range => new TimeRange(Number(range[0]), Number(range[1]))).ToArray() : [],
            frozen.TryGetProperty("paidScopes", out var paid) ? paid.EnumerateArray().Select(PaidScopeOf).ToArray() : []);
        // [first, last], with a third element "fullTake" when the scope's work plans the full take; otherwise it plans its clip.
        static CutEdges.PaidScope PaidScopeOf(JsonElement scope) => new(scope[0].GetString()!, scope[1].GetString()!,
            scope.GetArrayLength() > 2 && scope[2].GetString() == "fullTake" ? CutEdges.ScopePlan.FullTake : CutEdges.ScopePlan.Clip);
    }

    /// <summary>levels-v1 (editing fixtures README): every frame at <c>base</c>, then each inclusive run in order, as exact float levels.</summary>
    private static AudioEnvelope Levels(JsonElement envelope)
    {
        Assert.Equal("levels-v1", envelope.GetProperty("generator").GetString());
        var levels = Enumerable.Repeat((float)Number(envelope.GetProperty("base")), envelope.GetProperty("frames").GetInt32()).ToArray();
        foreach (var run in envelope.GetProperty("runs").EnumerateArray())
            for (var frame = run[0].GetInt32(); frame <= run[1].GetInt32(); frame++) levels[frame] = (float)Number(run[2]);
        var rate = envelope.GetProperty("sampleRate").GetInt32();
        return new(rate, Math.Max(1, Round(rate * 0.01)) / rate, levels);
    }

    private static Dictionary<string, double> Edges(JsonElement edges) =>
        edges.EnumerateObject().ToDictionary(pair => pair.Name, pair => Number(pair.Value), StringComparer.Ordinal);

    /// <summary>The stored keys equal the expected ones exactly, with no extra key.</summary>
    private static void AssertEdges(JsonElement expected, IReadOnlyDictionary<string, double>? actual, string label)
    {
        var want = Edges(expected).OrderBy(pair => pair.Key, StringComparer.Ordinal).ToArray();
        var have = (actual ?? new Dictionary<string, double>()).OrderBy(pair => pair.Key, StringComparer.Ordinal).ToArray();
        Assert.True(want.SequenceEqual(have), label + ": " + string.Join(", ", have) + " != " + string.Join(", ", want));
    }

    /// <summary><paramref name="value"/> at the JSON pointer <paramref name="path"/> (no escapes).</summary>
    private static void SetPointer(JsonNode root, string path, JsonNode? value)
    {
        var parts = path.Split('/', StringSplitOptions.RemoveEmptyEntries);
        var node = root;
        foreach (var part in parts[..^1]) node = node is JsonArray array ? array[int.Parse(part)]! : node[part]!;
        if (node is JsonArray list) list[int.Parse(parts[^1])] = value;
        else node.AsObject()[parts[^1]] = value;
    }

    private static async Task<object> ContentKeys(JsonElement input)
    {
        var directory = Directory.CreateTempSubdirectory("voxclip-content-key-");
        try
        {
            var keys = new List<string>();
            foreach (var size in input.GetProperty("sizes").EnumerateArray())
            {
                var data = new byte[size.GetInt32()];
                for (var index = 0; index < data.Length; index++) data[index] = (byte)((index * 31 + 7) % 251);
                var path = Path.Combine(directory.FullName, "source.bin");
                await File.WriteAllBytesAsync(path, data);
                keys.Add(await new ProjectStore().ComputeContentKeyAsync(path, null, CancellationToken.None));
            }
            return new { contentKeys = keys };
        }
        finally { directory.Delete(true); }
    }

    internal static EditState State(IReadOnlyList<TimedWord> words, double duration = 10, bool refined = true)
        => new(new TranscriptModel(1, words, "en", null, duration, new(TranscriptEngine.Elevenlabs, "scribe_v2", null, "fixture", null), true, refined, 1, new string('0', 64), DateTimeOffset.UnixEpoch),
            EditingAlgorithms.DetectPauses(words, refined ? 0.8 : 1), refined ? 0.8 : 1, 0.15, new HashSet<string>(StringComparer.Ordinal), new HashSet<string>(StringComparer.Ordinal), new Dictionary<string, string>(StringComparer.Ordinal), [], null);

    internal static TimedWord Word(string id, string text, double start, double end, WordKind kind = WordKind.Word) => new(id, text, kind, start, end, start, end, null, null, TimingSource.Native);

    private static TimedWord[] Words(JsonElement input) => input.GetProperty("words").EnumerateArray().Select((word, index) => Word(
        word.TryGetProperty("id", out var id) ? id.GetString()! : "w" + index,
        word.TryGetProperty("text", out var text) ? text.GetString()! : word.TryGetProperty("word", out text) ? text.GetString()! : "word",
        Number(word.GetProperty("start")), Number(word.GetProperty("end")), Kind(word))).ToArray();

    private static RawWord[] RawWords(JsonElement array) => array.EnumerateArray().Select(word => new RawWord(
        word.TryGetProperty("text", out var text) ? text.GetString()! : word.GetProperty("word").GetString()!,
        OptionalNumber(word, "start"), OptionalNumber(word, "end"), OptionalNumber(word, "conf"), word.TryGetProperty("speaker", out var speaker) ? speaker.GetString() : null, Kind(word))).ToArray();

    private static EditSegment[] Segments(JsonElement input) => input.GetProperty("segments").EnumerateArray().Select(segment => new EditSegment(segment.GetProperty("id").GetString()!,
        segment.GetProperty("kind").GetString() switch { "word" => EditSegmentKind.Word, "pause" => EditSegmentKind.Pause, "range" => EditSegmentKind.Range, _ => throw new InvalidOperationException() },
        segment.TryGetProperty("wordKind", out var wordKind) ? WordKindValue(wordKind.GetString()) : null,
        segment.TryGetProperty("text", out var text) ? text.GetString() : null, Number(segment.GetProperty("start")), Number(segment.GetProperty("end")), segment.GetProperty("cut").GetBoolean())
        { CutStart = OptionalNumber(segment, "cutStart"), CutEnd = OptionalNumber(segment, "cutEnd") }).ToArray();

    private static WordKind Kind(JsonElement word) => word.TryGetProperty("kind", out var kind) ? WordKindValue(kind.GetString()) : WordKind.Word;
    private static WordKind WordKindValue(string? kind) => kind switch { "event" => WordKind.Event, "unlabeledSpeech" => WordKind.UnlabeledSpeech, _ => WordKind.Word };
    private static TimingSource Timing(string timing) => timing switch { "native" => TimingSource.Native, "dtw" => TimingSource.Dtw, "runGrouped" => TimingSource.RunGrouped, "tokenGrouped" => TimingSource.TokenGrouped, _ => throw new InvalidOperationException() };
    private static double? OptionalNumber(JsonElement item, string key) => item.TryGetProperty(key, out var value) && value.ValueKind != JsonValueKind.Null ? Number(value) : null;
    private static double Number(JsonElement value) => value.Deserialize<double>(JsonOptions);
    private static double Round(double value) { var floor = Math.Floor(value); return value - floor >= 0.5 ? floor + 1 : floor; }
    private static long Clamp(double time, double rate, long total) => (long)Math.Min(total, Math.Max(0, Round(time * rate)));
    private static long[][] Ranges(IReadOnlyList<MediaInterval> intervals) => intervals.Select(interval => new[] { interval.StartSample, interval.EndSample }).ToArray();

    private static AudioEnvelope Audio(JsonElement audio)
    {
        Assert.Equal("vox-take-v1", audio.GetProperty("generator").GetString());
        var rate = audio.GetProperty("sampleRate").GetInt32();
        var samples = new float[(int)(Number(audio.GetProperty("seconds")) * rate)];
        double seed = 7;
        double Noise() { seed = seed * 16807 % 2147483647; return seed / 2147483647 * 2 - 1; }
        for (var sample = 0; sample < samples.Length; sample++) samples[sample] = (float)(0.002 * Noise());
        foreach (var section in audio.GetProperty("sections").EnumerateArray())
            for (var sample = (int)Round(Number(section[0]) * rate); sample < (int)Round(Number(section[1]) * rate); sample++)
            {
                var value = section[2].GetString() == "vowel" ? 0.5 * Math.Sin(2 * Math.PI * 180 * sample / rate) : 0.1 * Noise();
                if (sample < samples.Length) samples[sample] = (float)value;
            }
        var builder = new AudioEnvelopeBuilder(rate, 1);
        var chunks = new[] { 1, 3, 17, 257, 1025 };
        var offset = 0;
        var chunk = 0;
        while (offset < samples.Length)
        {
            var count = Math.Min(chunks[chunk++ % chunks.Length], samples.Length - offset);
            builder.Append(samples.AsSpan(offset, count));
            offset += count;
        }
        return builder.Finish();
    }

    private static void Compare(JsonElement expected, JsonElement actual, double tolerance, string path = "$")
    {
        if (expected.ValueKind == JsonValueKind.Object)
        {
            Assert.Equal(JsonValueKind.Object, actual.ValueKind);
            foreach (var property in expected.EnumerateObject())
            {
                if (property.Name == "tolerance") continue;
                Assert.True(actual.TryGetProperty(property.Name, out var child), path + "." + property.Name + " is missing");
                Compare(property.Value, child, tolerance, path + "." + property.Name);
            }
        }
        else if (expected.ValueKind == JsonValueKind.Array)
        {
            Assert.Equal(JsonValueKind.Array, actual.ValueKind);
            Assert.True(expected.GetArrayLength() == actual.GetArrayLength(), path + " array length differs: " + actual.GetArrayLength() + " != " + expected.GetArrayLength());
            for (var index = 0; index < expected.GetArrayLength(); index++) Compare(expected[index], actual[index], tolerance, path + "[" + index + "]");
        }
        else if (expected.ValueKind == JsonValueKind.Number)
        {
            Assert.Equal(JsonValueKind.Number, actual.ValueKind);
            var exact = path.EndsWith(".rawStart", StringComparison.Ordinal) || path.EndsWith(".rawEnd", StringComparison.Ordinal) || path.Contains("Sample", StringComparison.Ordinal) || path.Contains(".kept[", StringComparison.Ordinal) || path.Contains(".cuts[", StringComparison.Ordinal);
            if (exact && expected.TryGetInt64(out var integer))
            {
                Assert.Equal(integer, actual.GetInt64());
                return;
            }
            var distance = Math.Abs(expected.GetDouble() - actual.GetDouble());
            Assert.True(distance <= (exact ? 0 : tolerance), path + ": " + actual.GetRawText() + " != " + expected.GetRawText());
        }
        else Assert.True(expected.GetRawText() == actual.GetRawText() || expected.ValueKind == JsonValueKind.String && actual.ValueKind == JsonValueKind.String && expected.GetString() == actual.GetString(), path + ": " + actual.GetRawText() + " != " + expected.GetRawText());
    }
}
