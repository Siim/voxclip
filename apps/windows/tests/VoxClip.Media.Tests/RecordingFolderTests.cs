using System.Diagnostics;
using VoxClip.Core.Services.Project;
using VoxClip.Media.Pipeline;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Media.Tests;

public sealed class RecordingFolderTests
{
    [Theory]
    [InlineData(50_000, 2_050_000, true)]
    [InlineData(-50_001, 2_000_000, false)]
    [InlineData(0, 1_949_999, false)]
    public void ComparesBothAudioStartAndDuration(long start, long duration, bool matches)
    {
        var original = new RecordingAudioRange(0, 2_000_000);
        Assert.Equal(matches, original.Matches(new(start, duration)));
    }

    [Theory]
    [InlineData(0, 0, 0, 200, 2000, false)]
    [InlineData(0, 0, 0, 0, 1800, false)]
    [InlineData(400, 600, 400, 600, 2000, true)]
    [InlineData(400, 600, 200, 600, 2000, false)]
    [InlineData(400, 600, 200, 400, 2000, true)]
    public async Task MatchesDjiPreviewByFirstAudioOnTheDecodedTimeline(int originalVideoStartMs, int originalAudioStartMs,
        int previewVideoStartMs, int previewAudioStartMs, int previewAudioDurationMs, bool usesPreview)
    {
        await NativeTest.RequireAsync();
        var ct = TestContext.Current.CancellationToken;
        var executable = OperatingSystem.IsWindows() ? "ffmpeg.exe" : "ffmpeg";
        var tools = Environment.GetEnvironmentVariable("VOXCLIP_FFMPEG_DIR");
        var searchPaths = (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries);
        if (!string.IsNullOrEmpty(tools)) searchPaths = [tools, Path.Combine(tools, "..", "bin"), .. searchPaths];
        var ffmpeg = searchPaths.Select(path => Path.Combine(path, executable)).FirstOrDefault(File.Exists);
        NativeTest.Require(ffmpeg is not null, "The DJI timing tests need the FFmpeg test-tools executable.");

        var root = Directory.CreateTempSubdirectory("voxclip-dji-timing-");
        try
        {
            var original = Path.Combine(root.FullName, "DJI_0001.MP4");
            var sidecar = Path.Combine(root.FullName, "DJI_0001.LRF");
            await WriteTimingFixtureAsync(ffmpeg!, original, originalVideoStartMs, originalAudioStartMs, 2000, ct);
            await WriteTimingFixtureAsync(ffmpeg!, sidecar, previewVideoStartMs, previewAudioStartMs, previewAudioDurationMs, ct);

            var probe = new FfmpegMediaProbe();
            var (preview, audioRange) = await probe.ProbeRecordingAsync(sidecar, ct);
            Assert.NotNull(preview.Video);
            Assert.NotNull(audioRange);
            var recording = Assert.Single(await RecordingFolder.ScanAsync(root.FullName, probe, ct));
            Assert.Equal(usesPreview ? sidecar : original, recording.Analysis.Path);
        }
        finally { root.Delete(true); }
    }

    [Theory]
    [InlineData("matching", true)]
    [InlineData("mismatched", false)]
    [InlineData("silent", false)]
    public async Task ListsAndReadsAudioFromUsablePreviewButKeepsOriginalAsProjectMedia(string variant, bool usesPreview)
    {
        await NativeTest.RequireAsync();
        var ct = TestContext.Current.CancellationToken;
        var root = Directory.CreateTempSubdirectory("voxclip-dji-");
        try
        {
            var fixture = Path.Combine(FixtureLoader.SharedRoot, "fixtures", "dji-lrf");
            var source = Directory.CreateDirectory(Path.Combine(root.FullName, "DCIM", "DJI_001")).FullName;
            var original = Path.Combine(source, "DJI_0001.MP4");
            var sidecar = Path.Combine(source, "DJI_0001.lRf");
            File.Copy(Path.Combine(fixture, "DJI_0001.MP4"), original);
            File.Copy(Path.Combine(fixture, variant, "DJI_0001.LRF"), sidecar);

            var recording = Assert.Single(await RecordingFolder.ScanAsync(root.FullName, new FfmpegMediaProbe(), ct));
            Assert.Equal(original, recording.Original.Path);
            Assert.Equal(usesPreview ? sidecar : original, recording.Analysis.Path);
            Assert.Equal(usesPreview ? 160 : 640, recording.Analysis.Video?.Width);
            var audio = await new FfmpegAudioExtractor().ExtractAsync(new(recording.Analysis, "dji", root.FullName), null, ct);
            Assert.InRange(audio.Audio.SampleCount, 31_000, 33_000);

            var projects = new ProjectStore();
            var fingerprint = await RecordingFolder.FingerprintAsync(original, ct);
            var inPlace = await RecordingFolder.PrepareOriginalAsync(recording, fingerprint, null, projects, ct);
            Assert.Equal(original, inPlace.AbsolutePath);
            Assert.Equal(640, inPlace.Video?.Width);
            var destination = Path.Combine(root.FullName, "Received");
            var copied = await RecordingFolder.PrepareOriginalAsync(recording, fingerprint, destination, projects, ct);
            Assert.Equal(copied.AbsolutePath, Assert.Single(Directory.GetFiles(destination)));
            Assert.Equal(".mp4", Path.GetExtension(copied.AbsolutePath));
            Assert.Equal(await File.ReadAllBytesAsync(original, ct), await File.ReadAllBytesAsync(copied.AbsolutePath, ct));
            Assert.Equal(inPlace.ContentKey, copied.ContentKey);
            Assert.Equal(Path.GetFileName(copied.AbsolutePath), copied.RelativePath);
            Assert.Equal(fingerprint, copied.RecordingHash);
        }
        finally { root.Delete(true); }
    }

    private static async Task WriteTimingFixtureAsync(string ffmpeg, string path, int videoStartMs, int audioStartMs, int audioDurationMs,
        CancellationToken ct)
    {
        static string Seconds(int milliseconds) => FormattableString.Invariant($"{milliseconds / 1000.0:0.000}");

        var start = new ProcessStartInfo(ffmpeg) { RedirectStandardError = true, UseShellExecute = false, CreateNoWindow = true };
        foreach (var argument in new[] { "-nostdin", "-v", "error",
            "-itsoffset", Seconds(videoStartMs), "-f", "lavfi", "-i", "color=c=black:s=64x64:r=25:d=2.4",
            "-itsoffset", Seconds(audioStartMs), "-f", "lavfi", "-i", $"sine=frequency=440:sample_rate=48000:duration={Seconds(audioDurationMs)}",
            "-c:v", "mpeg4", "-c:a", "pcm_s16le", "-f", "mp4", path }) start.ArgumentList.Add(argument);
        using var process = Process.Start(start)!;
        var stderr = process.StandardError.ReadToEndAsync(ct);
        try { await process.WaitForExitAsync(ct); }
        catch (OperationCanceledException)
        {
            if (!process.HasExited) process.Kill(entireProcessTree: true);
            await process.WaitForExitAsync(CancellationToken.None);
            throw;
        }
        var error = await stderr;
        Assert.True(process.ExitCode == 0, error);
    }
}
