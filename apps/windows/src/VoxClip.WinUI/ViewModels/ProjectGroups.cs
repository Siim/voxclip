using System.Globalization;
using System.Text.Json;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

internal sealed record ProjectGroupReference(string Id, string? Path)
{
    [System.Text.Json.Serialization.JsonIgnore]
    public bool Verified => !string.IsNullOrWhiteSpace(Id) && !Id.Equals(Path, StringComparison.OrdinalIgnoreCase);
}
internal sealed record ProjectGroup(string Id, string Name, List<ProjectGroupReference> Projects);
internal sealed record ImportedProject(ProjectGroupReference Reference, DateTimeOffset Created, string? Folder);
internal sealed record ProjectGroupOffer(string ProjectId, string ConnectorId, string Name);
internal sealed record GroupMenuItem(string Title, bool Enabled, string? Reason);
internal sealed record GroupDropOutcome(string Label, string? Glyph, bool Changes, string? Notice);
internal sealed record GroupDropItem(ProjectGroupReference Project, string? Source, string Title);
internal sealed record ShelfNotice(string Text, JsonElement? Undo, JsonElement? After = null)
{
    public bool AppliesTo(ProjectGroups current) => After is null || JsonElement.DeepEquals(After.Value, current.Encode());

    public ShelfNotice Feedback(string text) => Undo is null ? new(text, null) : this;

    public ShelfNotice Repair(Func<ProjectGroups, bool> repair)
    {
        if (Undo is not { } before || After is not { } after) return this;
        var oldGroups = ProjectGroups.Decode(before);
        var newGroups = ProjectGroups.Decode(after);
        repair(oldGroups);
        repair(newGroups);
        return this with { Undo = oldGroups.Encode(), After = newGroups.Encode() };
    }
}

/// <summary>Group edits from the header's context menu and from drops (design.md §3.4), shared with the Mac through
/// shared/fixtures/project-groups/group-edits.json.</summary>
internal static class GroupEdits
{
    /// <summary>Deletes a group; every project and Recent stay. Returns the Undo line, or null when nothing changed.</summary>
    public static string? Delete(ProjectGroups groups, string id) =>
        groups.Entries.FirstOrDefault(group => group.Id == id) is { } group && groups.Delete(id) ? $"Deleted “{group.Name}”." : null;

    /// <summary>Moves a group up (-1) or down (1). Returns the Undo line, or null when nothing changed.</summary>
    public static string? Move(ProjectGroups groups, string id, int by) =>
        groups.Entries.FirstOrDefault(group => group.Id == id) is { } group && groups.Move(id, by) ? $"Moved “{group.Name}” {(by < 0 ? "up" : "down")}." : null;

    /// <summary>Drops projects on a manual group (adds; the source membership stays) or, with a null target, on the remove target
    /// (removes from the source group only). A drop that changes nothing returns what to say inline.</summary>
    public static (bool Changed, string? Notice) Drop(ProjectGroups groups, IEnumerable<GroupDropItem> items, string? target)
    {
        var changed = false;
        string? notice = null;
        foreach (var item in items)
        {
            var outcome = groups.DropOutcome(item.Project, item.Title, item.Source, target);
            if (!outcome.Changes)
            {
                notice ??= outcome.Notice;
                continue;
            }
            if (target is not null) changed |= groups.Add(target, item.Project);
            else if (item.Source is { } source) changed |= groups.Remove(source, item.Project.Id);
        }
        return (changed, changed ? null : notice);
    }
}

/// <summary>The connector's group suggestion for the open project, shared by the window's panel.</summary>
internal sealed class ProjectGroupSidebarState
{
    public ProjectGroupOffer? Offer { get; private set; }
    public event Action? OfferChanged;

    public void SetOffer(ProjectGroupOffer? next)
    {
        if (next == Offer) return;
        Offer = next;
        OfferChanged?.Invoke();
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

    public static ProjectGroups Read(AppSettings settings) => settings.Values.TryGetValue(Key, out var value) ? Decode(value) : new([]);

    /// <summary>Keep every valid group, reserving stored IDs before assigning keys to collisions.</summary>
    public static ProjectGroups Decode(JsonElement value)
    {
        try
        {
            var stored = value.Deserialize<List<ProjectGroup>>(Json) ?? [];
            var valid = stored.Where(group => group is { Id: not null, Name: not null, Projects: not null }).ToList();
            var reserved = valid.Select(group => group.Id).ToHashSet(StringComparer.Ordinal);
            var seen = new HashSet<string>(StringComparer.Ordinal);
            string UniqueId(string id)
            {
                if (seen.Add(id)) return id;
                for (var suffix = 2; ; suffix++)
                {
                    var candidate = $"{id}-{suffix}";
                    if (reserved.Add(candidate)) return candidate;
                }
            }
            return new(valid.Select(group => group with
            {
                Id = UniqueId(group.Id),
                Projects = group.Projects.Where(project => project is { Id: not null }).ToList(),
            }).ToList());
        }
        catch (JsonException) { return new([]); }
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
        if (!project.Verified || index < 0 || entries[index].Projects.Any(existing => Matches(existing, project))) return false;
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

    /// <summary>A group header's context menu (design.md §3.4): Rename, Move Up, Move Down and Delete Group. The move items stay at
    /// the ends, disabled with their reason.</summary>
    public IReadOnlyList<GroupMenuItem> HeaderMenu(string id)
    {
        var index = entries.FindIndex(group => group.Id == id);
        if (index < 0) return [];
        bool first = index == 0, last = index == entries.Count - 1;
        return
        [
            new("Rename", true, null),
            new("Move Up", !first, first ? "This is the first group." : null),
            new("Move Down", !last, last ? "This is the last group." : null),
            new("Delete Group", true, null),
        ];
    }

    /// <summary>What dropping <paramref name="project"/>, dragged out of group <paramref name="source"/> or from anywhere else, on
    /// group <paramref name="target"/> does; a null target is the remove target, which takes it out of its source group only. A
    /// drop that changes nothing says so.</summary>
    public GroupDropOutcome DropOutcome(ProjectGroupReference project, string title, string? source, string? target)
    {
        if (!project.Verified) return new("Open the project to verify it.", null, false, "Open the project to verify it.");
        if (target is null)
        {
            var from = source is null ? null : entries.FirstOrDefault(group => group.Id == source);
            var member = from?.Projects.Any(item => Matches(item, project)) ?? false;
            return new($"Remove from {from?.Name ?? "group"}", "minus", member, null);
        }
        if (entries.FirstOrDefault(group => group.Id == target) is not { } to) return new("", null, false, null);
        if (to.Projects.Any(item => Matches(item, project))) return new($"Already in {to.Name}", null, false, $"“{title}” is already in {to.Name}.");
        return new($"Add to {to.Name}", "plus", true, null);
    }

    /// <summary>The project a row's membership menu acts on: a Recent row's own project, or the open project for the Project and
    /// Full take rows.</summary>
    public static ProjectGroupReference? MembershipTarget(SidebarRow row, ProjectGroupReference? open) => row.Kind switch
    {
        SidebarKind.Recent or SidebarKind.ActivityRow => row.Recent?.GroupReference,
        SidebarKind.Project or SidebarKind.FullTake => open,
        _ => null,
    };

    public static bool Matches(ProjectGroupReference first, ProjectGroupReference second) => first.Verified && second.Verified
        ? first.Id == second.Id : first.Path is not null && first.Path.Equals(second.Path, StringComparison.OrdinalIgnoreCase);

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

    /// <summary>The Core's <see cref="ShelfRecovery.VerifiedPath"/> for a member whose own file is <paramref name="file"/>.</summary>
    public static string? VerifiedPath(ProjectGroupReference member, RecentProject? file, IEnumerable<ProjectGroupReference> verified)
    {
        if (!member.Verified) return null;
        var (read, id) = file switch
        {
            { ShelfFile: ShelfFileState.ProjectMissing } => ("notFound", null),
            { ShowsFileGlyph: true } => ("readError", null),
            { IsLoaded: true } => ("read", file.GroupReference.Id),
            _ => ("pending", (string?)null),
        };
        return ShelfRecovery.VerifiedPath(new(member.Id, member.Path), read, id, verified.Select(copy => new ShelfReference(copy.Id, copy.Path)));
    }

    /// <summary>The one way a group takes a moved project's path (design.md §3.4), run when the user has opened that project: each member
    /// that names it at another path is read there again, and <paramref name="save"/> gets the edit for each whose file is gone or holds
    /// another project. The edit leaves a member alone that has changed since.</summary>
    public static Task FollowAsync(ProjectGroups groups, ProjectGroupReference opened, Func<string, Task<(string Read, string? Id)>> read,
        Action<Func<ProjectGroups, bool>> save) =>
        Task.WhenAll(groups.Entries.SelectMany(group => group.Projects).Where(member => member.Id == opened.Id && member.Path != opened.Path).Distinct().ToArray().Select(async member =>
        {
            var (outcome, id) = member.Path is { } path ? await read(path) : ("notFound", null);
            if (ShelfRecovery.VerifiedPath(new(member.Id, member.Path), outcome, id, [new(opened.Id, opened.Path)]) is { } moved)
                save(updated => updated.RepairMembers(item => item == member ? moved : null));
        }));

    /// <summary>Gives each member the path <paramref name="moved"/> has for it; the others stay as they are.</summary>
    public bool RepairMembers(Func<ProjectGroupReference, string?> moved)
    {
        var changed = false;
        foreach (var group in entries)
            for (var index = 0; index < group.Projects.Count; index++)
            {
                if (moved(group.Projects[index]) is not { } path) continue;
                group.Projects[index] = group.Projects[index] with { Path = path };
                changed = true;
            }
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
internal static class ShelfView
{
    internal const string Key = "ui.explorer.view";
    internal static ProjectsPanelViewMode Read(AppSettings settings) =>
        settings.Values.TryGetValue(Key, out var value) && value.ValueKind == JsonValueKind.String && value.GetString() == "activity"
            ? ProjectsPanelViewMode.Activity : ProjectsPanelViewMode.Library;
}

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

    internal static bool Read(AppSettings settings, string key, bool fallback) =>
        settings.Values.TryGetValue(key, out var value) && value.ValueKind is JsonValueKind.True or JsonValueKind.False ? value.GetBoolean() : fallback;
}

/// <summary>Which footer entry the Library view shows under Recent.</summary>
internal enum ShelfEntryKind { GroupsHeader, NameField, Group, Member, Note, RemoveTarget, HistoryHeader, HistorySection, GroupsNotice }

/// <summary>One footer entry, keyed so a refresh can keep it.</summary>
internal sealed record ShelfEntry(ShelfEntryKind Kind, string Key, string Title, int Count = 0, bool Expanded = false, string? SectionId = null,
    ShelfReference? Project = null, bool Manual = false, bool Renaming = false, bool CanUndo = false);

/// <summary>The footer under Recent (design.md §3.4): the GROUPS header with its count and +, the name field only after +, each
/// group with its true count and, when open, its members; the remove target only while a member is dragged; then Import history,
/// collapsed, with its non-empty automatic sections.</summary>
internal static class ShelfFooter
{
    /// <summary>What a footer part's view uses besides the live models it binds; a part rebuilds only when this changes. A group's
    /// part includes its place and every group's name, which its rename check and menu read; the GROUPS header ignores the name
    /// field, so + never rebuilds it.</summary>
    public static string Signature(ShelfEntry entry, ProjectGroups groups, string? member = null) => entry.Kind switch
    {
        ShelfEntryKind.Group when entry.Renaming => "rename:" + entry.SectionId,
        ShelfEntryKind.Group => $"{entry}|{groups.Entries.ToList().FindIndex(group => group.Id == entry.SectionId)}/{groups.Entries.Count}"
            + $"|{string.Join('/', groups.Entries.Select(group => group.Name))}",
        ShelfEntryKind.Member => $"{entry}|{member}",
        _ => entry.ToString(),
    };

    /// <summary>A member row's identifier, scoped by its section: <c>explorer.row.group.&lt;group&gt;.&lt;project&gt;</c> or
    /// <c>explorer.row.history.&lt;section&gt;.&lt;project&gt;</c>.</summary>
    public static string RowAutomationId(ShelfEntry entry) =>
        $"explorer.row.{(entry.Manual ? "group" : "history")}.{entry.SectionId}.{entry.Project?.Id}";

    /// <summary>The footer's entries, each key once. The notice line sits under GROUPS; a group being renamed is marked; the remove
    /// target shows only while a member of manual group <paramref name="dragSource"/> is dragged.</summary>
    public static IReadOnlyList<ShelfEntry> Entries(ShelfProjection shelf, bool groupsExpanded, bool creating, string? dragSource = null,
        string? renaming = null, ShelfNotice? notice = null)
    {
        var entries = new List<ShelfEntry> { new(ShelfEntryKind.GroupsHeader, "groups", "Groups", shelf.Groups.Count, groupsExpanded) };
        if (groupsExpanded)
        {
            if (notice is not null) entries.Add(new(ShelfEntryKind.GroupsNotice, "groups:notice", notice.Text, CanUndo: notice.Undo is not null));
            if (creating) entries.Add(new(ShelfEntryKind.NameField, "groups:new", "Group name"));
            foreach (var group in shelf.Groups)
            {
                entries.Add(new(ShelfEntryKind.Group, "group:" + group.Id, group.Name, group.Count, group.Expanded, group.Id, Manual: true,
                    Renaming: renaming == group.Id));
                if (group.Expanded) Members(entries, group, manual: true);
            }
            if (dragSource is not null && shelf.Groups.FirstOrDefault(group => group.Id == dragSource) is { } source)
                entries.Add(new(ShelfEntryKind.RemoveTarget, "groups:remove", $"Drop here to remove from {source.Name}", SectionId: source.Id));
        }
        if (shelf.HistoryCount == 0) return Distinct(entries);
        entries.Add(new(ShelfEntryKind.HistoryHeader, "history", "Import history", shelf.HistoryCount, shelf.HistoryExpanded));
        if (!shelf.HistoryExpanded) return Distinct(entries);
        foreach (var section in shelf.History)
        {
            entries.Add(new(ShelfEntryKind.HistorySection, "history:" + section.Id, section.Name, section.Count, section.Expanded, section.Id));
            if (section.Expanded) Members(entries, section, manual: false);
        }
        return Distinct(entries);
    }

    /// <summary>Each key once, the first kept, so the keyed footer never sees a repeat.</summary>
    private static List<ShelfEntry> Distinct(List<ShelfEntry> entries) => entries.GroupBy(entry => entry.Key, StringComparer.Ordinal).Select(group => group.First()).ToList();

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
    /// <summary>Recent is keyed by file. Home lists it without the open file (its Project and Full take rows show it); the editor
    /// lists it with the open file. Both show at most 12, never thinned by groups or history, which list all their members.</summary>
    public static ShelfProjection Project(AppSettings settings, ProjectGroups groups, IReadOnlyList<ProjectGroup> automatic, IEnumerable<RecentProject> recent,
        ProjectGroupReference? open, bool showingHome)
    {
        static ShelfReference Reference(ProjectGroupReference project) => new(project.Id, project.Path);
        var listed = recent.Where(item => !showingHome || open?.Path is not { } path || !item.Path.Equals(path, StringComparison.OrdinalIgnoreCase))
            .Select(item => new ShelfReference(item.GroupReference.Id, item.Path)).ToArray();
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

    private readonly Dictionary<ProjectGroupReference, RecentProject> replaced = [];

    /// <summary>A member's row outside its group (Activity): its file's own row, or, when another project has that file name now, a
    /// Project missing row that keeps the member's ID, so the other project is never listed or opened for it.</summary>
    public RecentProject ForMember(ProjectGroupReference member, RecentProject file)
    {
        if (!member.Verified || !file.IsLoaded || file.GroupReference.Id == member.Id) { replaced.Remove(member); return file; }
        if (!replaced.TryGetValue(member, out var row)) replaced[member] = row = RecentProject.MissingMember(member);
        return row;
    }

    /// <summary>Forgets the own models of members no longer shown outside Recent.</summary>
    public void Keep(IEnumerable<string> paths)
    {
        var shown = paths.ToHashSet(StringComparer.OrdinalIgnoreCase);
        foreach (var gone in own.Keys.Where(path => !shown.Contains(path)).ToArray()) own.Remove(gone);
    }
}

/// <summary>Opens a listed project from a click (design.md §3.4). The click reads its own file, so it never waits for the thumbnail
/// workers. A second click on a file that is still opening does nothing. The last click wins: any later one cancels it.</summary>
internal sealed class ShelfOpener
{
    private (string Path, CancellationTokenSource Click)? opening;

    /// <summary>A click on something else, or another way of opening a file, cancels the pending open of any file but
    /// <paramref name="except"/>.</summary>
    public void Cancel(string? except = null)
    {
        if (opening is not { } pending || pending.Path.Equals(except, StringComparison.OrdinalIgnoreCase)) return;
        opening = null;
        pending.Click.Cancel();
    }

    public async Task RunAsync(string path, Func<Task<(string Read, string? Id)>> read, Func<string, string?, CancellationToken, Task> act)
    {
        Cancel(except: path);
        if (opening is not null) return;
        using var click = new CancellationTokenSource();
        opening = (path, click);
        try
        {
            var (outcome, id) = await read();
            if (!click.IsCancellationRequested) await act(outcome, id, click.Token);
        }
        finally { if (opening?.Click == click) opening = null; }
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
