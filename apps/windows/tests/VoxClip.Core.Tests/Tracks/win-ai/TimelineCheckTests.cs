using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.ExportChecks;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Settings;
using VoxClip.Core.Tests.Tracks.ExportChecks;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

[Trait("Track", "win-ai")]
public sealed class TimelineCheckTests
{
    [Fact]
    public void ChecksThePlatformLimitAtRenderedSpeed()
    {
        var cases = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/check-cases.json"))!["cases"]!.AsArray();
        var project = cases.Single(vector => vector!["id"]!.GetValue<string>() == "x-limit")!["project"]!
            .Deserialize(ProjectJsonContext.Default.Project)!;
        const string clipId = "clip-main";
        var faster = ClipControlsProject.SettingSpeed(1.25, clipId, project);

        Assert.DoesNotContain(TimelineCheck.Run(faster, clipId, new(["X"])), line => line.Rule == "platform_length");
    }

    [Fact]
    public void SharedVectors()
    {
        var cases = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/check-cases.json"))!["cases"]!.AsArray();
        var library = CaptionStyleLibrary.Load(FixtureLoader.SharedRoot);
        foreach (var vector in cases)
        {
            const string clipId = "clip-main";
            var id = vector!["id"]!.GetValue<string>();
            var project = vector["project"]!.Deserialize(ProjectJsonContext.Default.Project)!;
            var captions = project.CaptionsFor(clipId);
            var actual = TimelineCheck.Run(project, clipId, new TimelineCheck.Targets(
                vector["targets"]!.AsArray().Select(node => node!.GetValue<string>()).ToArray(), frame => library.Resolve(captions, frame),
                vector["missingMediaKeys"]!.AsArray().Select(node => node!.GetValue<string>()).ToHashSet()));
            var expected = vector["lines"]!.AsArray().Select(node => new TimelineCheck.Line(
                node!["rule"]!.GetValue<string>(), node["severity"]!.GetValue<string>(),
                node["text"]!.GetValue<string>(), node["fix"]?.GetValue<string>())).ToArray();
            Assert.True(actual.SequenceEqual(expected), $"{id}: {string.Join(", ", actual)}");
            if (id == "portrait-caption")
            {
                var fileCases = JsonNode.Parse(FixtureLoader.ReadText("fixtures/export-check/check-cases.json"))!["cases"]!.AsArray();
                var fileCase = fileCases.Single(node => node!["id"]!.GetValue<string>() == "a-caption-in-the-9x16-bottom-band")!;
                var r49 = ExportCheck.Run(ExportCheckReplayTests.Input(fileCase["input"]!));
                Assert.Contains(r49.Results.SelectMany(result => result.Items), item =>
                    item.Kind == ExportCheckItemKind.CaptionBand && item.Band == CaptionSafeZones.Edge.Bottom);
                Assert.Equal("caption_band", Assert.Single(actual).Rule);
            }
        }
    }
}
