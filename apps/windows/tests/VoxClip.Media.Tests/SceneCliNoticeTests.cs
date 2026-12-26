using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Scenes;
using VoxClip.Core.Domain.Shared;
using VoxClip.Media.Pipeline;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Media.Tests;

/// <summary>The Windows command line says what its export leaves out (review 4b): a clip whose graphics are on gets the
/// export window's Mac-only line on stderr before the file is written; a clip without graphics, or with them off, gets none.</summary>
public sealed class SceneCliNoticeTests
{
    [Theory]
    [InlineData("clip-main", true, true)]
    [InlineData("clip-main", false, false)]
    [InlineData("clip-two", true, false)]
    public async Task AClipWithGraphicsSaysOnlyTheMacDrawsThem(string clipId, bool enabled, bool said)
    {
        var project = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "scenes", "v11-project.voxclip")));
        var scene = JsonNode.Parse(project.Scenes[0].GetRawText())!;
        scene["enabled"] = enabled;
        project = project with
        {
            Scenes = [JsonSerializer.Deserialize<JsonElement>(scene.ToJsonString())],
            Captions = project.Captions with { StyleId = "off" }
        };
        var directory = Directory.CreateTempSubdirectory("voxclip-scene-cli-").FullName;
        var oldOutput = Console.Out;
        var oldError = Console.Error;
        using var output = new StringWriter();
        using var errors = new StringWriter();
        try
        {
            var input = Path.Combine(directory, "take.voxclip");
            File.WriteAllText(input, ProjectSerialization.Serialize(project));
            var destination = Path.Combine(directory, "out.mp4");
            var source = Path.Combine(directory, "source.mp4");
            File.WriteAllText(source, "opened by the test probe");
            var media = new MediaInfo(source, project.Media.Source.DurationSeconds, project.Media.Source.Video, project.Media.Source.Audio,
                new(1920, 1080), "h264", "aac", false, 0, 1, 0);
            Task<ExportResult> Prepare(ExportJob job, IProgress<ExportProgress>? progress, CancellationToken ct)
            {
                // The line is said before the file is written.
                Assert.Equal(said, errors.ToString().Contains(ProjectScenes.MacOnlyMessage + ".", StringComparison.Ordinal));
                var plan = job.Snapshot.Plan;
                File.WriteAllText(job.OutputPath + ".partial", "prepared video");
                return Task.FromResult(new ExportResult(job.OutputPath, null, plan.Duration, 1080, 1920, 30,
                    (long)Math.Ceiling(plan.Duration * 30), 48_000, plan.OutputSamples, "h264", "test", 0));
            }
            Console.SetOut(output); Console.SetError(errors);
            var exit = await AcceptedCli.RunAsync(["--open", input, "--export", destination, "--style", "off", "--clip", clipId, "--json"],
                TestContext.Current.CancellationToken, (_, _) => Task.FromResult<(Project?, MediaInfo)>((project, media)), Prepare);
            Assert.True(exit == 0, output + "\n" + errors);
            Assert.Equal(said ? 1 : 0, errors.ToString().Split('\n').Count(line => line.TrimEnd() == ProjectScenes.MacOnlyMessage + "."));
            Assert.Equal("prepared video", File.ReadAllText(destination));
        }
        finally { Console.SetOut(oldOutput); Console.SetError(oldError); Directory.Delete(directory, true); }
    }
}
