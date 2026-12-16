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
    private string Root => Path.Combine(data, "skills");
    private string ShippedRoot => Path.Combine(shared, "skills");

    public SkillLibrary Library() => SkillLibrary.Load(shared, data);

    private string Drafts => Path.Combine(Root, ".drafts");
    private string DraftFile(Guid id) => Path.Combine(Drafts, $"{id:D}.md");

    public void KeepPaidDraft(Guid id, string markdown)
    {
        var file = DraftFile(id);
        CheckLinks(file);
        Write(file, markdown);
    }

    public IReadOnlyList<(Guid Id, string Markdown)> PaidDrafts()
    {
        var drafts = new List<(Guid, string)>();
        try
        {
            CheckLinks(Drafts);
            foreach (var file in Directory.EnumerateFiles(Drafts, "*.md"))
            {
                if (!Guid.TryParseExact(Path.GetFileNameWithoutExtension(file), "D", out var id)) continue;
                try
                {
                    CheckLinks(file);
                    drafts.Add((id, File.ReadAllText(file)));
                }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        return drafts;
    }

    public void RemovePaidDraft(Guid id)
    {
        var file = DraftFile(id);
        CheckLinks(file);
        File.Delete(file);
    }

    public DateTime? Modified(SkillLibrary.Entry entry) => Modified(Path.Combine(entry.IsOverride ? Root : ShippedRoot, entry.Folder, "SKILL.md"));

    public IReadOnlyList<Version> History(string name)
    {
        RecoverVersions(name);
        return VersionFiles(name).Select(item => new Version(item.Number, File.ReadAllText(item.File), Modified(item.File))).ToArray();
    }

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
        Update(name, file, previous, markdown, savedAt ?? (entry is null ? null : Modified(entry)));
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
        Update(name, file, entry.Markdown, null, Modified(entry));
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

    private void Update(string name, string file, string? previous, string? next, DateTime? savedAt)
    {
        RecoverVersions(name, forWrite: true);
        if (previous is null || previous == next)
        {
            if (next is not null) Write(file, next);
            return;
        }
        var versions = VersionFiles(name);
        var directory = Path.Combine(Path.GetDirectoryName(file)!, "versions");
        var number = versions.FirstOrDefault().Number + 1;
        var archived = Path.Combine(directory, $"{number}.md");
        CheckLinks(archived);
        var pending = Path.Combine(directory, $".pending-{number}.tmp");
        CheckLinks(pending);
        (string Original, string Staged)? retired = null;
        try
        {
            if (versions.Length >= Retained)
            {
                var (oldest, original) = versions[^1];
                var staged = Path.Combine(directory, $".retired-{oldest}.tmp");
                CheckLinks(staged);
                try { File.Move(original, staged, overwrite: true); }
                catch (Exception error) when (error is IOException or UnauthorizedAccessException)
                { throw new EditException("VoxClip couldn't remove the oldest skill version."); }
                retired = (original, staged);
            }
            if (next is not null)
            {
                Write(pending, previous);
                if (savedAt is { } time) File.SetLastWriteTimeUtc(pending, time);
                Write(file, next);
            }
            else
            {
                Directory.CreateDirectory(directory);
                File.Move(file, archived, overwrite: true);
            }
        }
        catch
        {
            TryDelete(pending);
            if (retired is { } rollback) TryFileChange(() => File.Move(rollback.Staged, rollback.Original, overwrite: true));
            throw;
        }
        if (next is not null && TryFileChange(() => File.Move(pending, archived, overwrite: true)) is not null) return;
        if (retired is { } rotation)
            TryFileChange(() => DeleteRetiredVersion(rotation.Staged));
    }

    private void RecoverVersions(string name, bool forWrite = false)
    {
        var folder = Folder(name);
        var directory = Path.Combine(folder, "versions");
        CheckLinks(directory);
        if (!Directory.Exists(directory)) return;
        (int Number, string File)[] StagedVersions(string prefix)
        {
            var staged = new List<(int, string)>();
            foreach (var file in Directory.EnumerateFiles(directory, $"{prefix}*.tmp"))
            {
                var stem = Path.GetFileNameWithoutExtension(file);
                if (stem.StartsWith(prefix, StringComparison.Ordinal)
                    && int.TryParse(stem[prefix.Length..], NumberStyles.None, CultureInfo.InvariantCulture, out var number)
                    && number is > 0 and < int.MaxValue && Path.GetFileName(file) == $"{prefix}{number}.tmp"
                    && !File.GetAttributes(file).HasFlag(FileAttributes.ReparsePoint)) staged.Add((number, file));
            }
            return staged.ToArray();
        }
        Exception? cleanupError = null;
        var committed = false;
        var pending = StagedVersions(".pending-");
        if (pending.Length != 0)
        {
            var file = Path.Combine(folder, "SKILL.md");
            CheckLinks(file);
            var current = File.Exists(file) ? File.ReadAllText(file) : Library().Entries.FirstOrDefault(entry => entry.Name == name)?.Markdown;
            foreach (var (number, temporary) in pending)
            {
                if (File.ReadAllText(temporary) == current)
                {
                    var error = TryFileChange(() => File.Delete(temporary));
                    cleanupError ??= error;
                }
                else
                {
                    RestoreVersion(temporary, number);
                    committed = true;
                }
            }
        }
        var retired = StagedVersions(".retired-");
        if (retired.Length != 0)
        {
            var rotated = committed || VersionFiles(name).Length >= Retained;
            foreach (var (number, temporary) in retired)
            {
                if (rotated)
                {
                    var error = TryFileChange(() => DeleteRetiredVersion(temporary));
                    cleanupError ??= error;
                }
                else RestoreVersion(temporary, number);
            }
        }
        if (forWrite && cleanupError is not null) throw cleanupError;

        void RestoreVersion(string temporary, int number)
        {
            var archive = Path.Combine(directory, $"{number}.md");
            CheckLinks(archive);
            File.Move(temporary, archive, overwrite: true);
        }
    }

    private static void DeleteRetiredVersion(string file)
    {
        var attributes = File.GetAttributes(file);
        if (attributes.HasFlag(FileAttributes.ReparsePoint)) return;
        if (attributes.HasFlag(FileAttributes.ReadOnly)) File.SetAttributes(file, attributes & ~FileAttributes.ReadOnly);
        File.Delete(file);
    }

    private static Exception? TryFileChange(Action change)
    {
        try { change(); return null; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException) { return error; }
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
