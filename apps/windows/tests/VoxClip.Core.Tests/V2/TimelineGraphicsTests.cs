using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.V2;

/// <summary>The timeline's graphics (issue #136, doc/design.md §5.2) from the shared vectors the Swift
/// <c>TimelineGraphicsTests</c> read too: default lanes, join steps and ramps, join text, closed-cut
/// seams, hatch spans and the hit-target floor.</summary>
public sealed class TimelineGraphicsTests
{
    private static JsonNode Vectors() => JsonNode.Parse(FixtureLoader.ReadText("fixtures/timeline-graphics/timeline-graphics.json"))!;

    private static HashSet<TimelineLane> Lanes(JsonNode? names) =>
        names!.AsArray().Select(name => Enum.Parse<TimelineLane>(name!.GetValue<string>())).ToHashSet();

    private static JoinTransition? Transition(JsonNode? value) => value?.GetValue<string>() switch
    {
        null => null,
        "dissolve" => JoinTransition.Dissolve,
        "dipBlack" => JoinTransition.DipBlack,
        "dipWhite" => JoinTransition.DipWhite,
        "push" => JoinTransition.Push,
        "whip" => JoinTransition.Whip,
        _ => JoinTransition.Cut
    };

    [Fact]
    public void DefaultLanesAreWordsPartsAndVoiceUntilAllTracks()
    {
        var vectors = Vectors();
        Assert.Equal(vectors["defaultLanes"]!.AsArray().Select(name => name!.GetValue<string>()), TimelineGraphics.DefaultLanes.Select(lane => lane.ToString()));
        foreach (var item in vectors["lanes"]!.AsArray())
        {
            var collapsed = TimelineGraphics.CollapsedLanes(item!["allTracks"]!.GetValue<bool>(), Lanes(item["keep"]));
            Assert.True(Lanes(item["collapsed"]).SetEquals(collapsed), item.ToJsonString());
        }
    }

    [Fact]
    public void JoinsStepTheVoiceByTheOffsetAndRampOverTheDuration()
    {
        var vectors = Vectors();
        var origin = vectors["scale"]!["origin"]!.GetValue<double>();
        var pointsPerSecond = vectors["scale"]!["pointsPerSecond"]!.GetValue<double>();
        foreach (var item in vectors["joins"]!.AsArray())
        {
            var position = item!["position"]!.GetValue<int>();
            var part = new ClipPart($"p{position}", "a", "b", Transition: Transition(item["transition"]),
                TransitionSeconds: item["transitionSeconds"]?.GetValue<double>(), AudioOffsetSeconds: item["audioOffsetSeconds"]?.GetValue<double>());
            var join = new TimelineJoinGraphic(part, position, item["edit"]!.GetValue<double>());
            var x = join.Xs(origin, pointsPerSecond);
            var label = item["label"]!.GetValue<string>();
            Assert.True(Math.Abs(x.Picture - item["pictureX"]!.GetValue<double>()) < 1e-9, label);
            Assert.True(Math.Abs(x.Voice - item["voiceX"]!.GetValue<double>()) < 1e-9, label);
            if (item["ramp"] is JsonArray ramp)
            {
                Assert.NotNull(x.Ramp);
                Assert.True(Math.Abs(x.Ramp.Value.Start - ramp[0]!.GetValue<double>()) < 1e-9 && Math.Abs(x.Ramp.Value.End - ramp[1]!.GetValue<double>()) < 1e-9, label);
            }
            else Assert.Null(x.Ramp);
            Assert.Equal(label, join.Label);
            Assert.Equal(item["row"]!.GetValue<string>(), join.RowLabel);
            Assert.Equal(item["spoken"]!.GetValue<string>(), join.AccessibilityLabel);
        }
    }

    /// <summary>G11: a fully removed part makes no join, first, middle or last; joins come only from adjacent kept
    /// parts.</summary>
    [Fact]
    public void OnlyAdjacentKeptPartsJoin()
    {
        var vectors = Vectors()["storyJoins"]!;
        var parts = vectors["parts"]!.AsArray().Select((part, index) => new ClipPart($"p{index}", $"a{index}", $"b{index}",
            Transition: Transition(part!["transition"]), TransitionSeconds: part["transitionSeconds"]?.GetValue<double>(),
            AudioOffsetSeconds: part["audioOffsetSeconds"]?.GetValue<double>())).ToArray();
        foreach (var item in vectors["cases"]!.AsArray())
        {
            var name = item!["name"]!.GetValue<string>();
            var kept = item["kept"]!.AsArray().Select(pair => ((int)pair![0]!.GetValue<double>(), pair[1]!.GetValue<double>())).ToArray();
            var joins = TimelineGraphics.Joins(parts, kept);
            var expected = item["joins"]!.AsArray();
            Assert.True(expected.Select(pair => (int)pair![0]!.GetValue<double>()).SequenceEqual(joins.Select(join => join.Position)), name);
            Assert.True(expected.Select(pair => pair![1]!.GetValue<double>()).SequenceEqual(joins.Select(join => join.PictureTime)), name);
            Assert.All(joins, join => Assert.Equal(parts[join.Position].AudioOffsetSeconds ?? 0, join.AudioOffset));
        }
    }

    /// <summary>G18: one rule picks the seams a lane draws and a double-click restores: in view first, then 4 epx
    /// apart.</summary>
    [Fact]
    public void DenseSeamsDrawAndRestoreOnlyTheCutTheyName()
    {
        var dense = Vectors()["denseSeams"]!;
        var kept = dense["kept"]!.AsArray().Select(pair => new MediaInterval(pair![0]!.GetValue<long>(), pair[1]!.GetValue<long>())).ToArray();
        var plan = new EditPlan(dense["sampleRate"]!.GetValue<double>(), 1000, [], kept, kept.Sum(interval => interval.EndSample - interval.StartSample), []);
        var marks = TimelineGraphics.SeamMarks(new TimelinePieces(new RenderTimeline.Legacy(plan)), dense["origin"]!.GetValue<double>(),
            dense["pointsPerSecond"]!.GetValue<double>(), dense["width"]!.GetValue<double>());
        var expected = dense["expected"]!.AsArray();
        Assert.Equal(expected.Count, marks.Count);
        for (var index = 0; index < marks.Count; index++)
        {
            var item = expected[index]!;
            Assert.True(Math.Abs(marks[index].Cut.Time - item["time"]!.GetValue<double>()) < 1e-9, item.ToJsonString());
            Assert.True(Math.Abs(marks[index].X - item["x"]!.GetValue<double>()) < 1e-9, item.ToJsonString());
            Assert.True(Math.Abs(marks[index].Cut.RemovedSeconds - item["removed"]!.GetValue<double>()) < 1e-9, item.ToJsonString());
            Assert.Equal(item["hidden"]!.GetValue<int>(), marks[index].Hidden);
            Assert.Equal(item["spoken"]!.GetValue<string>(), marks[index].AccessibilityLabel);
        }
        foreach (var hit in dense["hits"]!.AsArray())
        {
            var mark = TimelineGraphics.SeamMark(hit!["x"]!.GetValue<double>(), marks, dense["reach"]!.GetValue<double>());
            if (hit["time"] is null) Assert.Null(mark);
            else Assert.True(mark is { } found && Math.Abs(found.Cut.Time - hit["time"]!.GetValue<double>()) < 1e-9, hit.ToJsonString());
        }
    }

    /// <summary>G12: a gap between recordings holds no take, so no removed range covers it.</summary>
    [Fact]
    public void GuardGapsAreNeverRemovedTake()
    {
        var vectors = Vectors()["guardGaps"]!;
        static TimeRange[] Ranges(JsonNode? node) => node!.AsArray().Select(pair => new TimeRange(pair![0]!.GetValue<double>(), pair[1]!.GetValue<double>())).ToArray();
        Assert.Equal(Ranges(vectors["expected"]), TimelineGraphics.Removed(Ranges(vectors["removed"]), Ranges(vectors["gaps"])));
    }

    /// <summary>G3 and G9: join controls never overlap; a crowded one takes its short text or the next line.</summary>
    [Fact]
    public void JoinControlsTakeTheFirstLineTheyClear()
    {
        var row = Vectors()["joinRow"]!;
        var laneWidth = row["laneWidth"]!.GetValue<double>();
        var controls = row["controls"]!.AsArray().Select(control => new TimelineJoinControl(control!["centre"]!.GetValue<double>(),
            control["width"]!.GetValue<double>(), control["short"]!.GetValue<double>())).ToArray();
        var slots = TimelineGraphics.JoinRow(controls, laneWidth);
        var expected = row["expected"]!.AsArray().Select(slot => new TimelineJoinSlot(slot!["left"]!.GetValue<double>(), slot["width"]!.GetValue<double>(),
            slot["line"]!.GetValue<int>(), slot["short"]!.GetValue<bool>())).ToArray();
        Assert.Equal(expected, slots);
        for (var index = 0; index < slots.Count; index++)
        {
            for (var other = 0; other < index; other++)
                if (slots[other].Line == slots[index].Line)
                    Assert.True(slots[other].Left + slots[other].Width + TimelineGraphics.JoinGap <= slots[index].Left
                        || slots[index].Left + slots[index].Width <= slots[other].Left);
            Assert.True(slots[index].Left >= 0 && slots[index].Left + slots[index].Width <= laneWidth && slots[index].Width >= TimelineGraphics.MinimumHitTarget);
        }
    }

    /// <summary>G10: whole templates, so a translation can reorder a sentence, and seconds in the user's culture.</summary>
    [Fact]
    public void SpeechFollowsTheCultureAndItsTemplates()
    {
        var comma = Vectors()["commaDecimal"]!;
        var culture = (System.Globalization.CultureInfo)System.Globalization.CultureInfo.InvariantCulture.Clone();
        culture.NumberFormat.NumberDecimalSeparator = ",";
        foreach (var pair in comma["seconds"]!.AsArray())
            Assert.Equal(pair![1]!.GetValue<string>(), TimelineGraphics.Seconds(pair[0]!.GetValue<double>(), culture));
        var join = new TimelineJoinGraphic(new ClipPart("p1", "a", "b", AudioOffsetSeconds: -.4), 1, 6);
        var speech = new TimelineSpeech(TimelineSpeech.EnglishTemplates, value => TimelineGraphics.Seconds(value, culture));
        Assert.Equal(comma["spoken"]!.GetValue<string>(), join.Spoken(speech));
        var templates = new Dictionary<TimelineSpeechKey, string>(TimelineSpeech.EnglishTemplates) { [TimelineSpeechKey.SpokenJ] = "Part {part}: J {offset}" };
        Assert.Equal("Part 2: J 0,4 s", join.Spoken(speech with { Templates = templates }));
    }

    [Fact]
    public void ClosedCutsAreSeamsThatSayWhatTheyRemoved()
    {
        var seams = Vectors()["seams"]!;
        var kept = seams["kept"]!.AsArray().Select(pair => new MediaInterval(pair![0]!.GetValue<long>(), pair[1]!.GetValue<long>())).ToArray();
        var plan = new EditPlan(seams["sampleRate"]!.GetValue<double>(), 1000, [], kept, kept.Sum(interval => interval.EndSample - interval.StartSample), [])
            { PartSeams = seams["partSeams"]!.AsArray().Select(seam => seam!.GetValue<long>()).ToArray() };
        var cuts = TimelineGraphics.ClosedCuts(new TimelinePieces(new RenderTimeline.Legacy(plan)));
        var expected = seams["expected"]!.AsArray();
        Assert.Equal(expected.Count, cuts.Count);
        for (var index = 0; index < cuts.Count; index++)
        {
            Assert.True(Math.Abs(cuts[index].Time - expected[index]!["time"]!.GetValue<double>()) < 1e-9);
            Assert.True(Math.Abs(cuts[index].RemovedSeconds - expected[index]!["removed"]!.GetValue<double>()) < 1e-9);
            Assert.Equal(expected[index]!["spoken"]!.GetValue<string>(), cuts[index].AccessibilityLabel);
        }
    }

    [Fact]
    public void RemovedRangesHatchOnlyWhatTheLaneShows()
    {
        var vectors = Vectors();
        var removed = vectors["hatch"]!["removed"]!.AsArray().Select(pair => new TimeRange(pair![0]!.GetValue<double>(), pair[1]!.GetValue<double>())).ToArray();
        var spans = TimelineGraphics.HatchSpans(removed, vectors["scale"]!["origin"]!.GetValue<double>(),
            vectors["scale"]!["pointsPerSecond"]!.GetValue<double>(), vectors["hatch"]!["width"]!.GetValue<double>());
        var expected = vectors["hatch"]!["expected"]!.AsArray();
        Assert.Equal(expected.Count, spans.Count);
        for (var index = 0; index < spans.Count; index++)
            Assert.True(Math.Abs(spans[index].Start - expected[index]![0]!.GetValue<double>()) < 1e-9
                && Math.Abs(spans[index].End - expected[index]![1]!.GetValue<double>()) < 1e-9, spans[index].ToString());
    }

    [Fact]
    public void HitTargetsNeverShrinkBelowTheFloor()
    {
        var floor = Vectors()["minimumHitTarget"]!["windows"]!.GetValue<double>();
        Assert.Equal(TimelineGraphics.MinimumHitTarget, floor);
        var narrow = TimelineGraphics.HitSpan(100, 6);
        Assert.Equal(floor, narrow.End - narrow.Start);
        Assert.Equal(100, (narrow.Start + narrow.End) / 2);
        var wide = TimelineGraphics.HitSpan(100, 60);
        Assert.Equal(60, wide.End - wide.Start);
    }
}
