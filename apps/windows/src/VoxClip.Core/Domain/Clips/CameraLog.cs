using System.Numerics;

namespace VoxClip.Core.Domain.Clips;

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
