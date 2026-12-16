using System.Globalization;
using System.Text.Json;
using VoxClip.Core.Domain.Shared;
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
        return imports.Concat(recent.Where(item => known.Add(item.Reference.Id))).ToArray();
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

    internal static string? ProjectIdAt(string path) => ReadProjectId(path);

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

/// <summary>The Library view's expansion state (design.md §3.4): a local view preference per stable ID, shared by every window,
/// never keyed by a display name. Recent and Groups start open, Import history and manual groups closed, and the sections inside
/// Import history open.</summary>
internal static class ShelfExpansion
{
    public const string RecentKey = "ui.explorer.recent";
    public const string GroupsKey = "ui.explorer.groups";
    public const string HistoryKey = "ui.explorer.history";
    public static string GroupKey(string id) => "ui.explorer.group." + id;
    public static string HistorySectionKey(string id) => "ui.explorer.history." + id;
    public static bool Recent(AppSettings settings) => Read(settings, RecentKey, true);
    public static bool Groups(AppSettings settings) => Read(settings, GroupsKey, true);
    public static bool History(AppSettings settings) => Read(settings, HistoryKey, false);
    public static bool Group(AppSettings settings, string id) => Read(settings, GroupKey(id), false);
    public static bool HistorySection(AppSettings settings, string id) => Read(settings, HistorySectionKey(id), true);

    private static bool Read(AppSettings settings, string key, bool fallback) =>
        settings.Values.TryGetValue(key, out var value) && value.ValueKind is JsonValueKind.True or JsonValueKind.False ? value.GetBoolean() : fallback;
}

/// <summary>Which footer entry the Library view shows under Recent.</summary>
internal enum ShelfEntryKind { GroupsHeader, NameField, Group, Member, Note, RemoveTarget, HistoryHeader, HistorySection }

/// <summary>One footer entry, keyed so a refresh can keep it.</summary>
internal sealed record ShelfEntry(ShelfEntryKind Kind, string Key, string Title, int Count = 0, bool Expanded = false, string? SectionId = null,
    ShelfReference? Project = null, bool Manual = false);

/// <summary>The footer under Recent (design.md §3.4): the GROUPS header with its count and +, the name field only after +, each
/// group with its true count and, when open, its members; the remove target only while a group is open; then Import history,
/// collapsed, with its non-empty automatic sections.</summary>
internal static class ShelfFooter
{
    public static IReadOnlyList<ShelfEntry> Entries(ShelfProjection shelf, bool groupsExpanded, bool creating)
    {
        var entries = new List<ShelfEntry> { new(ShelfEntryKind.GroupsHeader, "groups", "Groups", shelf.Groups.Count, groupsExpanded) };
        if (groupsExpanded)
        {
            if (creating) entries.Add(new(ShelfEntryKind.NameField, "groups:new", "Group name"));
            foreach (var group in shelf.Groups)
            {
                entries.Add(new(ShelfEntryKind.Group, "group:" + group.Id, group.Name, group.Count, group.Expanded, group.Id, Manual: true));
                if (group.Expanded) Members(entries, group, manual: true);
            }
            if (shelf.Groups.Any(group => group.Expanded)) entries.Add(new(ShelfEntryKind.RemoveTarget, "groups:remove", "Drop here to remove from group"));
        }
        if (shelf.HistoryCount == 0) return entries;
        entries.Add(new(ShelfEntryKind.HistoryHeader, "history", "Import history", shelf.HistoryCount, shelf.HistoryExpanded));
        if (!shelf.HistoryExpanded) return entries;
        foreach (var section in shelf.History)
        {
            entries.Add(new(ShelfEntryKind.HistorySection, "history:" + section.Id, section.Name, section.Count, section.Expanded, section.Id));
            if (section.Expanded) Members(entries, section, manual: false);
        }
        return entries;
    }

    private static void Members(List<ShelfEntry> entries, ShelfSection section, bool manual)
    {
        var owner = (manual ? "group:" : "history:") + section.Id;
        if (section.Count == 0) entries.Add(new(ShelfEntryKind.Note, owner + ":empty", "Drop a project here or use its context menu.", SectionId: section.Id));
        foreach (var project in section.Rows)
            entries.Add(new(ShelfEntryKind.Member, owner + ":" + project.Id, "", SectionId: section.Id, Project: project, Manual: manual));
    }
}

/// <summary>The Library view's projection and member rows on Windows (design.md §3.4, the Core's <see cref="ProjectShelf"/>).</summary>
internal static class Shelf
{
    /// <summary>Home lists Recent without the open project (its Project and Full take rows show it); the editor lists Recent with
    /// the open project. Both show at most 12, never thinned by groups or history, which list all their members.</summary>
    public static ShelfProjection Project(AppSettings settings, ProjectGroups groups, IReadOnlyList<ProjectGroup> automatic, IEnumerable<RecentProject> recent,
        ProjectGroupReference? open, bool showingHome)
    {
        static ShelfReference Reference(ProjectGroupReference project) => new(project.Id, project.Path);
        var listed = recent.Where(item => !showingHome || open?.Path is not { } path || !item.Path.Equals(path, StringComparison.OrdinalIgnoreCase))
            .Select(item => Reference(item.GroupReference)).ToArray();
        return ProjectShelf.Project(new(showingHome && open is not null ? Reference(open) : null, listed, ShellViewModel.RecentLimit,
            groups.Entries.Select(group => new ShelfGroupInput(group.Id, group.Name, group.Projects.Select(Reference).ToArray(), ShelfExpansion.Group(settings, group.Id))).ToArray(),
            automatic.Select(section => new ShelfGroupInput(section.Id, section.Name, section.Projects.Select(Reference).ToArray(), ShelfExpansion.HistorySection(settings, section.Id))).ToArray(),
            ShelfExpansion.History(settings)));
    }

    /// <summary>A member's second line: its recent row's line when loaded, else Unsaved project, Project missing (no file, or a
    /// file with another project ID) or Can't read project (a file that doesn't read or decode).</summary>
    public static ShelfLine MemberLine(RecentProject? recent, ProjectGroupReference project, string? resolvedPath, Func<string, string?>? projectIdAtPath = null)
    {
        if (resolvedPath is not null) return recent?.ShelfLine ?? new(ShelfLineKind.Meta, "");
        if (project.Path is not { } path) return ProjectShelf.Status(ShelfFileState.Unsaved, false, null, "");
        var state = !File.Exists(path) ? ShelfFileState.ProjectMissing
            : (projectIdAtPath ?? ProjectGroups.ProjectIdAt)(path) is null ? ShelfFileState.ProjectUnreadable : ShelfFileState.ProjectMissing;
        return ProjectShelf.Status(state, false, null, "");
    }
}

/// <summary>The footer's keyed parts (design.md §3.4). An entry whose signature is unchanged keeps its part untouched; a changed
/// entry rebuilds inside its own part, so keyboard focus can stay on it; new keys add parts and gone keys remove theirs. The
/// footer is never cleared and rebuilt.</summary>
internal sealed class ShelfFooterParts<T> where T : class
{
    private readonly Dictionary<string, T> parts = new(StringComparer.Ordinal);
    private readonly Dictionary<string, string> signatures = new(StringComparer.Ordinal);

    public void Sync(IList<T> children, IReadOnlyList<(string Key, string Signature)> next, Func<string, T> create, Action<string, T> rebuild)
    {
        var wanted = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var (key, signature) in next) wanted[key] = signature;
        foreach (var gone in signatures.Keys.Where(key => !wanted.ContainsKey(key)).ToArray()) signatures.Remove(gone);
        VoxClip.App.Controls.KeyedParts.Reconcile(children, parts, next.Select(item => item.Key).ToArray(), create, (key, part) =>
        {
            if (signatures.TryGetValue(key, out var built) && built == wanted[key]) return;
            signatures[key] = wanted[key];
            rebuild(key, part);
        });
    }

    /// <summary>Redraws every part in place on the next sync (a theme change).</summary>
    public void Invalidate() => signatures.Clear();
}

/// <summary>Display models for Groups and Import history members (design.md §3.4). A member listed in Recent shares its live
/// Recent row; any other member gets its own model, made once per path and loaded on its own, and never joins Recent.</summary>
internal sealed class ShelfMemberModels
{
    private readonly Dictionary<string, RecentProject> own = new(StringComparer.OrdinalIgnoreCase);

    /// <summary>The members' own models, outside Recent.</summary>
    public IReadOnlyCollection<RecentProject> Own => own.Values;

    public (RecentProject Model, bool IsNew) For(string path, IEnumerable<RecentProject> recent)
    {
        if (recent.FirstOrDefault(item => item.Path.Equals(path, StringComparison.OrdinalIgnoreCase)) is { } listed) return (listed, false);
        if (own.TryGetValue(path, out var model)) return (model, false);
        model = new RecentProject(path, ProjectShelf.Title(null, path));
        own[path] = model;
        return (model, true);
    }

    /// <summary>Forgets the own models of members no longer shown outside Recent.</summary>
    public void Keep(IEnumerable<string> paths)
    {
        var shown = paths.ToHashSet(StringComparer.OrdinalIgnoreCase);
        foreach (var gone in own.Keys.Where(path => !shown.Contains(path)).ToArray()) own.Remove(gone);
    }
}

/// <summary>Titles cut in the middle to their real column (design.md §3.4): the whole title when it fits, else the longest
/// head…tail cut that fits, so nothing trims its end a second time.</summary>
internal static class ShelfText
{
    public static string Fit(string text, double width, Func<string, double> measure)
    {
        if (measure(text) <= width) return text;
        var best = "…";
        for (int low = 1, high = new System.Globalization.StringInfo(text).LengthInTextElements - 1; low <= high;)
        {
            var limit = (low + high) / 2;
            var candidate = ProjectShelf.MiddleTruncated(text, limit);
            if (measure(candidate) <= width) { best = candidate; low = limit + 1; }
            else high = limit - 1;
        }
        return best;
    }
}
