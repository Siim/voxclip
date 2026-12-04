using System.Globalization;
using System.Text.Json;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

internal sealed record ProjectGroupReference(string Id, string? Path);
internal sealed record ProjectGroup(string Id, string Name, List<ProjectGroupReference> Projects);
internal sealed record ImportedProject(ProjectGroupReference Reference, DateTimeOffset Created, string? Folder);
internal sealed record ProjectGroupOffer(string ProjectId, string ConnectorId, string Name);
internal sealed record ProjectGroupRenameFocus(string GroupId, int Start, int Length);

internal sealed class ProjectGroupSidebarState
{
    private readonly Dictionary<string, string> renameDrafts = [];
    public ProjectGroupRenameFocus? RenameFocus { get; set; }
    public ProjectGroupOffer? Offer { get; private set; }
    public event Action? OfferChanged;

    public void SetOffer(ProjectGroupOffer? next)
    {
        if (next == Offer) return;
        Offer = next;
        OfferChanged?.Invoke();
    }

    public string RenameText(ProjectGroup group)
    {
        if (renameDrafts.GetValueOrDefault(group.Id)?.Trim() == group.Name) renameDrafts.Remove(group.Id);
        return renameDrafts.GetValueOrDefault(group.Id, group.Name);
    }

    public void EditRename(ProjectGroup group, string text)
    {
        if (text == group.Name) renameDrafts.Remove(group.Id);
        else renameDrafts[group.Id] = text;
    }

    public void KeepExistingDrafts(IEnumerable<ProjectGroup> groups)
    {
        var ids = groups.Select(group => group.Id).ToHashSet(StringComparer.Ordinal);
        foreach (var id in renameDrafts.Keys.Where(id => !ids.Contains(id)).ToArray()) renameDrafts.Remove(id);
    }
}

internal sealed class ProjectGroups
{
    public const string Key = "ui.projectGroups";
    public const string ImportsKey = "ui.projectImports";
    private static readonly JsonSerializerOptions Json = new() { PropertyNamingPolicy = JsonNamingPolicy.CamelCase };
    private readonly List<ProjectGroup> entries;

    private ProjectGroups(List<ProjectGroup> entries) => this.entries = entries;

    public IReadOnlyList<ProjectGroup> Entries => entries;

    public static ProjectGroups Read(AppSettings settings)
    {
        if (settings.Values.TryGetValue(Key, out var value))
        {
            try
            {
                var stored = value.Deserialize<List<ProjectGroup>>(Json) ?? [];
                return new(stored.Where(group => group is { Id: not null, Name: not null, Projects: not null }).Select(group => group with
                {
                    Projects = group.Projects.Where(project => project is { Id: not null }).ToList(),
                }).ToList());
            }
            catch (JsonException) { }
        }
        return new([]);
    }

    public JsonElement Encode() => JsonSerializer.SerializeToElement(entries, Json);

    private sealed record StoredImport(ProjectGroupReference Reference, double Created, string Folder);

    public static List<ImportedProject> ReadImports(AppSettings settings)
    {
        if (!settings.Values.TryGetValue(ImportsKey, out var value)) return [];
        try
        {
            var stored = value.Deserialize<List<StoredImport>>(Json) ?? [];
            return stored.Where(item => item is { Reference: { Id: not null, Path: not null }, Folder: not null }
                    && item.Created is >= -62135596800 and < 253402300800)
                .Select(item => new ImportedProject(item.Reference, DateTimeOffset.UnixEpoch.AddSeconds(item.Created), item.Folder)).ToList();
        }
        catch (JsonException) { return []; }
    }

    public static JsonElement EncodeImports(IEnumerable<ImportedProject> imports) => JsonSerializer.SerializeToElement(
        imports.Select(item => new StoredImport(item.Reference, (item.Created - DateTimeOffset.UnixEpoch).TotalSeconds, item.Folder!)), Json);

    public static IEnumerable<ImportedProject> AutomaticProjects(IReadOnlyList<ImportedProject> imports, IEnumerable<ImportedProject> recent)
    {
        var known = imports.Select(item => item.Reference.Id).ToHashSet(StringComparer.Ordinal);
        return imports.Concat(recent.Where(item => known.Add(item.Reference.Id)).Select(item => item with { Folder = null })).ToArray();
    }

    public string? ValidName(string input, string? excluding = null)
    {
        var name = input.Trim();
        return name.Length == 0 || entries.Any(group => group.Id != excluding && group.Name.Equals(name, StringComparison.OrdinalIgnoreCase)) ? null : name;
    }

    public string? Create(string input)
    {
        if (ValidName(input) is not { } name) return null;
        var id = Guid.NewGuid().ToString();
        entries.Add(new(id, name, []));
        return id;
    }

    public bool Rename(string id, string input)
    {
        var index = Index(id);
        if (index < 0 || ValidName(input, id) is not { } name || entries[index].Name == name) return false;
        entries[index] = entries[index] with { Name = name };
        return true;
    }

    public bool Move(string id, int offset)
    {
        var index = Index(id);
        if (index < 0 || offset == 0 || index + offset < 0 || index + offset >= entries.Count) return false;
        var entry = entries[index];
        entries.RemoveAt(index);
        entries.Insert(index + offset, entry);
        return true;
    }

    public bool Delete(string id) => entries.RemoveAll(group => group.Id == id) != 0;

    public bool Add(string id, ProjectGroupReference project)
    {
        var index = Index(id);
        if (index < 0 || entries[index].Projects.Any(existing => Matches(existing, project))) return false;
        entries[index].Projects.Add(project);
        return true;
    }

    public bool AcceptSuggestion(string name, ProjectGroupReference project)
    {
        var id = entries.FirstOrDefault(group => group.Name.Equals(name, StringComparison.OrdinalIgnoreCase))?.Id ?? Create(name);
        return id is not null && Add(id, project);
    }

    public bool Remove(string id, string projectId)
    {
        var index = Index(id);
        return index >= 0 && entries[index].Projects.RemoveAll(project => project.Id == projectId) != 0;
    }

    public bool UpdatePath(string projectId, string path)
    {
        var changed = false;
        foreach (var group in entries)
        {
            var index = group.Projects.FindIndex(project => project.Id == projectId);
            if (index < 0 || group.Projects[index].Path == path) continue;
            group.Projects[index] = group.Projects[index] with { Path = path };
            changed = true;
        }
        return changed;
    }

    public static bool Matches(ProjectGroupReference first, ProjectGroupReference second) => first.Id == second.Id
        || (first.Path is not null && first.Path.Equals(second.Path, StringComparison.OrdinalIgnoreCase));

    public static ProjectGroupReference? MembershipTarget(SidebarRow row) =>
        row.Kind == SidebarKind.Recent ? row.Recent?.GroupReference : null;

    private static string? ReadProjectId(string path)
    {
        try
        {
            using var json = JsonDocument.Parse(File.ReadAllText(path));
            var root = json.RootElement;
            return root.ValueKind == JsonValueKind.Object && root.TryGetProperty("id", out var id)
                && id.ValueKind == JsonValueKind.String ? id.GetString() : null;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException or JsonException)
        {
            return null;
        }
    }

    public static string? ResolvePath(ProjectGroupReference project, IEnumerable<ProjectGroupReference> known, Func<string, string?>? projectIdAtPath = null)
    {
        projectIdAtPath ??= ReadProjectId;
        return known.Where(candidate => candidate.Id == project.Id).Select(candidate => candidate.Path)
            .Append(project.Path).FirstOrDefault(path => path is not null && projectIdAtPath(path) == project.Id);
    }

    public bool RepairPaths(IReadOnlyList<ProjectGroupReference> known, Func<string, string?>? projectIdAtPath = null)
    {
        var changed = false;
        foreach (var id in entries.SelectMany(group => group.Projects).Select(project => project.Id).Distinct().ToArray())
            if (ResolvePath(new(id, null), known, projectIdAtPath) is { } path) changed |= UpdatePath(id, path);
        return changed;
    }

    private int Index(string id) => entries.FindIndex(group => group.Id == id);

    public static DateTimeOffset NextLocalMidnight(DateTimeOffset now, TimeZoneInfo timeZone)
    {
        var midnight = TimeZoneInfo.ConvertTime(now, timeZone).Date.AddDays(1);
        while (timeZone.IsInvalidTime(midnight)) midnight = midnight.AddMinutes(1);
        var offset = timeZone.IsAmbiguousTime(midnight) ? timeZone.GetAmbiguousTimeOffsets(midnight).Max() : timeZone.GetUtcOffset(midnight);
        return new(midnight, offset);
    }

    public static IReadOnlyList<ProjectGroup> Automatic(IEnumerable<ImportedProject> projects, DateTimeOffset now, TimeZoneInfo timeZone)
    {
        var today = TimeZoneInfo.ConvertTime(now, timeZone).Date;
        var monday = today.AddDays(-((int)today.DayOfWeek + 6) % 7);
        var ordered = projects.OrderByDescending(project => project.Created).ThenBy(project => project.Reference.Id, StringComparer.Ordinal).ToArray();
        DateTime LocalDay(ImportedProject project) => TimeZoneInfo.ConvertTime(project.Created, timeZone).Date;
        var sections = new List<ProjectGroup> { new("week", "This week", ordered.Where(project => LocalDay(project) >= monday && LocalDay(project) < monday.AddDays(7)).Select(project => project.Reference).ToList()) };
        foreach (var folder in ordered.Where(project => !string.IsNullOrEmpty(project.Folder) && !string.IsNullOrEmpty(Path.GetFileName(project.Folder)))
                     .GroupBy(project => (LocalDay(project), project.Folder)))
        {
            var (day, path) = folder.Key;
            sections.Add(new($"{day:yyyy-MM-dd}|{path}", $"{Path.GetFileName(path)} · {day.ToString("MMM d", CultureInfo.InvariantCulture)}", folder.Select(project => project.Reference).ToList()));
        }
        return sections;
    }
}
