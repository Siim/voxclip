using System.Diagnostics;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.Project;
using VoxClip.Media.Audio;
using VoxClip.Media.Ffmpeg;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Media.Tests;

public sealed class HarnessProjectCliTests : IDisposable
{
    private readonly string directory = Directory.CreateTempSubdirectory("voxclip-harness-cli-").FullName;
    private static CancellationToken Token => TestContext.Current.CancellationToken;
    private static string Source => Path.Combine(FixtureLoader.SharedRoot, "fixtures", "media", "fillers-chirp.mp4");
    private static string Cli => Path.GetFullPath(Environment.GetEnvironmentVariable("VOXCLIP_CLI") ?? Path.Combine(NativePipelineTests.TestRoot,
        "..", "..", "src", "VoxClip.Cli", "bin", "Release", "net10.0", "voxclip-cli.dll"));

    [Fact]
    [Trait("Category", "RequiresFFmpeg")]
    public async Task NewUsesCachedTranscriptAndProbedMedia()
    {
        RequireCliFfmpeg();
        var (key, transcript) = await SeedTranscript();
        var output = Path.Combine(directory, "new.voxclip");
        var result = await Run(["new", "--open", Source, "--out", output]);
        Assert.True(result.Exit == 0, result.Stderr);
        Assert.Equal(output, JsonNode.Parse(result.Stdout)!["output"]!.GetValue<string>());
        var project = (await new ProjectStore().LoadAsync(output, Token)).Project;
        Assert.Equal(JsonSerializer.Serialize(transcript, ProjectJsonContext.Default.Transcript),
            JsonSerializer.Serialize(project.Transcript, ProjectJsonContext.Default.Transcript));
        var source = project.Media.Source;
        Assert.Equal(Source, source.AbsolutePath);
        Assert.Equal(key, source.ContentKey);
        Assert.Equal(new FileInfo(Source).Length, source.SizeBytes);
        Assert.True(source.DurationSeconds > 0);
        Assert.NotNull(source.Video);
        Assert.NotNull(source.Audio);
        await File.WriteAllTextAsync(output, "replace me", Token);
        var forced = await Run(["new", "--open", Source, "--out", output, "--force"]);
        Assert.True(forced.Exit == 0, forced.Stderr);
        Assert.NotNull((await new ProjectStore().LoadAsync(output, Token)).Project.Transcript);
    }

    [Fact]
    public async Task NewRefusesOverwriteWithoutForce()
    {
        await SeedTranscript();
        var output = Path.Combine(directory, "existing.voxclip");
        await File.WriteAllTextAsync(output, "leave me alone", Token);
        string[] args = ["new", "--open", Source, "--out", output];
        var result = await Run(args);
        Assert.Equal(3, result.Exit);
        Assert.Contains("--force", result.Stderr, StringComparison.Ordinal);
        Assert.Equal("leave me alone", await File.ReadAllTextAsync(output, Token));
    }

    [Fact]
    public async Task NewWithoutCacheNamesTheTranscribeCommand()
    {
        var output = Path.Combine(directory, "missing.voxclip");
        var result = await Run(["new", "--open", Source, "--out", output]);
        Assert.Equal(3, result.Exit);
        Assert.Contains("No transcript for this video yet", result.Stderr, StringComparison.Ordinal);
        Assert.Contains("voxclip-cli transcribe --open", result.Stderr, StringComparison.Ordinal);
        Assert.False(File.Exists(output));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ApplyMatchesKeepAndReportsPricedWork(bool priced)
    {
        var (project, output, _) = await StageProject();
        var music = priced ? ", \"generateMusic\": \"A quiet instrumental bed\"" : "";
        var input = $$"""{"clipId":"clip-2f1c","reason":"Make the point.","title":"A clearer point"{{music}}}""";
        var proposed = await Run(["propose-timeline", "--project", output], input);
        Assert.True(proposed.Exit == 0, proposed.Stderr);
        var inbox = output + ".proposal.json";
        var pending = await File.ReadAllTextAsync(inbox, Token);
        using var wire = JsonDocument.Parse(pending);
        var kept = HarnessProposal.Read(wire.RootElement).Review(project, FixtureLoader.SharedRoot).Project;
        var result = await Run(["apply-timeline", "--project", output], input);
        Assert.True(result.Exit == 0, result.Stdout + result.Stderr);
        var actual = (await new ProjectStore().LoadAsync(output, Token)).Project;
        Assert.Equal(ProjectSerialization.FrameVersion, actual.SchemaVersion);
        var expectedJson = JsonNode.Parse(ProjectSerialization.SerializeForSave(kept))!.AsObject();
        var actualJson = JsonNode.Parse(ProjectSerialization.SerializeForSave(actual))!.AsObject();
        foreach (var json in new[] { expectedJson, actualJson })
        {
            json.Remove("modifiedAt");
            json.Remove("savedBy");
            json["media"]!["source"]!.AsObject().Remove("relativePath");
        }
        Assert.True(JsonNode.DeepEquals(expectedJson, actualJson), actualJson.ToJsonString());
        Assert.Equal(pending, await File.ReadAllTextAsync(inbox, Token));
        var report = JsonNode.Parse(result.Stdout)!;
        Assert.Equal("clip-2f1c", report["applied"]![0]!["clipId"]!.GetValue<string>());
        var refusals = report["refusals"]!.AsArray();
        if (priced)
        {
            var refusal = Assert.Single(refusals)!;
            Assert.Equal("generateMusic", refusal["kind"]!.GetValue<string>());
            Assert.False(string.IsNullOrWhiteSpace(refusal["reason"]?.GetValue<string>()));
            Assert.True(JsonNode.DeepEquals(actualJson["music"], JsonNode.Parse(ProjectSerialization.Serialize(project))!["music"]));
        }
        else Assert.Empty(refusals);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ApplyWithoutChangesLeavesOriginalBytes(bool priced)
    {
        var (_, output, original) = await StageProject();
        var body = priced ? "\"generateMusic\":\"A quiet instrumental bed\"" : "\"captionStyle\":\"does-not-exist\"";
        var input = $$"""{"clipId":"clip-2f1c","reason":"Make the point.",{{body}}}""";
        var result = await Run(["apply-timeline", "--project", output], input);
        Assert.Equal(3, result.Exit);
        Assert.Equal(original, await File.ReadAllBytesAsync(output, Token));
        Assert.False(File.Exists(output + ".proposal.json"));
        var report = JsonNode.Parse(result.Stdout)!;
        Assert.Empty(report["applied"]!.AsArray());
        var refusal = Assert.Single(report["refusals"]!.AsArray())!;
        if (priced) Assert.Equal("generateMusic", refusal["kind"]!.GetValue<string>());
        else Assert.Equal("Choose a bundled caption style or off.", refusal["reason"]!.GetValue<string>());
    }

    [Fact]
    [Trait("Category", "RequiresFFmpeg")]
    public async Task ApplySavesTheRecordingGainUsedByKeep()
    {
        RequireCliFfmpeg();
        await NativeTest.RequireAsync();
        var media = Path.GetDirectoryName(Source)!;
        var primary = Path.Combine(media, "recording-0007.mp4");
        var companion = Path.Combine(media, "recording-0010.mp4");
        var output = Path.Combine(directory, "primary.voxclip");
        var companionProject = Path.Combine(directory, "companion.voxclip");
        var cache = Path.Combine(directory, "data", "Cache");
        var (_, fixture) = await SeedTranscript();
        var transcript = fixture with
        {
            DurationSeconds = 6,
            Engine = fixture.Engine with { Id = TranscriptEngine.Whispercpp },
            Words = [fixture.Words[0] with { Id = "w1", Text = "Opening", Start = 0.3, End = 1.7, RawStart = null, RawEnd = null },
                fixture.Words[0] with { Id = "w2", Text = "Payoff", Start = 2.3, End = 3.7, RawStart = null, RawEnd = null }],
        };
        var store = new ProjectStore();
        foreach (var (source, destination) in new[] { (primary, output), (companion, companionProject) })
        {
            RecordingTranscriptCache.Write(await store.ComputeContentKeyAsync(source, null, Token), cache, transcript);
            var created = await Run(["new", "--open", source, "--out", destination]);
            Assert.True(created.Exit == 0, created.Stderr);
        }
        var project = ContextDemoProject.UpgradeToV4((await store.LoadAsync(output, Token)).Project);
        var reference = (await store.LoadAsync(companionProject, Token)).Project.Media.Source;
        project = project with { Media = project.Media with { AdditionalSources = [reference] } };
        await store.SaveAsync(project, output, Token);
        var expected = (await RecordingLevelMatch.MatchOnAddAsync(project, new(reference.ContentKey, transcript), store, output, Token)).GainDb;
        Assert.True(expected > 1);

        var input = $$"""{"newClip":{"kind":"story","title":"Opening and payoff"},"reason":"Use both recordings.","edits":[{"op":"useRecording","key":"{{reference.ContentKey}}"}],"parts":[{"startWord":0,"endWord":1},{"startWord":2,"endWord":3}]}""";
        var result = await Run(["apply-timeline", "--project", output], input);
        Assert.True(result.Exit == 0, $"{result.Stderr}\n{result.Stdout}");
        var saved = (await store.LoadAsync(output, Token)).Project;
        Assert.Equal(expected, Assert.Single(saved.Media.SpokenSources!, source => source.SourceKey == reference.ContentKey).GainDb);
    }

    private static void RequireCliFfmpeg()
    {
        var major = FfmpegLoader.LibraryMajors["avformat"];
        var library = OperatingSystem.IsWindows() ? $"avformat-{major}.dll" : OperatingSystem.IsMacOS() ? $"libavformat.{major}.dylib" : $"libavformat.so.{major}";
        NativeTest.Require(File.Exists(Path.Combine(Path.GetDirectoryName(Cli)!, library)), "The CLI needs its app-adjacent FFmpeg 9 LGPL shared libraries to probe the fixture.");
    }

    private async Task<(string Key, Transcript Transcript)> SeedTranscript()
    {
        var key = await new ProjectStore().ComputeContentKeyAsync(Source, null, Token);
        var transcript = JsonSerializer.Deserialize(FixtureLoader.ReadText("fixtures/media/fillers-chirp.transcript.json"),
            ProjectJsonContext.Default.Transcript)!;
        RecordingTranscriptCache.Write(key, Path.Combine(directory, "data", "Cache"), transcript);
        return (key, transcript);
    }

    private async Task<(Project Project, string Path, byte[] Bytes)> StageProject()
    {
        var path = Path.Combine(directory, "fixture.voxclip");
        File.Copy(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "projects", "clip-from-long-take.voxclip"), path);
        return (ProjectSerialization.Deserialize(await File.ReadAllTextAsync(path, Token)), path, await File.ReadAllBytesAsync(path, Token));
    }

    private async Task<(int Exit, string Stdout, string Stderr)> Run(string[] args, string? input = null)
    {
        var cli = Cli;
        Assert.True(File.Exists(cli), $"Built CLI is missing: {cli}");
        var data = Path.Combine(directory, "data");
        var agreement = new WindowsRuntimeAgreement(AcceptedCli.FindNotices(), Path.Combine(data, WindowsRuntimeAgreement.StampFileName));
        var terms = agreement.LoadTerms();
        agreement.Accept(terms, terms.Sha256);
        var managed = cli.EndsWith(".dll", StringComparison.OrdinalIgnoreCase);
        var start = new ProcessStartInfo(managed ? "dotnet" : cli)
        { RedirectStandardOutput = true, RedirectStandardError = true, RedirectStandardInput = true, UseShellExecute = false };
        if (managed) start.ArgumentList.Add(cli);
        foreach (var argument in args) start.ArgumentList.Add(argument);
        start.Environment["VOXCLIP_DATA_DIR"] = data;
        start.Environment["VOXCLIP_SHARED_DIR"] = FixtureLoader.SharedRoot;
        start.Environment["VOXCLIP_NO_KEYCHAIN"] = "1";
        start.Environment["VOXCLIP_LIVE_TESTS"] = "0";
        start.Environment["VOXCLIP_TEST_DOWNLOAD"] = "0";
        foreach (var name in start.Environment.Keys.Where(name => name.StartsWith("VOXCLIP_", StringComparison.Ordinal) &&
                     name.EndsWith("_API_KEY", StringComparison.Ordinal)).ToArray()) start.Environment.Remove(name);
        using var limit = CancellationTokenSource.CreateLinkedTokenSource(Token);
        limit.CancelAfter(TimeSpan.FromSeconds(30));
        using var process = Process.Start(start)!;
        try
        {
            var stdout = process.StandardOutput.ReadToEndAsync(limit.Token);
            var stderr = process.StandardError.ReadToEndAsync(limit.Token);
            if (input is not null) await process.StandardInput.WriteAsync(input.AsMemory(), limit.Token);
            process.StandardInput.Close();
            await process.WaitForExitAsync(limit.Token);
            return (process.ExitCode, await stdout, await stderr);
        }
        finally { if (!process.HasExited) process.Kill(entireProcessTree: true); }
    }

    public void Dispose() => Directory.Delete(directory, recursive: true);
}
