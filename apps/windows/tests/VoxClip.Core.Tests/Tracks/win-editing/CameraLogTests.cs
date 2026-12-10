using System.Numerics;
using System.Text.Json;
using VoxClip.Core.Domain.Clips;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class CameraLogTests
{
    [Fact]
    public void NamesTheSavedDLogMDefaultButNotTheSameLutAssignedManually()
    {
        var lut = "lut" + new string('a', 37);
        Assert.Equal("D-Log M → Rec.709", RecordingLogChoice.DisplayLabel(null, "d-log-m", lut));
        Assert.Equal("D-Log M → Rec.709", RecordingLogChoice.DisplayLabel("d-log-m", null, lut));
        Assert.Equal("LUT → Rec.709", RecordingLogChoice.DisplayLabel(lut, "d-log-m", lut));
    }

    [Fact]
    public void RecordingChoicesRoundTripAndOverrideDetection()
    {
        var extensions = RecordingLogChoice.Setting("none", "first", new Dictionary<string, JsonElement> { ["other"] = JsonSerializer.SerializeToElement(true) });
        var saved = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(JsonSerializer.Serialize(extensions))!;
        var choices = RecordingLogChoice.Read(saved);
        Assert.True(saved["other"].GetBoolean());
        Assert.Null(RecordingLogChoice.Resolve(choices.GetValueOrDefault("first"), "apple-log", null));
        Assert.Equal("apple-log", RecordingLogChoice.Resolve(choices.GetValueOrDefault("second"), "apple-log", null));
        var lut = "lut" + new string('a', 37);
        Assert.Equal(lut, RecordingLogChoice.Resolve("d-log-m", null, lut));
        Assert.Null(RecordingLogChoice.Resolve(null, "d-log-m", null));
    }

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
