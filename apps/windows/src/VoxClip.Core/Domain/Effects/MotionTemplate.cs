using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace VoxClip.Core.Domain.Effects;

/// <summary>A closed set of compositor graphics with bounded, local-only inputs.</summary>
public sealed record MotionTemplate
{
    /// <summary>The shared template identifier.</summary>
    public string Name { get; }
    /// <summary>Display text, or null for a counter.</summary>
    public string? Text { get; }
    /// <summary>The counter's starting value.</summary>
    public int From { get; }
    /// <summary>The counter's final value.</summary>
    public int To { get; }

    /// <summary>An explicit vertical position, or null to use the template default.</summary>
    public string? Position { get; }
    /// <summary>Whether the renderer needs a measured face for this template.</summary>
    public bool UsesFaceSafePlacement => Name != "titleCard" && Position is null;

    private MotionTemplate(string name, string? text = null, int from = 0, int to = 0, string? position = null) =>
        (Name, Text, From, To, Position) = (name, text, from, to, position);

    /// <summary>A frame anchor and an optional constraint in normalized output coordinates.</summary>
    public readonly record struct FramePlacement(string Position, double? FaceTop)
    {
        internal double FaceBottom { get; init; }
        internal ClipEffectRect? Caption { get; init; }

        /// <summary>Move the graphic clear of the face and the active caption band if space permits.</summary>
        public double TopEdge(double top, double height)
        {
            const double gap = 0.02;
            var caption = Caption;
            double? Slot(double start, double end, double preferred)
            {
                double? Fit(double lower, double upper) => lower + height <= upper
                    ? Math.Max(lower, Math.Min(preferred, upper - height)) : null;
                return caption is { } band
                    ? Fit(start, Math.Min(end, band.Y - gap)) ?? Fit(Math.Max(start, band.Y + band.Height + gap), end)
                    : Fit(start, end);
            }
            if (FaceTop is not { } faceTop) return caption is null ? top : Slot(0, 1, top) ?? top;
            return Slot(0, faceTop - gap, top) ?? Slot(FaceBottom + gap, 1, FaceBottom + gap) ?? top;
        }
    }

    /// <summary>Resolve the anchor against proposed placement or a measured face in the oriented source crop.</summary>
    public FramePlacement Placement(ClipEffectRect? crop, ClipEffectRect? face, ClipEffectRect? motionCrop = null, ClipEffectRect? caption = null)
    {
        if (Name == "titleCard") return new("center", null);
        if (Position is { } position) return new(position, null);
        if (crop is { } basis && motionCrop is { } motion)
            crop = new(basis.X + motion.X * basis.Width, basis.Y + motion.Y * basis.Height,
                basis.Width * motion.Width, basis.Height * motion.Height);
        if (crop is not { Width: > 0, Height: > 0 } window || face is not { Height: > 0 } rect ||
            rect.X >= window.X + window.Width || rect.X + rect.Width <= window.X ||
            rect.Y >= window.Y + window.Height || rect.Y + rect.Height <= window.Y) return new("top", null) { Caption = caption };
        return new("top", (rect.Y - window.Y) / window.Height) {
            FaceBottom = (rect.Y + rect.Height - window.Y) / window.Height, Caption = caption
        };
    }

    internal static MotionTemplate? Read(JsonNode value)
    {
        using var document = JsonDocument.Parse(value.ToJsonString());
        return Read(document.RootElement);
    }

    internal static MotionTemplate? Read(JsonElement value, bool stored = false)
    {
        if (value.ValueKind != JsonValueKind.Object || !value.TryGetProperty("name", out var nameValue) ||
            nameValue.ValueKind != JsonValueKind.String || nameValue.GetString() is not { } name) return null;
        var count = value.EnumerateObject().Count();
        string? position = null;
        if (value.TryGetProperty("position", out var rawPosition))
        {
            if (name == "titleCard" || rawPosition.ValueKind != JsonValueKind.String ||
                (position = rawPosition.GetString()) is not ("top" or "center" or "bottom" or "auto")) return null;
            if (position == "auto") position = null;
            count--;
        }
        else if (stored && name != "titleCard") position = name == "kineticCaption" ? "bottom" : "center";
        if (name == "counter")
        {
            if (count != 3 || !value.TryGetProperty("from", out var from) || !value.TryGetProperty("to", out var to) ||
                CounterValue(from) is not { } start || CounterValue(to) is not { } end) return null;
            return new(name, from: start, to: end, position: position);
        }
        if (name is not ("titleCard" or "kineticCaption" or "logoSting") || count != 2 ||
            !value.TryGetProperty("text", out var raw) || raw.ValueKind != JsonValueKind.String || raw.GetString() is not { Length: > 0 } text ||
            text != text.Trim() || text.EnumerateRunes().Count() > (name == "logoSting" ? 24 : 80) ||
            text.EnumerateRunes().Any(rune => Rune.GetUnicodeCategory(rune) is
                UnicodeCategory.Control or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator)) return null;
        return new(name, text, position: position);
    }

    private static int? CounterValue(JsonElement value) => value.ValueKind == JsonValueKind.Number &&
        value.TryGetDouble(out var number) && number is >= -999_999 and <= 999_999 && number == Math.Truncate(number) ? (int)number : null;

    /// <summary>The visible text and pose at a fraction of the source span.</summary>
    public (string Text, double Scale, double Down) Presentation(double progress)
    {
        progress = Math.Clamp(progress, 0, 1);
        switch (Name)
        {
            case "titleCard":
                var remaining = 1 - Math.Min(1, progress / 0.55);
                return (Text!, 1, 0.06 * remaining * remaining);
            case "kineticCaption":
                var words = Text!.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
                var reveal = Math.Min(1, progress / 0.75);
                var count = Math.Max(1, 1 + (int)(reveal * words.Length));
                return (string.Join(' ', words.Take(count)), 1, 0);
            case "logoSting":
                var entrance = Math.Min(1, progress / 0.65);
                var scale = entrance < 0.6 ? 0.64 + 0.46 * entrance / 0.6 : 1.10 - 0.10 * (entrance - 0.6) / 0.4;
                return (Text!, scale, 0);
            default:
                var fraction = Math.Min(1, progress / 0.68);
                var value = (int)Math.Round(From + (To - From) * fraction, MidpointRounding.AwayFromZero);
                return (value.ToString(CultureInfo.InvariantCulture), 1, 0);
        }
    }
}
