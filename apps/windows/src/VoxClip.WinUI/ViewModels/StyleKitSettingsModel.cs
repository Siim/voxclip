using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

internal static class StyleKitSettingsModel
{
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
