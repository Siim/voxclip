using System.Globalization;
using System.Numerics;

namespace VoxClip.Core.Domain.Clips;

/// <summary>A one- or three-dimensional RGB lookup table.</summary>
public sealed class CubeLut
{
    private readonly int _size;
    private readonly bool _volume;
    private readonly Vector3 _minimum;
    private readonly Vector3 _maximum;
    private readonly Vector3[] _entries;

    private CubeLut(string? title, int size, bool volume, Vector3 minimum, Vector3 maximum, Vector3[] entries)
    {
        Title = title;
        _size = size;
        _volume = volume;
        _minimum = minimum;
        _maximum = maximum;
        _entries = entries;
    }

    /// <summary>The optional display title supplied by the file.</summary>
    public string? Title { get; }

    /// <summary>A malformed or unsupported lookup table.</summary>
    public sealed class ParseException(int line) : FormatException($"Invalid LUT at line {line}.")
    {
        /// <summary>The one-based source line where parsing failed.</summary>
        public int Line { get; } = line;
    }

    /// <summary>Reads a lookup table from the text of a .cube file.</summary>
    public static CubeLut Parse(string text)
    {
        var remaining = text.AsSpan().TrimStart('\uFEFF');
        string? title = null;
        var size = 0;
        var volume = false;
        var expected = 0;
        var minimum = Vector3.Zero;
        var maximum = Vector3.One;
        var domainLine = 0;
        var line = 0;
        var seen = new HashSet<string>(StringComparer.Ordinal);
        var entries = new List<Vector3>();
        while (!remaining.IsEmpty)
        {
            line++;
            var fields = TakeLine(ref remaining);
            var keyword = TakeField(ref fields);
            if (keyword.IsEmpty) continue;
            if (keyword is "TITLE" or "LUT_1D_SIZE" or "LUT_3D_SIZE" or "DOMAIN_MIN" or "DOMAIN_MAX")
            {
                if (entries.Count > 0 || !seen.Add(keyword.ToString())) throw new ParseException(line);
                switch (keyword)
                {
                    case "TITLE":
                        var value = WithoutComment(fields).Trim();
                        if (value.Length < 2 || value[0] != '"' || value[^1] != '"' || value[1..^1].Contains('"'))
                            throw new ParseException(line);
                        title = value[1..^1].ToString();
                        break;
                    case "LUT_1D_SIZE":
                    case "LUT_3D_SIZE":
                        if (size != 0 || !int.TryParse(TakeField(ref fields), NumberStyles.None, CultureInfo.InvariantCulture, out size)
                            || HasField(fields)
                            || size is < 2 or > 65) throw new ParseException(line);
                        volume = keyword is "LUT_3D_SIZE";
                        expected = volume ? size * size * size : size;
                        break;
                    default:
                        var domain = Triple(TakeField(ref fields), fields, line);
                        if (keyword is "DOMAIN_MIN") minimum = domain;
                        else maximum = domain;
                        domainLine = line;
                        break;
                }
                continue;
            }
            if (size == 0 || entries.Count >= expected) throw new ParseException(line);
            if (entries.Count == 0 && !ValidDomain(minimum, maximum)) throw new ParseException(domainLine);
            entries.Add(Triple(keyword, fields, line));
        }
        if (!ValidDomain(minimum, maximum)) throw new ParseException(domainLine);
        if (size == 0 || entries.Count != expected) throw new ParseException(line + 1);
        return new CubeLut(title, size, volume, minimum, maximum, entries.ToArray());
    }

    /// <summary>Samples the table, mixing the result with the input by amount.</summary>
    public Vector3 Apply(Vector3 pixel, float amount = 1)
    {
        if (!(amount > 0)) return pixel;
        var position = Vector3.Clamp((pixel - _minimum) / (_maximum - _minimum), Vector3.Zero, Vector3.One) * (_size - 1);
        var (red, redMix) = Axis(position.X);
        var (green, greenMix) = Axis(position.Y);
        var (blue, blueMix) = Axis(position.Z);
        var sample = _volume
            ? Vector3.Lerp(
                Vector3.Lerp(AlongRed(green, blue), AlongRed(green + 1, blue), greenMix),
                Vector3.Lerp(AlongRed(green, blue + 1), AlongRed(green + 1, blue + 1), greenMix), blueMix)
            : new Vector3(Vector3.Lerp(_entries[red], _entries[red + 1], redMix).X,
                Vector3.Lerp(_entries[green], _entries[green + 1], greenMix).Y,
                Vector3.Lerp(_entries[blue], _entries[blue + 1], blueMix).Z);
        return Vector3.Lerp(pixel, sample, Math.Min(amount, 1));

        Vector3 AlongRed(int row, int plane)
        {
            var index = (plane * _size + row) * _size + red;
            return Vector3.Lerp(_entries[index], _entries[index + 1], redMix);
        }
    }

    private (int Index, float Mix) Axis(float position)
    {
        var index = Math.Min((int)position, _size - 2);
        return (index, position - index);
    }

    private static bool ValidDomain(Vector3 minimum, Vector3 maximum)
    {
        var range = maximum - minimum;
        return range.X > 0 && range.Y > 0 && range.Z > 0 && float.IsFinite(range.X) && float.IsFinite(range.Y)
            && float.IsFinite(range.Z);
    }

    private static ReadOnlySpan<char> TakeLine(ref ReadOnlySpan<char> text)
    {
        var end = text.IndexOfAny('\r', '\n');
        var line = end < 0 ? text : text[..end];
        var delimiter = end >= 0 && text[end] == '\r' && end + 1 < text.Length && text[end + 1] == '\n' ? 2 : 1;
        text = end < 0 ? [] : text[(end + delimiter)..];
        return line;
    }

    private static ReadOnlySpan<char> TakeField(ref ReadOnlySpan<char> text)
    {
        text = text.TrimStart();
        var end = 0;
        while (end < text.Length && text[end] != '#' && !char.IsWhiteSpace(text[end])) end++;
        var field = text[..end];
        text = text[end..];
        return field;
    }

    private static bool HasField(ReadOnlySpan<char> text) => text.TrimStart() is { IsEmpty: false } rest && rest[0] != '#';

    private static Vector3 Triple(ReadOnlySpan<char> first, ReadOnlySpan<char> rest, int line)
    {
        var second = TakeField(ref rest);
        var third = TakeField(ref rest);
        if (HasField(rest)) throw new ParseException(line);
        return new Vector3(Number(first), Number(second), Number(third));

        float Number(ReadOnlySpan<char> value) => float.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out var number)
            && float.IsFinite(number) ? number : throw new ParseException(line);
    }

    private static ReadOnlySpan<char> WithoutComment(ReadOnlySpan<char> line)
    {
        var quoted = false;
        for (var index = 0; index < line.Length; index++)
        {
            if (line[index] == '"') quoted = !quoted;
            else if (line[index] == '#' && !quoted) return line[..index];
        }
        return line;
    }
}
