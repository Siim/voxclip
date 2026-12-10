using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Media.Pipeline;

internal sealed record StoryPictureSide(PixelBuffer Frame, string? RecordingKey, int? Rotation, ReframeSettings? Reframe);

internal sealed record StoryPictureFrames(JoinTransition Kind, double Progress, StoryPictureSide Outgoing, StoryPictureSide Incoming)
{
    internal static double Offset(JoinTransition kind, double at) => kind == JoinTransition.Whip
        ? at * at * at * (10 + at * (-15 + at * 6)) : at * at * (3 - 2 * at);

    internal static void Composite(PixelBuffer first, PixelBuffer second, JoinTransition kind, double progress)
    {
        var width = first.Width * 4;
        var dip = kind is JoinTransition.DipBlack or JoinTransition.DipWhite;
        var push = kind is JoinTransition.Push or JoinTransition.Whip;
        var shift = push ? (int)Math.Round(first.Width * Offset(kind, progress), MidpointRounding.AwayFromZero) * 4 : 0;
        var shade = kind == JoinTransition.DipWhite ? 255 : 0;
        for (var y = 0; y < first.Height; y++)
        {
            var row = first.Pixels.Span.Slice(y * first.Stride, width);
            var other = second.Pixels.Span.Slice(y * second.Stride, width);
            if (push)
            {
                row[shift..].CopyTo(row);
                other[..shift].CopyTo(row[(width - shift)..]);
                continue;
            }
            for (var channel = 0; channel < width; channel++)
            {
                if (channel % 4 == 3) continue;
                var sample = dip ? progress < 0.5 ? Mix(row[channel], shade, 2 * progress) : Mix(shade, other[channel], 2 * progress - 1)
                    : Mix(row[channel], other[channel], progress);
                row[channel] = (byte)Math.Round(sample, MidpointRounding.AwayFromZero);
            }
        }
    }

    private static double Mix(int first, int second, double amount) => first + (second - first) * amount;
}
