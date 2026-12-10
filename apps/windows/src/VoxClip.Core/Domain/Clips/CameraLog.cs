using System.Numerics;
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
        static double Decode(double value) => value >= 0.2085553187
            ? Math.Pow(2, (value - 0.69336945) / 0.08550479) - 0.00964052
            : Math.Sqrt(Math.Max(0, value) / 47.28711236) - 0.05641088;

        var red = Decode(encoded.X);
        var green = Decode(encoded.Y);
        var blue = Decode(encoded.Z);
        var linearRed = 1.660491 * red - 0.587641 * green - 0.072850 * blue;
        var linearGreen = -0.124550 * red + 1.132900 * green - 0.008350 * blue;
        var linearBlue = -0.018151 * red - 0.100579 * green + 1.118730 * blue;
        var peak = Math.Max(linearRed, Math.Max(linearGreen, linearBlue));
        var scale = peak > 0.75 ? (1 - 0.25 / (1 + 4 * (peak - 0.75))) / peak : 1;

        float Display(double value) => (float)Math.Pow(Math.Max(0, value * scale), 1 / 2.4);
        return new Vector3(Display(linearRed), Display(linearGreen), Display(linearBlue));
    }
}
