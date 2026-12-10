using System.Security.Cryptography;
using System.Text;
using VoxClip.Core.Services.Project;

namespace VoxClip.Core.Domain.Clips;

/// <summary>Creator-owned Cube files referenced by their content IDs.</summary>
public sealed class ImportedLutLibrary(string dataDirectory)
{
    private const int MaxBytes = 32 * 1024 * 1024;
    private readonly string _directory = Path.Combine(dataDirectory, "luts");
    private static readonly UTF8Encoding StrictUtf8 = new(false, true);

    /// <summary>Opens the default creator library.</summary>
    public ImportedLutLibrary() : this(DataLocations.Resolve().Root) { }

    /// <summary>A Look reference and its display label.</summary>
    public sealed record Entry(string Id, string Label);

    private string DLogMPreference => Path.Combine(_directory, "d-log-m-default");

    /// <summary>The creator's verified D-Log M conversion LUT ID, if configured.</summary>
    public string? DLogMDefault
    {
        get
        {
            try
            {
                var id = File.ReadAllText(DLogMPreference);
                return IsId(id) ? id : null;
            }
            catch (IOException) { return null; }
            catch (UnauthorizedAccessException) { return null; }
        }
    }

    /// <summary>Remember a library LUT as the creator's default for D-Log M.</summary>
    public void SetDLogMDefault(string id)
    {
        _ = Load(id);
        Write(DLogMPreference, Encoding.UTF8.GetBytes(id));
    }

    /// <summary>Validates an external Cube and saves a copy.</summary>
    public Entry ImportFile(string path)
    {
        var data = Read(path);
        var table = Parse(data);
        var id = Identifier(data);
        var title = table.Title?.Trim();
        var label = string.IsNullOrEmpty(title) ? Path.GetFileNameWithoutExtension(path) : title;
        if (label.Length > 120) label = label[..120];
        Directory.CreateDirectory(_directory);
        Write(PathFor(id), data);
        Write(Path.Combine(_directory, id + ".label"), Encoding.UTF8.GetBytes(label));
        return new Entry(id, label);
    }

    /// <summary>Lists the Looks saved in the creator's library.</summary>
    public IReadOnlyList<Entry> Entries()
    {
        if (!Directory.Exists(_directory)) return [];
        return Directory.EnumerateFiles(_directory, "*.cube").Select(Path.GetFileNameWithoutExtension).OfType<string>()
            .Where(IsId).Select(id => new Entry(id, Label(id)))
            .OrderBy(entry => entry.Label, StringComparer.Ordinal).ThenBy(entry => entry.Id, StringComparer.Ordinal).ToArray();
    }

    /// <summary>Loads a stored Cube by its content ID.</summary>
    public CubeLut Load(string id)
    {
        if (!IsId(id)) throw new ArgumentException("Invalid LUT id.", nameof(id));
        var data = Read(PathFor(id));
        if (Identifier(data) != id) throw new InvalidDataException("The imported LUT has changed on disk.");
        return Parse(data);
    }

    /// <summary>Recognizes IDs reserved for imported LUTs.</summary>
    public static bool IsId(string? id) => id is { Length: 40 } && id.StartsWith("lut", StringComparison.Ordinal)
        && id.Skip(3).All(character => character is >= '0' and <= '9' or >= 'a' and <= 'f');

    private string PathFor(string id) => Path.Combine(_directory, id + ".cube");

    private string Label(string id)
    {
        var path = Path.Combine(_directory, id + ".label");
        return File.Exists(path) ? File.ReadAllText(path) : "Imported LUT";
    }

    private static string Identifier(byte[] data) => "lut" + Convert.ToHexStringLower(SHA256.HashData(data))[..37];

    private static byte[] Read(string path)
    {
        using var stream = File.OpenRead(path);
        if (stream.Length > MaxBytes) throw new InvalidDataException("The LUT exceeds 32 MiB.");
        var data = new byte[stream.Length];
        stream.ReadExactly(data);
        if (stream.ReadByte() != -1) throw new InvalidDataException("The LUT changed while it was read.");
        return data;
    }

    private static CubeLut Parse(byte[] data)
    {
        try { return CubeLut.Parse(StrictUtf8.GetString(data)); }
        catch (DecoderFallbackException) { throw new CubeLut.ParseException(1); }
    }

    private static void Write(string path, byte[] data)
    {
        var stage = path + "." + Guid.NewGuid().ToString("N");
        try
        {
            File.WriteAllBytes(stage, data);
            File.Move(stage, path, overwrite: true);
        }
        finally { File.Delete(stage); }
    }
}
