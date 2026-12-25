#pragma warning disable CS1591
using VoxClip.Core.Domain.Effects;

namespace VoxClip.Core.Domain.Editing;

/// <summary><c>check</c>'s note for text over a face (scene plan, package 2, item 3): a title, lower third, sticker, graphic
/// or the captions that cover the eyes or the mouth for a noticeable part of their time. The same rules as the Mac's
/// <c>TextOverFace</c>, replayed from <c>shared/fixtures/agent-chat/text-over-face-cases.json</c>. Only the Mac measures the
/// finished geometry yet, so Windows' check never has samples to give it.</summary>
public static class TextOverFace
{
    /// <summary>A box covering less than this share of the eyes-and-mouth box only touches the face (the chin or the hair).</summary>
    public const double CoverLimit = 0.15;
    /// <summary>The text covers the face in at least this share of the frames sampled while it is on screen.</summary>
    public const double TimeLimit = 0.4;
    /// <summary>Where the eyes and the mouth sit in a face box without landmarks, as fractions of the box.</summary>
    public static readonly (double Left, double Right, double Top, double Bottom) FeatureBand = (0.25, 0.77, 0.24, 0.79);

    /// <summary>What kind of text it is.</summary>
    public enum Kind { Title, LowerThird, Sticker, Graphic, Captions }

    /// <summary>A way the tools can place the text elsewhere, tried in this order.</summary>
    public enum Move { Down, Up, OtherSide, OtherCorner }

    /// <summary>Which text a box is: an effect by its id, or the captions, their own case and never an id, so an effect may be
    /// called anything, <c>captions</c> too.</summary>
    public readonly record struct Key(string? Effect)
    {
        /// <summary>The captions.</summary>
        public static Key Captions => new(null);
    }

    /// <summary>Text that can be on screen in the clip.</summary>
    public sealed record Item(Key Key, Kind Kind, string? Text = null)
    {
        /// <summary>The captions.</summary>
        public static Item Captions => new(Key.Captions, Kind.Captions);
    }

    /// <summary>One text box as drawn in a sampled frame, and where each possible move would draw it.</summary>
    public sealed record Box(Key Key, ClipEffectRect Rect, IReadOnlyDictionary<Move, ClipEffectRect>? Moves = null);

    /// <summary>One sampled frame: seconds into the clip, the eyes and mouth when a face shows, and the text boxes on screen.</summary>
    public sealed record Sample(double Time, ClipEffectRect? Face, IReadOnlyList<Box> Boxes);

    /// <summary>The eyes-and-mouth box inside a face box when the landmarks are missing.</summary>
    public static ClipEffectRect Features(ClipEffectRect face) => new(face.X + face.Width * FeatureBand.Left,
        face.Y + face.Height * FeatureBand.Top, face.Width * (FeatureBand.Right - FeatureBand.Left),
        face.Height * (FeatureBand.Bottom - FeatureBand.Top));

    /// <summary>The share of <paramref name="face"/> that <paramref name="box"/> covers, 0–1.</summary>
    public static double Cover(ClipEffectRect box, ClipEffectRect face)
    {
        var width = Math.Min(box.X + box.Width, face.X + face.Width) - Math.Max(box.X, face.X);
        var height = Math.Min(box.Y + box.Height, face.Y + face.Height) - Math.Max(box.Y, face.Y);
        if (width <= 0 || height <= 0 || face.Width <= 0 || face.Height <= 0) return 0;
        return width * height / (face.Width * face.Height);
    }

    private static bool Covers(ClipEffectRect box, ClipEffectRect face) => Cover(box, face) >= CoverLimit;

    /// <summary>One note per item that covers the face in at least <see cref="TimeLimit"/> of its samples, at the first such
    /// time. The fix is the first move that clears the face in every sample where the text and a face show, and only one a
    /// tool can make: none for a sticker.</summary>
    public static IReadOnlyList<TimelineCheck.Line> Lines(IReadOnlyList<Item> items, IReadOnlyList<Sample> samples)
    {
        List<TimelineCheck.Line> lines = [];
        foreach (var item in items)
        {
            var shown = samples.SelectMany(sample => sample.Boxes.Where(box => box.Key == item.Key).Take(1).Select(box => (sample, box))).ToArray();
            var covered = shown.Where(pair => pair.sample.Face is { } face && Covers(pair.box.Rect, face)).ToArray();
            if (covered.Length == 0 || covered.Length < TimeLimit * shown.Length) continue;
            Move? move = null;
            var faced = shown.Where(pair => pair.sample.Face is not null).ToArray();
            foreach (var candidate in item.Kind == Kind.Sticker ? [] : Enum.GetValues<Move>())
            {
                if (faced.All(pair => pair.box.Moves?.TryGetValue(candidate, out var moved) == true && pair.sample.Face is { } face
                                      && !Covers(moved, face)))
                {
                    move = candidate;
                    break;
                }
            }
            lines.Add(new("text_over_face", "note", Text(item, covered[0].sample.Time), move is { } chosen ? Fix(chosen, item.Kind) : null));
        }
        return lines;
    }

    private static string Noun(Kind kind) => kind switch
    {
        Kind.Title => "title",
        Kind.LowerThird => "lower third",
        Kind.Sticker => "sticker",
        Kind.Graphic => "graphic",
        _ => "captions"
    };

    private static string Text(Item item, double seconds)
    {
        var time = AgentAim.Time(seconds);
        if (item.Kind == Kind.Captions) return $"The captions cover the face at {time}.";
        var named = item.Text is { } text ? $" “{text}”" : "";
        return $"The {Noun(item.Kind)}{named} covers the face at {time}.";
    }

    private static string Fix(Move move, Kind kind) => move switch
    {
        Move.Down => $"Move the {Noun(kind)} down",
        Move.Up => $"Move the {Noun(kind)} up",
        Move.OtherSide => $"Move the {Noun(kind)} to the other side",
        _ => $"Move the {Noun(kind)} to another corner"
    };
}
