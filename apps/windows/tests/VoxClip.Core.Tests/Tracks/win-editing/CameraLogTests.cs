using System.Numerics;
using System.Text.Json;
using VoxClip.Core.Domain.Clips;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class CameraLogTests
{
    private sealed record Detection(string? Transfer, string? Primaries, string? Profile, string? Expected);
    private sealed record Conversion(float[] Encoded, float[] Display);
    private sealed record Cases(Detection[] Detection, Conversion[] Conversion);

    private static Cases Vectors() => JsonSerializer.Deserialize<Cases>(
        FixtureLoader.ReadText("fixtures/looks/camera-log-cases.json"), new JsonSerializerOptions(JsonSerializerDefaults.Web))!;

    [Fact]
    public void DetectsOnlyExplicitCameraProfiles()
    {
        foreach (var row in Vectors().Detection)
            Assert.Equal(row.Expected, CameraLog.Detect(row.Transfer, row.Primaries, row.Profile));
    }

    [Fact]
    public void ConvertsAppleLogToRec709Display()
    {
        foreach (var row in Vectors().Conversion)
        {
            var actual = CameraLog.AppleLogToDisplay(new Vector3(row.Encoded[0], row.Encoded[1], row.Encoded[2]));
            Assert.True(Vector3.Distance(actual, new Vector3(row.Display[0], row.Display[1], row.Display[2])) < 0.00005f);
        }
    }
}
