#pragma warning disable CS1591
using System.Text;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Services.Settings;

public sealed class StyleKitLibrary(string dataDirectory)
{
    private readonly string directory = Path.Combine(dataDirectory, "kits");
    private string DefaultFile => Path.Combine(directory, ".default");

    public void Migrate(ClipStyle style)
    {
        if (File.Exists(DefaultFile)) return;
        if (Kit(StyleKit.MigrationId) is null) Save(StyleKit.Create(StyleKit.MigrationId, "My style", style));
        SetDefault(StyleKit.MigrationId);
    }

    public string? DefaultId => File.Exists(DefaultFile) && File.ReadAllText(DefaultFile) is var id && StyleKit.ValidId(id) ? id : null;

    public IReadOnlyList<StyleKit> List()
    {
        if (!Directory.Exists(directory)) return [];
        var entries = new List<StyleKit>();
        foreach (var file in Directory.EnumerateFiles(directory, "*.json").Order(StringComparer.Ordinal))
        {
            try { if (Kit(Path.GetFileNameWithoutExtension(file)) is { } kit) entries.Add(kit); }
            catch (Exception error) when (error is StyleKitException or VoxClipException or IOException) { }
        }
        return entries;
    }

    public StyleKit? Kit(string id)
    {
        var file = KitPath(id);
        if (!File.Exists(file)) return null;
        var kit = StyleKit.ReadFile(file);
        return kit.Id == id ? kit : throw new StyleKitException("id");
    }

    public void Save(StyleKit kit) => Write(KitPath(kit.Id), kit.Data());

    public StyleKit Update(StyleKit kit)
    {
        if (Kit(kit.Id)?.Version != kit.Version || kit.Version == int.MaxValue) throw new StyleKitException("version");
        var next = kit with { Version = kit.Version + 1 };
        Save(next);
        return next;
    }

    public void SetDefault(string id)
    {
        if (Kit(id) is null) throw new StyleKitException("id");
        Write(DefaultFile, Encoding.UTF8.GetBytes(id));
    }

    public void Remove(string id)
    {
        if (id == DefaultId)
            SetDefault(List().FirstOrDefault(kit => kit.Id != id)?.Id ?? throw new StyleKitException("Keep one default kit"));
        File.Delete(KitPath(id));
    }

    public StyleKit ImportFile(string path, CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        var kit = StyleKit.ReadFile(path);
        cancellationToken.ThrowIfCancellationRequested();
        return Import(kit);
    }

    public StyleKit Import(ReadOnlySpan<byte> data) => Import(StyleKit.Read(data));

    private StyleKit Import(StyleKit kit)
    {
        if (File.Exists(KitPath(kit.Id))) kit = kit with { Id = $"kit-{Guid.NewGuid():D}" };
        Save(kit);
        return kit;
    }

    private string KitPath(string id) => StyleKit.ValidId(id)
        ? Path.Combine(directory, id + ".json") : throw new StyleKitException("id");

    private void Write(string file, byte[] data)
    {
        Directory.CreateDirectory(directory);
        var scratch = Path.Combine(directory, $".{Guid.NewGuid():N}.tmp");
        try { File.WriteAllBytes(scratch, data); File.Move(scratch, file, overwrite: true); }
        finally { File.Delete(scratch); }
    }
}
