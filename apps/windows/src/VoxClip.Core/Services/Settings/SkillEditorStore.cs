using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;
using VoxClip.Core.Domain.Editing;

namespace VoxClip.Core.Services.Settings;

#pragma warning disable CS1591
public sealed class SkillEditorStore(string shared, string data)
{
    public sealed record Version(int Number, string Markdown, DateTime? Modified);
    public sealed class EditException(string message) : IOException(message);

    public const string Template = """
        ---
        name: my-skill
        description: Describe what this skill does
        category: Clips
        ---
        Write the recipe here.
        """;

    private const int Retained = 20;
    private const string RetiredPrefix = ".retired-";
    private string Root => Path.Combine(data, "skills");
    private string ShippedRoot => Path.Combine(shared, "skills");

    public SkillLibrary Library() => SkillLibrary.Load(shared, data);

    public DateTime? Modified(SkillLibrary.Entry entry) => Modified(Path.Combine(entry.IsOverride ? Root : ShippedRoot, entry.Folder, "SKILL.md"));

    public IReadOnlyList<Version> History(string name) => VersionFiles(name)
        .Select(item => new Version(item.Number, File.ReadAllText(item.File), Modified(item.File))).ToArray();

    public string Validate(string markdown, string? editing = null, bool creating = false)
    {
        var name = SkillLibrary.DraftName(markdown) ?? throw new EditException("This skill has an invalid header.");
        if ((creating || editing is not null && editing != name) && Path.Exists(Folder(name)))
            throw new EditException($"A skill folder named {name} already exists.");
        if (editing is not null && editing != name) throw new EditException("Keep the name of the skill you’re editing.");
        var shipped = SkillLibrary.Read(ShippedRoot);
        var creator = SkillLibrary.Read(Root);
        var existing = new SkillLibrary(shipped, creator).Entries.FirstOrDefault(entry => entry.Name == name);
        if (existing is not null)
        {
            if (creating) throw new EditException("A skill with this name already exists.");
            if (existing.IsOverride && existing.Folder != name)
                throw new EditException("The skill folder must match its name before it can be edited.");
        }
        creator[name] = markdown;
        var draft = new SkillLibrary(shipped, creator).Entries.FirstOrDefault(entry => entry.Name == name);
        if (draft?.Reason is { } reason) throw new EditException(reason);
        return name;
    }

    public string Save(string markdown, string? editing = null, bool creating = false)
    {
        var name = Validate(markdown, editing, creating);
        var file = Path.Combine(Folder(name), "SKILL.md");
        CheckLinks(file);
        var savedAt = Modified(file);
        var entry = savedAt is null ? Library().Entries.FirstOrDefault(entry => entry.Name == name) : null;
        var previous = savedAt is not null ? File.ReadAllText(file) : entry?.Markdown;
        Update(name, previous, savedAt ?? (entry is null ? null : Modified(entry)), () => Write(file, markdown));
        return name;
    }

    public void Restore(string name, int version)
    {
        var archived = History(name).FirstOrDefault(entry => entry.Number == version)
            ?? throw new EditException("This version is no longer available.");
        Save(archived.Markdown, name);
    }

    public void Reset(string name)
    {
        if (Library().Entries.FirstOrDefault(entry => entry.Name == name) is not { HasShipped: true, IsOverride: true } entry) return;
        if (entry.Folder != name) throw new EditException("The skill folder must match its name before it can be edited.");
        var file = Path.Combine(Folder(name), "SKILL.md");
        CheckLinks(file);
        Update(name, entry.Markdown, Modified(entry), () => File.Delete(file));
    }

    public void SetPreference(string name, SkillLibrary.Preference preference)
    {
        if (!Library().Entries.Any(entry => entry.Name == name)) throw new EditException("This skill is no longer available.");
        var file = Path.Combine(Root, "preferences.json");
        CheckLinks(file);
        var preferences = ReadPreferences(file);
        if (preference == new SkillLibrary.Preference()) preferences.Remove(name);
        else preferences[name] = preference;
        var sorted = preferences.OrderBy(pair => pair.Key, StringComparer.Ordinal).ToDictionary(pair => pair.Key, pair => pair.Value);
        Write(file, JsonSerializer.Serialize(sorted, SkillPreferencesJsonContext.Default.DictionaryStringPreference));
    }

    internal static Dictionary<string, SkillLibrary.Preference> ReadPreferences(string file)
    {
        try
        {
            if ((File.GetAttributes(file) & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != 0)
                throw new EditException("Invalid skill preferences file.");
            var preferences = JsonSerializer.Deserialize(File.ReadAllText(file), SkillPreferencesJsonContext.Default.DictionaryStringPreference);
            if (preferences is null || preferences.Values.Any(value => value is null)) throw new JsonException("Invalid skill preferences file.");
            return preferences;
        }
        catch (FileNotFoundException) { return []; }
        catch (DirectoryNotFoundException) { return []; }
    }

    private static DateTime? Modified(string file) => File.Exists(file) ? File.GetLastWriteTimeUtc(file) : null;

    private string Folder(string name) => SkillLibrary.IsSkillName(name)
        ? Path.Combine(Root, name) : throw new EditException("This skill has an invalid name.");

    private (int Number, string File)[] VersionFiles(string name)
    {
        var directory = Path.Combine(Folder(name), "versions");
        CheckLinks(directory);
        if (!Directory.Exists(directory)) return [];
        var files = new List<(int Number, string File)>();
        foreach (var file in Directory.EnumerateFiles(directory, "*.md"))
        {
            if (int.TryParse(Path.GetFileNameWithoutExtension(file), NumberStyles.None, CultureInfo.InvariantCulture, out var number)
                && number is > 0 and < int.MaxValue && Path.GetFileName(file) == $"{number}.md"
                && !File.GetAttributes(file).HasFlag(FileAttributes.ReparsePoint)) files.Add((number, file));
        }
        return files.OrderByDescending(item => item.Number).ToArray();
    }

    private void CheckLinks(string file)
    {
        var compare = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;
        var target = FinalPath(file);
        bool IsWithin(string root) => string.Equals(target, root, compare) ||
            target.StartsWith(Path.EndsInDirectorySeparator(root) ? root : root + Path.DirectorySeparatorChar, compare);
        if (IsWithin(FinalPath(ShippedRoot)))
            throw new EditException("The creator library must not be the shipped skills folder.");
        if (!IsWithin(FinalPath(Root)))
            throw new EditException("The skills editor cannot write outside your skills folder.");
        var parent = Path.GetFullPath(data);
        for (var item = Path.GetFullPath(file); ; item = Path.GetDirectoryName(item)!)
        {
            try
            {
                if (File.GetAttributes(item).HasFlag(FileAttributes.ReparsePoint))
                    throw new EditException("The skills editor cannot follow symbolic links.");
            }
            catch (FileNotFoundException) { }
            catch (DirectoryNotFoundException) { }
            if (string.Equals(item, parent, compare)) break;
        }
    }

    private static string FinalPath(string path, int linksRemaining = 40)
    {
        path = Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));
        var parent = Path.GetDirectoryName(path);
        if (parent is null) return path;
        var candidate = Path.Combine(FinalPath(parent, linksRemaining), Path.GetFileName(path));
        try
        {
            var attributes = File.GetAttributes(candidate);
            if (!attributes.HasFlag(FileAttributes.ReparsePoint)) return candidate;
            FileSystemInfo info = attributes.HasFlag(FileAttributes.Directory) ? new DirectoryInfo(candidate) : new FileInfo(candidate);
            if (linksRemaining > 0 && info.ResolveLinkTarget(returnFinalTarget: false) is { } link)
                return FinalPath(link.FullName, linksRemaining - 1);
            throw new EditException("VoxClip couldn't resolve the skills folder.");
        }
        catch (FileNotFoundException) { return candidate; }
        catch (DirectoryNotFoundException) { return candidate; }
    }

    private void Update(string name, string? previous, DateTime? savedAt, Action write)
    {
        var versions = VersionFiles(name);
        var directory = Path.Combine(Folder(name), "versions");
        ClearRetiredVersions(directory);
        if (previous is null) { write(); return; }
        var archived = Path.Combine(directory, $"{versions.FirstOrDefault().Number + 1}.md");
        CheckLinks(archived);
        var retired = new List<(string Original, string Staged)>();
        var wroteArchive = false;
        try
        {
            foreach (var (_, file) in versions.Skip(Retained - 1))
            {
                var staged = Path.Combine(directory, $"{RetiredPrefix}{Guid.NewGuid():D}.tmp");
                try { File.Move(file, staged, overwrite: true); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                { throw new EditException("VoxClip couldn't remove the oldest skill version."); }
                retired.Add((file, staged));
            }
            Write(archived, previous);
            wroteArchive = true;
            if (savedAt is { } time) File.SetLastWriteTimeUtc(archived, time);
            write();
        }
        catch
        {
            if (wroteArchive) TryDelete(archived);
            foreach (var (original, staged) in retired.AsEnumerable().Reverse()) File.Move(staged, original, overwrite: true);
            throw;
        }
        foreach (var (_, staged) in retired) DeleteRetiredVersion(staged);
    }

    private static void ClearRetiredVersions(string directory)
    {
        try
        {
            foreach (var file in Directory.EnumerateFiles(directory, $"{RetiredPrefix}*.tmp"))
            {
                var name = Path.GetFileNameWithoutExtension(file);
                if (name.StartsWith(RetiredPrefix, StringComparison.Ordinal) && Guid.TryParseExact(name[RetiredPrefix.Length..], "D", out _))
                    DeleteRetiredVersion(file);
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    private static void DeleteRetiredVersion(string file)
    {
        try
        {
            var attributes = File.GetAttributes(file);
            if (attributes.HasFlag(FileAttributes.ReparsePoint)) return;
            if (attributes.HasFlag(FileAttributes.ReadOnly)) File.SetAttributes(file, attributes & ~FileAttributes.ReadOnly);
            File.Delete(file);
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    private static void Write(string file, string text)
    {
        var directory = Directory.CreateDirectory(Path.GetDirectoryName(file)!).FullName;
        var temporary = Path.Combine(directory, $".{Guid.NewGuid():N}.tmp");
        try
        {
            File.WriteAllText(temporary, text);
            File.Move(temporary, file, overwrite: true);
        }
        finally { TryDelete(temporary); }
    }

    private static void TryDelete(string file)
    {
        try { File.Delete(file); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }
}

[JsonSourceGenerationOptions(WriteIndented = true)]
[JsonSerializable(typeof(Dictionary<string, SkillLibrary.Preference>))]
internal sealed partial class SkillPreferencesJsonContext : JsonSerializerContext;
