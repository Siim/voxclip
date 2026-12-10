using System.Text.Json;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

internal static class StyleKitSettingsModel
{
    internal static event Action<string>? KitDeleted;

    internal static void Delete(StyleKitLibrary library, string id)
    {
        library.Remove(id);
        KitDeleted?.Invoke(id);
    }

    internal static string ImportErrorMessage(Exception error)
    {
        var field = error switch
        {
            StyleKitException kit => kit.Field,
            VoxClipException { Code: VoxClipErrorCode.ProjectUnreadable } clip => clip.Message,
            _ => null
        };
        var detail = field switch
        {
            "clipStyle.maxLengthSec" => "clip length must be 5–600 s.",
            "name" => "kit name must be 1–80 characters with no control characters.",
            "musicTaste" => "music taste must be text of at most 1,000 characters.",
            "file size" => "the file must be 256 KiB or smaller.",
            "JSON" => "the file does not contain valid kit JSON.",
            null => "the file could not be read.",
            _ => $"check the {field[..Math.Min(field.Length, 80)]} field."
        };
        return $"Couldn't import this kit: {detail}";
    }

    internal static IReadOnlyList<(string Kind, string Details)> SavedEffects(StyleKit kit)
    {
        static string? Display(JsonElement element, string key)
        {
            if (element.ValueKind != JsonValueKind.Object || !element.TryGetProperty(key, out var value)) return null;
            return value.ValueKind switch
            {
                JsonValueKind.String when value.GetString() is { Length: > 0 } text => text,
                JsonValueKind.Number => value.GetRawText(),
                _ => null
            };
        }

        if (kit.EffectTemplates is not { } templates) return [];
        var fields = new (string Key, string Label, string Unit)[]
        {
            ("position", "Position", ""), ("animation", "Animation", ""), ("scale", "Scale", "×"),
            ("template", "Template", ""), ("look", "Look", ""), ("amount", "Amount", "%"),
            ("id", "Sound", ""), ("gainDb", "Gain", " dB")
        };
        var effects = new List<(string Kind, string Details)>();
        foreach (var (kind, template) in templates.OrderBy(entry => entry.Key, StringComparer.Ordinal))
        {
            if (template.ValueKind != JsonValueKind.Object) continue;
            var details = new List<string>();
            if (Display(template, "text") is { } title) details.Add(title);
            foreach (var (key, label, unit) in fields)
                if (Display(template, key) is { } value) details.Add($"{label}: {value}{unit}");
            if (template.TryGetProperty("keyframes", out var keyframes) && keyframes.ValueKind == JsonValueKind.Array)
            {
                var scales = keyframes.EnumerateArray().Select(frame => Display(frame, "scale")).OfType<string>().Select(scale => $"{scale}×").ToArray();
                if (scales.Length > 0) details.Add($"Scales: {string.Join(" → ", scales)}");
            }
            var labelText = char.ToUpperInvariant(kind[0]) + kind[1..].Replace('-', ' ');
            effects.Add((labelText, details.Count == 0 ? "No details saved" : string.Join(" · ", details)));
        }
        return effects;
    }

    internal static (StyleKit Kit, string Name, string? Notice) Save(StyleKitLibrary library, StyleKit loaded, string name, string music)
    {
        try
        {
            var saved = library.Update(loaded with { Name = name.Trim(), MusicTaste = music.Length == 0 ? null : music });
            return (saved, saved.Name, null);
        }
        catch (StyleKitException error) when (error.Field == "version")
        {
            if (library.Kit(loaded.Id) is not { } latest || latest.Version == loaded.Version) throw;
            return (latest, name, "This kit changed elsewhere. Reloaded it.");
        }
    }
}
