using System.Text.Json;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

/// <summary>The title-over-face note's rules against the Mac's shared vector: the limits, the cover arithmetic and every
/// case's lines, word for word.</summary>
public sealed class TextOverFaceVectorTests
{
    private static ClipEffectRect Rect(JsonElement value) => new(value.GetProperty("x").GetDouble(), value.GetProperty("y").GetDouble(),
        value.GetProperty("width").GetDouble(), value.GetProperty("height").GetDouble());

    private static TextOverFace.Kind Kind(string value) => value switch
    {
        "title" => TextOverFace.Kind.Title,
        "lowerThird" => TextOverFace.Kind.LowerThird,
        "sticker" => TextOverFace.Kind.Sticker,
        "graphic" => TextOverFace.Kind.Graphic,
        "captions" => TextOverFace.Kind.Captions,
        _ => throw new InvalidDataException(value)
    };

    private static TextOverFace.Move Move(string value) => value switch
    {
        "down" => TextOverFace.Move.Down,
        "up" => TextOverFace.Move.Up,
        "otherSide" => TextOverFace.Move.OtherSide,
        "otherCorner" => TextOverFace.Move.OtherCorner,
        _ => throw new InvalidDataException(value)
    };

    [Fact]
    public void LimitsAndCoverMatchTheSharedVector()
    {
        using var fixture = FixtureLoader.ReadJson("fixtures/agent-chat/text-over-face-cases.json");
        var root = fixture.RootElement;
        Assert.Equal(TextOverFace.CoverLimit, root.GetProperty("coverLimit").GetDouble());
        Assert.Equal(TextOverFace.TimeLimit, root.GetProperty("timeLimit").GetDouble());
        var band = root.GetProperty("featureBand");
        Assert.Equal((band.GetProperty("left").GetDouble(), band.GetProperty("right").GetDouble(), band.GetProperty("top").GetDouble(),
            band.GetProperty("bottom").GetDouble()), TextOverFace.FeatureBand);
        foreach (var item in root.GetProperty("featureCases").EnumerateArray())
        {
            var actual = TextOverFace.Features(Rect(item.GetProperty("face")));
            var expected = Rect(item.GetProperty("features"));
            Assert.Equal(expected.X, actual.X, 1e-12);
            Assert.Equal(expected.Y, actual.Y, 1e-12);
            Assert.Equal(expected.Width, actual.Width, 1e-12);
            Assert.Equal(expected.Height, actual.Height, 1e-12);
        }
        foreach (var item in root.GetProperty("covers").EnumerateArray())
            Assert.Equal(item.GetProperty("cover").GetDouble(), TextOverFace.Cover(Rect(item.GetProperty("box")), Rect(item.GetProperty("face"))), 1e-9);
    }

    [Fact]
    public void EveryCaseGivesTheSharedLines()
    {
        using var fixture = FixtureLoader.ReadJson("fixtures/agent-chat/text-over-face-cases.json");
        foreach (var vector in fixture.RootElement.GetProperty("cases").EnumerateArray())
        {
            var items = vector.GetProperty("items").EnumerateArray().Select(item =>
            {
                var kind = Kind(item.GetProperty("kind").GetString()!);
                var key = kind == TextOverFace.Kind.Captions ? TextOverFace.Key.Captions : new TextOverFace.Key(item.GetProperty("id").GetString()!);
                return new TextOverFace.Item(key, kind, item.TryGetProperty("text", out var text) ? text.GetString() : null);
            }).ToArray();
            var samples = vector.GetProperty("samples").EnumerateArray().Select(sample => new TextOverFace.Sample(sample.GetProperty("time").GetDouble(),
                sample.GetProperty("face").ValueKind == JsonValueKind.Null ? null : Rect(sample.GetProperty("face")),
                sample.GetProperty("boxes").EnumerateArray().Select(box => new TextOverFace.Box(
                    box.TryGetProperty("captions", out var captions) && captions.GetBoolean() ? TextOverFace.Key.Captions : new TextOverFace.Key(box.GetProperty("item").GetString()!),
                    Rect(box.GetProperty("rect")),
                    box.TryGetProperty("moves", out var moves)
                        ? moves.EnumerateObject().ToDictionary(move => Move(move.Name), move => Rect(move.Value)) : null)).ToArray())).ToArray();
            var expected = vector.GetProperty("lines").EnumerateArray().Select(line => new TimelineCheck.Line(line.GetProperty("rule").GetString()!,
                line.GetProperty("severity").GetString()!, line.GetProperty("text").GetString()!,
                line.GetProperty("fix").ValueKind == JsonValueKind.Null ? null : line.GetProperty("fix").GetString())).ToArray();
            Assert.True(expected.SequenceEqual(TextOverFace.Lines(items, samples)), vector.GetProperty("name").GetString());
        }
    }
}
