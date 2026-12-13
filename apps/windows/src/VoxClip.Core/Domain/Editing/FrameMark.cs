#pragma warning disable CS1591
using System.Text.Json.Serialization;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Effects;

namespace VoxClip.Core.Domain.Editing;

[JsonConverter(typeof(AgentEnumConverter<FrameMarkKind>))]
public enum FrameMarkKind { Box, Arrow, Scribble }

public readonly record struct FrameMarkPoint(double X, double Y);

public sealed record FrameMark(
    FrameMarkKind Kind,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? X = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? Y = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? W = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? H = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? X1 = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? Y1 = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? X2 = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] double? Y2 = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<FrameMarkPoint>? Points = null)
{
    public const double MinimumBoxEdge = 0.01;
    public const int MaximumPoints = 256;

    /// <summary>Two marks are the same when their kind, numbers and scribble points are, point by point in order, as on Mac:
    /// a scribble decoded again equals the one it was saved from (#114 K1).</summary>
    public bool Equals(FrameMark? other) => other is not null && Kind == other.Kind && X == other.X && Y == other.Y &&
        W == other.W && H == other.H && X1 == other.X1 && Y1 == other.Y1 && X2 == other.X2 && Y2 == other.Y2 &&
        (Points is null ? other.Points is null : other.Points is not null && Points.SequenceEqual(other.Points));

    public override int GetHashCode()
    {
        var hash = new HashCode();
        hash.Add(Kind);
        hash.Add(X);
        hash.Add(Y);
        hash.Add(W);
        hash.Add(H);
        hash.Add(X1);
        hash.Add(Y1);
        hash.Add(X2);
        hash.Add(Y2);
        foreach (var point in Points ?? []) hash.Add(point);
        return hash.ToHashCode();
    }

    public static FrameMark Box(ClipEffectRect rect) => new(FrameMarkKind.Box, rect.X, rect.Y, rect.Width, rect.Height);
    public static FrameMark Arrow(FrameMarkPoint start, FrameMarkPoint end) =>
        new(FrameMarkKind.Arrow, X1: start.X, Y1: start.Y, X2: end.X, Y2: end.Y);
    public static FrameMark Scribble(IReadOnlyList<FrameMarkPoint> points) => new(FrameMarkKind.Scribble, Points: points.ToArray());

    public IReadOnlyList<FrameMarkPoint> Vertices() => Kind switch
    {
        FrameMarkKind.Box when X is { } x && Y is { } y && W is { } width && H is { } height && width >= 0 && height >= 0 =>
            [new(x, y), new(x + width, y + height)],
        FrameMarkKind.Arrow when X1 is { } startX && Y1 is { } startY && X2 is { } endX && Y2 is { } endY =>
            [new(startX, startY), new(endX, endY)],
        FrameMarkKind.Scribble when Points is { Count: >= 2 and <= MaximumPoints } => Points,
        _ => [],
    };

    public ClipEffectRect? Region()
    {
        var points = Vertices();
        if (points.Count < 2 || points.Any(point => !(point.X >= 0 && point.X <= 1 && point.Y >= 0 && point.Y <= 1))) return null;
        var left = points.Min(point => point.X);
        var top = points.Min(point => point.Y);
        var width = points.Max(point => point.X) - left;
        var height = points.Max(point => point.Y) - top;
        // A box's region is its stored size, never the corner difference, so it round-trips exactly (as on Mac).
        if (Kind == FrameMarkKind.Box)
            return W is { } boxWidth && H is { } boxHeight && boxWidth >= MinimumBoxEdge && boxHeight >= MinimumBoxEdge
                ? new(left, top, boxWidth, boxHeight) : null;
        if (width == 0 && height == 0) return null;
        width = Math.Max(width, MinimumBoxEdge);
        height = Math.Max(height, MinimumBoxEdge);
        return new(Math.Min(left, 1 - width), Math.Min(top, 1 - height), width, height);
    }

    public IReadOnlyList<IReadOnlyList<FrameMarkPoint>> Strokes()
    {
        var line = Vertices();
        if (line.Count < 2) return [];
        var start = line[0];
        var end = line[^1];
        if (Kind == FrameMarkKind.Box) return [[start, new(end.X, start.Y), end, new(start.X, end.Y), start]];
        if (Kind == FrameMarkKind.Scribble) return [line];
        var dx = end.X - start.X;
        var dy = end.Y - start.Y;
        var length = Math.Sqrt(dx * dx + dy * dy);
        if (length == 0) return [];
        var scale = Math.Min(0.06, length * 0.4) / length;
        var wingX = dx * scale;
        var wingY = dy * scale;
        return [line, [new(end.X - wingX - wingY / 2, end.Y - wingY + wingX / 2), end,
                       new(end.X - wingX + wingY / 2, end.Y - wingY - wingX / 2)]];
    }

    public FrameMark Map(ProjectClipControls? controls, ClipEffectRect crop) => Transform(controls, crop, inverse: false);
    public FrameMark Unmap(ProjectClipControls? controls, ClipEffectRect crop) => Transform(controls, crop, inverse: true);

    public static ClipEffectRect? RenderedRegion(ClipEffectRect region, ProjectClipControls? controls, ClipEffectRect crop, ClipEffectRect? motion = null)
    {
        if (crop.Width <= 0 || crop.Height <= 0) return null;
        var points = Box(region).Map(controls, crop).Vertices();
        if (points.Count < 2) return null;
        FrameMarkPoint Place(FrameMarkPoint point) => motion is { } window
            ? new((point.X - window.X) / window.Width, (point.Y - window.Y) / window.Height) : point;
        var start = Place(points[0]);
        var end = Place(points[1]);
        var left = Math.Max(0, start.X);
        var top = Math.Max(0, start.Y);
        var right = Math.Min(1, end.X);
        var bottom = Math.Min(1, end.Y);
        return left < right && top < bottom ? new(left, top, right - left, bottom - top) : null;
    }

    public static string TitlePosition(ClipEffectRect region)
    {
        var centerX = region.X + region.Width / 2;
        var centerY = region.Y + region.Height / 2;
        if (centerY < 1d / 3) return centerX < 1d / 3 ? "topLeft" : centerX > 2d / 3 ? "topRight" : "top";
        if (centerY > 2d / 3) return centerX < 1d / 3 ? "bottomLeft" : centerX > 2d / 3 ? "bottomRight" : "bottom";
        return "center";
    }

    private FrameMark Transform(ProjectClipControls? controls, ClipEffectRect crop, bool inverse)
    {
        if (crop.Width <= 0 || crop.Height <= 0) return this;
        var points = Vertices();
        if (points.Count < 2) return this;
        if (Kind == FrameMarkKind.Box && X is { } x && Y is { } y && W is { } width && H is { } height)
        {
            if (inverse) return Box(controls.UnmapRect(new(crop.X + x * crop.Width, crop.Y + y * crop.Height,
                width * crop.Width, height * crop.Height)));
            var rect = controls.MapRect(new(x, y, width, height));
            return Box(new((rect.X - crop.X) / crop.Width, (rect.Y - crop.Y) / crop.Height, rect.Width / crop.Width, rect.Height / crop.Height));
        }
        FrameMarkPoint MapPoint(FrameMarkPoint point)
        {
            if (inverse)
            {
                var framed = (X: crop.X + point.X * crop.Width, Y: crop.Y + point.Y * crop.Height);
                var source = controls?.UnmapAnchor(framed.X, framed.Y) ?? framed;
                return new(source.X, source.Y);
            }
            var shown = controls?.MapAnchor(point.X, point.Y) ?? (point.X, point.Y);
            return new((shown.X - crop.X) / crop.Width, (shown.Y - crop.Y) / crop.Height);
        }
        return Kind == FrameMarkKind.Arrow ? Arrow(MapPoint(points[0]), MapPoint(points[1])) : Scribble(points.Select(MapPoint).ToArray());
    }
}
