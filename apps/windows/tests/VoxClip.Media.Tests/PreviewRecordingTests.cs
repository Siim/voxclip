using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Shared;
using VoxClip.Media.Ffmpeg;
using VoxClip.Media.Pipeline;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Media.Tests;

[Trait("Category", "RequiresFFmpeg")]
public sealed class PreviewRecordingTests
{
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ExactEndPreviewKeepsTheLastRecordingsRotation(bool useFrameLeases)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        timeout.CancelAfter(TimeSpan.FromSeconds(20));
        var ct = timeout.Token;
        var snapshot = await Snapshot(ct);
        await using var preview = new PreviewEngine(useFrameLeases);
        await preview.LoadAsync(snapshot, null, ct);
        await preview.SeekAsync(snapshot.Timeline.Duration, true, ct);

        if (useFrameLeases)
        {
            await using var frames = preview.ReadFrameLeasesAsync(ct).GetAsyncEnumerator(ct);
            Assert.True(await frames.MoveNextAsync());
            using var lease = frames.Current;
            Assert.Equal(snapshot.Timeline.Duration, lease.Frame.EditedPts);
            AssertUpright(lease.Frame.Buffer);
        }
        else
        {
            await using var frames = preview.ReadFramesAsync(ct).GetAsyncEnumerator(ct);
            Assert.True(await frames.MoveNextAsync());
            Assert.Equal(snapshot.Timeline.Duration, frames.Current.EditedPts);
            AssertUpright(frames.Current.Buffer);
        }
    }

    [Fact]
    public async Task StillAtExactEndKeepsTheLastRecordingsRotation()
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        timeout.CancelAfter(TimeSpan.FromSeconds(20));
        var ct = timeout.Token;
        var snapshot = await Snapshot(ct);
        await using var preview = new PreviewEngine();
        await preview.LoadAsync(snapshot, null, ct);
        await preview.SeekAsync(snapshot.Timeline.Duration, true, ct);

        AssertUpright(await preview.StillBeforeGradeAsync(ct));
    }

    private static async Task<ComposeSnapshot> Snapshot(CancellationToken ct)
    {
        await NativeTest.RequireAsync();
        var directory = Path.Combine(FixtureLoader.SharedRoot, "fixtures", "media");
        var probe = new FfmpegMediaProbe();
        var primary = await probe.ProbeAsync(Path.Combine(directory, "recording-0007.mp4"), ct);
        var companion = await probe.ProbeAsync(Path.Combine(directory, "recording-0010.mp4"), ct);
        Assert.Equal(0, primary.Video!.RotationDegrees);
        Assert.Equal(90, companion.Video!.RotationDegrees);
        const long rate = 48_000;
        var first = new RecordingRenderSource("primary", "0007", primary.Path, 0, 6 * rate, 0, primary.Video.RotationDegrees);
        var last = new RecordingRenderSource("companion", "0010", companion.Path, 7 * rate, 6 * rate, 0, companion.Video.RotationDegrees);
        var plan = TestPlan.FromKept(rate, 13 * rate, [new(0, rate), new(12 * rate, 13 * rate)]);
        return new(primary, plan, null, new(new(256, 144), 30, 1_000_000)) { SpanSources = [first, last] };
    }

    private static void AssertUpright(PixelBuffer buffer)
    {
        var pixels = buffer.Pixels.Span;
        Assert.InRange(pixels[27 * buffer.Stride + 128 * 4 + 1], 220, 255);
        Assert.InRange(pixels[72 * buffer.Stride + 128 * 4 + 1], 0, 40);
    }
}
