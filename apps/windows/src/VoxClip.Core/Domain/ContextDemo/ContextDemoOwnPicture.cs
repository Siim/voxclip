namespace VoxClip.Core.Domain.ContextDemo;

/// <summary>Where the creator's own picture sits in an output frame: output pixels, top-left origin.</summary>
public readonly record struct ContextDemoOwnPictureFrame(double X, double Y, double Width, double Height);

/// <summary>The creator's own picture, placed on a Mac through Context demo (doc/spec/context-demo.md, "Your own picture"). It is a
/// silent H.264 still on the context-demo asset path under its own reserved v4 locator (Mac <c>ContextDemoOwnPicture</c>), and the
/// renderer shows the whole picture instead of filling the frame with it.</summary>
public static class ContextDemoOwnPicture
{
    /// <summary>The reserved locator: a storage marker, not an app to launch. Schema v4 already allows it as a desktopApp target.</summary>
    public const string Locator = "com.voxclip.picture";

    /// <summary>Whether <paramref name="target"/> is the creator's own picture rather than a recording or a generated illustration.</summary>
    public static bool IsPicture(ContextDemoTarget target) => target.Kind == ContextDemoTargetKind.DesktopApp && target.Locator == Locator;

    /// <summary>The largest rectangle with the picture's shape that fits the output, centred, so the whole picture shows. Shared
    /// vectors: <c>shared/fixtures/context-demo/picture-fit.json</c>.</summary>
    public static ContextDemoOwnPictureFrame Fit(double pictureWidth, double pictureHeight, double outputWidth, double outputHeight)
    {
        if (pictureWidth <= 0 || pictureHeight <= 0 || outputWidth <= 0 || outputHeight <= 0)
            return new(0, 0, outputWidth, outputHeight);
        var scale = Math.Min(outputWidth / pictureWidth, outputHeight / pictureHeight);
        double width = pictureWidth * scale, height = pictureHeight * scale;
        return new((outputWidth - width) / 2, (outputHeight - height) / 2, width, height);
    }
}
