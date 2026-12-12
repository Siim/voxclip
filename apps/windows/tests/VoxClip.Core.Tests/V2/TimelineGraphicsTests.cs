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
            Assert.Equal(item["spoken"]!.GetValue<string>(), join.AccessibilityLabel);
        }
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
