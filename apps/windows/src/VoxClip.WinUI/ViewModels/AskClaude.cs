using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.App.ViewModels;

/// <summary>Where Adjust draws an effect's box on the viewer (design §6.8): the rect as filmed, through the open clip's flip and quarter
/// turns (<see cref="ClipControlsRendering.MapRect"/>) and the export's centred crop of the turned picture, so it sits on the rendered
/// effect; a drag maps back (<see cref="ClipControlsRendering.UnmapRect"/>). Twin of the Mac <c>AskClaudeRectOverlay</c>.</summary>
public static class AskClaudeRectGeometry
{
    /// <summary>The open clip's controls, which flip and turn the picture; null on Full Take.</summary>
    public static ProjectClipControls? Controls(Project project) => ClipControlsRendering.Controls(project, project.Edits.ActiveClipId);

    /// <summary>Stage points per unit of picture space: the export crop of the oriented source, turned as the clip turns it.</summary>
    public static (double Width, double Height) PictureScale(Project project, double stageWidth, double stageHeight)
    {
        var video = project.Media.Source.Video;
        var oriented = video is null ? new PixelSize(1920, 1080) : video.RotationDegrees is 90 or 270 ? new PixelSize(video.Height, video.Width) : new PixelSize(video.Width, video.Height);
        var controls = Controls(project);
        var source = controls?.IsQuarterTurn() == true ? new PixelSize(oriented.Height, oriented.Width) : oriented;
        var frame = ClipControlsRendering.OutputSize(oriented, project.Export.Aspect, controls);
        var ratio = frame.Height > 0 ? (double)frame.Width / frame.Height : 16.0 / 9;
        double width = source.Width, height = source.Height;
        var cropWidth = width / height > ratio ? height * ratio : width;
        var cropHeight = width / height > ratio ? height : width / ratio;
        return (stageWidth * width / cropWidth, stageHeight * height / cropHeight);
    }

    /// <summary>The box on a stage of <paramref name="stageWidth"/> × <paramref name="stageHeight"/>, top-left origin; null outside it when <paramref name="clipToStage"/> is true.</summary>
    public static (double X, double Y, double Width, double Height)? Frame(ClipEffectRect filmed, Project project, double stageWidth, double stageHeight, bool clipToStage = true)
    {
        if (stageWidth <= 0 || stageHeight <= 0) return null;
        var rect = Controls(project).MapRect(filmed);
        var scale = PictureScale(project, stageWidth, stageHeight);
        var x = stageWidth / 2 + (rect.X - 0.5) * scale.Width;
        var y = stageHeight / 2 + (rect.Y - 0.5) * scale.Height;
        var width = rect.Width * scale.Width;
        var height = rect.Height * scale.Height;
        return !clipToStage || (x < stageWidth && y < stageHeight && x + width > 0 && y + height > 0) ? (x, y, width, height) : null;
    }

    /// <summary>The rect as filmed after its box is dragged by (<paramref name="dx"/>, <paramref name="dy"/>) stage points, kept inside the frame.</summary>
    public static ClipEffectRect Dragged(ClipEffectRect filmed, double dx, double dy, Project project, double stageWidth, double stageHeight)
    {
        var controls = Controls(project);
        var scale = PictureScale(project, stageWidth, stageHeight);
        if (scale.Width <= 0 || scale.Height <= 0) return filmed;
        var shown = controls.MapRect(filmed);
        shown = AskClaudeValidator.Clamped(shown with { X = shown.X + dx / scale.Width, Y = shown.Y + dy / scale.Height });
        return AskClaudeValidator.Clamped(controls.UnmapRect(shown));
    }

    /// <summary>Corner handles for viewer box resizing.</summary>
    public enum RectCorner { TopLeft, TopRight, BottomLeft, BottomRight }

    /// <summary>The rect as filmed after moving by (<paramref name="horizontal"/>, <paramref name="vertical"/>) in the shown picture orientation.</summary>
    public static ClipEffectRect Moved(ClipEffectRect filmed, double horizontal, double vertical, Project project) =>
        Moved(filmed, horizontal, vertical, project, project.Edits.ActiveClipId);

    /// <summary>The rect as filmed after moving by (<paramref name="horizontal"/>, <paramref name="vertical"/>) in <paramref name="clipId"/>'s picture orientation.</summary>
    public static ClipEffectRect Moved(ClipEffectRect filmed, double horizontal, double vertical, Project project, string? clipId)
    {
        var controls = ClipControlsRendering.Controls(project, clipId);
        var shown = controls.MapRect(filmed);
        shown = AskClaudeValidator.Clamped(shown with { X = shown.X + horizontal, Y = shown.Y + vertical });
        return AskClaudeValidator.Clamped(controls.UnmapRect(shown));
    }

    /// <summary>The rect as filmed after resizing <paramref name="corner"/> by (<paramref name="dx"/>, <paramref name="dy"/>) stage points.</summary>
    public static ClipEffectRect Resized(ClipEffectRect filmed, RectCorner corner, double dx, double dy, Project project, double stageWidth, double stageHeight)
    {
        var controls = Controls(project);
        var scale = PictureScale(project, stageWidth, stageHeight);
        if (scale.Width <= 0 || scale.Height <= 0) return filmed;
        var shown = controls.MapRect(filmed);
        const double minimum = 0.01;
        var left = corner is RectCorner.TopLeft or RectCorner.BottomLeft;
        var top = corner is RectCorner.TopLeft or RectCorner.TopRight;
        var right = shown.X + shown.Width;
        var bottom = shown.Y + shown.Height;
        var x = left ? Math.Min(right - minimum, Math.Max(0, shown.X + dx / scale.Width)) : shown.X;
        var y = top ? Math.Min(bottom - minimum, Math.Max(0, shown.Y + dy / scale.Height)) : shown.Y;
        var endX = left ? right : Math.Max(x + minimum, Math.Min(1, right + dx / scale.Width));
        var endY = top ? bottom : Math.Max(y + minimum, Math.Min(1, bottom + dy / scale.Height));
        var resized = new ClipEffectRect(x, y, endX - x, endY - y);
        return AskClaudeValidator.Clamped(controls.UnmapRect(resized));
    }

    /// <summary>A box scaled about its centre by <paramref name="factor"/>, kept inside the frame.</summary>
    public static ClipEffectRect Scaled(ClipEffectRect rect, double factor) => AskClaudeVision.Grown(rect, factor - 1);
}
