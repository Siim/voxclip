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
}
