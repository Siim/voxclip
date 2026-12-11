using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.LLM;
using VoxClip.Media.Pipeline;

namespace VoxClip.Media.Frames;

/// <summary>A restored mark's picture straight from its recording (ADR-R48): the upright source frame at the mark's
/// <see cref="AgentAim.SourceSeconds"/>, with the source-space mark drawn on it. It reads neither the viewer nor its playback,
/// so it serves a mark on another clip or while the preview plays.</summary>
public static class MarkedSourceFrame
{
    /// <summary>The marked JPEG, at most 320 px on its long edge, labelled with the mark's edited time; null without a shape,
    /// a source frame or a time.</summary>
    public static LlmImage? Image(string recording, AgentAim aim, CancellationToken ct)
    {
        if (aim is not { Shape: { } shape, SourceSeconds: { } source, Seconds: { } seconds }) return null;
        using var reader = FfmpegFrameDecoder.OpenLocalQuickTime(recording, 640, ct);
        var jpeg = FrameJpeg.Encode(reader.Read(source, ct).Pixels, 320, FrameJpeg.Quality, shape);
        return FrameJpeg.Size(jpeg) is { } size
            ? new($"Marked frame at {AgentAim.Time(seconds)}", "image/jpeg", jpeg, size.Width, size.Height) : null;
    }
}
