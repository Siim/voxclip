using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace VoxClip.Core.Domain.Clips;

/// <summary>Project-local overrides for recording color conversion.</summary>
public static class RecordingLogChoice
{
    private const string Key = "recordingLog";

    /// <summary>Read supported camera choices by recording key.</summary>
    public static Dictionary<string, string> Read(IReadOnlyDictionary<string, JsonElement>? extensions)
    {
        if (extensions is null || !extensions.TryGetValue(Key, out var value) || value.ValueKind != JsonValueKind.Object)
            return new(StringComparer.Ordinal);
        var choices = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var item in value.EnumerateObject())
            if (item.Value.ValueKind == JsonValueKind.String && item.Value.GetString() is { } choice &&
                (choice is "none" or "apple-log" or "d-log-m" || ImportedLutLibrary.IsId(choice)))
                choices[item.Name] = choice;
        return choices;
    }

    /// <summary>Return the updated extensions, preserving unrelated values.</summary>
    public static Dictionary<string, JsonElement> Setting(string? choice, string recording, IReadOnlyDictionary<string, JsonElement>? extensions)
    {
        var choices = Read(extensions);
        if (choice is null) choices.Remove(recording); else choices[recording] = choice;
        var result = CopyExtensions(extensions);
        if (choices.Count == 0) result.Remove(Key);
        else
        {
            var node = new JsonObject();
            foreach (var item in choices) node[item.Key] = item.Value;
            result[Key] = JsonElement.Parse(node.ToJsonString());
        }
        return result;
    }

    /// <summary>Restore only the recording choices, leaving unrelated extension data alone.</summary>
    public static IReadOnlyDictionary<string, JsonElement>? Restore(IReadOnlyDictionary<string, JsonElement>? current,
        IReadOnlyDictionary<string, JsonElement>? previous)
    {
        if (current?.ContainsKey(Key) != true && previous?.ContainsKey(Key) != true) return current;
        var result = CopyExtensions(current);
        if (previous?.TryGetValue(Key, out var saved) == true) result[Key] = saved; else result.Remove(Key);
        return result.Count == 0 && previous is null ? null : result;
    }

    private static Dictionary<string, JsonElement> CopyExtensions(IReadOnlyDictionary<string, JsonElement>? extensions) =>
        extensions is null ? new(StringComparer.Ordinal) : new(extensions, StringComparer.Ordinal);

    /// <summary>Resolve the technical conversion, honoring explicit None over metadata.</summary>
    public static string? Resolve(string? choice, string? detected, string? dLogMLut) => (choice ?? detected) switch
    {
        "apple-log" => "apple-log",
        "d-log-m" => dLogMLut,
        { } id when ImportedLutLibrary.IsId(id) => id,
        _ => null,
    };

    /// <summary>Report the active technical conversion in the recording row.</summary>
    public static string DisplayLabel(string? choice, string? detected, string? dLogMLut) => Resolve(choice, detected, dLogMLut) switch
    {
        "apple-log" => "Apple Log → Rec.709",
        not null when (choice ?? detected) == "d-log-m" => "D-Log M → Rec.709",
        not null => "LUT → Rec.709",
        _ when (choice ?? detected) == "d-log-m" => "D-Log M · Add a conversion LUT",
        _ => "As filmed",
    };
}

/// <summary>Camera log transfer detection and conversion to standard display RGB.</summary>
public static class CameraLog
{
    private static readonly (double Red, double Green, double Blue) Rec709FromRed = (1.660491, -0.124550, -0.018151);
    private static readonly (double Red, double Green, double Blue) Rec709FromGreen = (-0.587641, 1.132900, -0.100579);
    private static readonly (double Red, double Green, double Blue) Rec709FromBlue = (-0.072850, -0.008350, 1.118730);

    /// <summary>Returns the canonical ID of a supported profile, or null when the tags are inconclusive.</summary>
    public static string? Detect(string? transfer, string? primaries, string? makerProfile)
    {
        static string Tag(string? value) => value?.Trim().ToLowerInvariant() ?? "";
        switch (Tag(transfer))
        {
            case "com.apple.rec2020.apple-log" or "apple-log" or "apple log": return "apple-log";
            case "com.apple.rec2020.apple-log2" or "apple-log2" or "apple log 2": return null;
            case "d-log m" or "d-log-m": return "d-log-m";
        }
        var profile = Tag(makerProfile);
        if (profile is "dji d-log m" or "d-log m" or "d-log-m") return "d-log-m";
        return (profile is "apple-log" or "apple log") && (Tag(primaries) is "" or "bt2020" or "rec2020" or "itu_r_2020")
            ? "apple-log" : null;
    }

    /// <summary>Converts encoded Apple Log RGB to Rec.709 gamma 2.4 display RGB.</summary>
    public static Vector3 AppleLogToDisplay(Vector3 encoded)
    {
        var red = Decode(encoded.X);
        var green = Decode(encoded.Y);
        var blue = Decode(encoded.Z);
        var linearRed = Rec709FromRed.Red * red + Rec709FromGreen.Red * green + Rec709FromBlue.Red * blue;
        var linearGreen = Rec709FromRed.Green * red + Rec709FromGreen.Green * green + Rec709FromBlue.Green * blue;
        var linearBlue = Rec709FromRed.Blue * red + Rec709FromGreen.Blue * green + Rec709FromBlue.Blue * blue;
        var peak = Math.Max(linearRed, Math.Max(linearGreen, linearBlue));
        var scale = peak > 0.75 ? (1 - 0.25 / (1 + 4 * (peak - 0.75))) / peak : 1;

        float Display(double value) => (float)Math.Pow(Math.Max(0, value * scale), 1 / 2.4);
        return new Vector3(Display(linearRed), Display(linearGreen), Display(linearBlue));
    }

    /// <summary>Converts byte RGB using the same curve as the float reference, within one output code.</summary>
    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    public static (byte Red, byte Green, byte Blue) AppleLogBytesToDisplay(byte red, byte green, byte blue)
    {
        var linear = ByteTables.Red[red] + ByteTables.Green[green] + ByteTables.Blue[blue];
        var peak = MathF.Max(linear.X, MathF.Max(linear.Y, linear.Z));
        if (peak > 0.75f) linear *= (1 - 0.25f / (1 + 4 * (peak - 0.75f))) / peak;
        return (DisplayByte(linear.X), DisplayByte(linear.Y), DisplayByte(linear.Z));
    }

    private static double Decode(double value) => value >= 0.2085553187
        ? Math.Pow(2, (value - 0.69336945) / 0.08550479) - 0.00964052
        : Math.Sqrt(Math.Max(0, value) / 47.28711236) - 0.05641088;

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    private static byte DisplayByte(float linear) => linear <= 0 ? (byte)0 : linear < 1 / 64f
        ? ByteTables.NearBlack[(int)(linear * ByteTables.NearBlackScale + 0.5f)]
        : ByteTables.Display[(int)(linear * ByteTables.DisplayScale + 0.5f)];

    private static class ByteTables
    {
        internal const int NearBlackScale = 1 << 19;
        internal const int DisplayScale = 1 << 13;
        internal static readonly Vector3[] Red = Contributions(Rec709FromRed);
        internal static readonly Vector3[] Green = Contributions(Rec709FromGreen);
        internal static readonly Vector3[] Blue = Contributions(Rec709FromBlue);
        internal static readonly byte[] NearBlack = DisplayCodes(NearBlackScale, NearBlackScale / 64);
        internal static readonly byte[] Display = DisplayCodes(DisplayScale, DisplayScale);

        private static Vector3[] Contributions((double Red, double Green, double Blue) weights)
        {
            var result = new Vector3[256];
            for (var code = 0; code < result.Length; code++)
            {
                var linear = Decode(code / 255f);
                result[code] = new((float)(linear * weights.Red), (float)(linear * weights.Green), (float)(linear * weights.Blue));
            }
            return result;
        }

        private static byte[] DisplayCodes(int scale, int max)
        {
            var result = new byte[max + 1];
            for (var code = 0; code <= max; code++)
                result[code] = (byte)MathF.Round((float)Math.Pow((double)code / scale, 1 / 2.4) * 255, MidpointRounding.AwayFromZero);
            return result;
        }
    }
}
