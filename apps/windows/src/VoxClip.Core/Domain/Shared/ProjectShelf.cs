using System.Globalization;

namespace VoxClip.Core.Domain.Shared;

/// <summary>A project the Projects panel lists, joined by its project ID; <see cref="Path"/> is the last known project file.</summary>
public sealed record ShelfReference(string Id, string? Path);

/// <summary>What the panel knows about a project's files (design.md §3.4).</summary>
public enum ShelfFileState
{
    /// <summary>The project file and its video can be read.</summary>
    Available,
    /// <summary>No file at the project's last known path: "Project missing".</summary>
    ProjectMissing,
    /// <summary>The project file is there but can't be read or decoded: "Can't read project".</summary>
    ProjectUnreadable,
    /// <summary>The project reads but its video is gone: "Video not found".</summary>
    VideoMissing,
    /// <summary>The project reads but its video can't be decoded: "Can't read video".</summary>
    VideoUnreadable,
    /// <summary>A reference with no file yet: "Unsaved project".</summary>
    Unsaved,
}

/// <summary>Which job the open project is running.</summary>
public enum ShelfJobKind
{
    /// <summary>Transcribing the take.</summary>
    Transcribing,
    /// <summary>Exporting a clip or the take.</summary>
    Exporting,
}

/// <summary>A running job of the open project, with its fraction when the job is determinate.</summary>
public sealed record ShelfJob(ShelfJobKind Kind, double? Fraction);

/// <summary>Which state a project row's second line shows.</summary>
public enum ShelfLineKind
{
    /// <summary>A missing or unreadable file, in status.warning.</summary>
    Warning,
    /// <summary>The open project has changes waiting for review.</summary>
    Review,
    /// <summary>A running job.</summary>
    Job,
    /// <summary>Duration, day and clip count.</summary>
    Meta,
}

/// <summary>A project row's second line.</summary>
public sealed record ShelfLine(ShelfLineKind Kind, string Text);

/// <summary>A manual group or an automatic import section, with its members in order and whether it is expanded.</summary>
public sealed record ShelfGroupInput(string Id, string Name, IReadOnlyList<ShelfReference> Members, bool Expanded);

/// <summary>Everything one panel view lists: the open take (claimed first), Recent, manual groups and the automatic import
/// sections under Import history.</summary>
public sealed record ShelfInput(ShelfReference? Open, IReadOnlyList<ShelfReference> Recent, int? RecentLimit,
    IReadOnlyList<ShelfGroupInput> Groups, IReadOnlyList<ShelfGroupInput> History, bool HistoryExpanded);

/// <summary>A group or import section as the panel shows it: its true member count, the rows it shows and how many of its
/// members are shown in an earlier section.</summary>
public sealed record ShelfSection(string Id, string Name, int Count, bool Expanded, IReadOnlyList<ShelfReference> Rows, int ShownElsewhere);

/// <summary>One view's rows, each project at most once.</summary>
public sealed record ShelfProjection(IReadOnlyList<ShelfReference> Recent, IReadOnlyList<ShelfSection> Groups,
    IReadOnlyList<ShelfSection> History, int HistoryCount, bool HistoryExpanded);

/// <summary>The Projects panel's Library view (design.md §3.4), the same rules as the Mac Core's, pinned by
/// shared/fixtures/project-groups/shelf-cases.json.</summary>
public static class ProjectShelf
{
    /// <summary>"Needs review": the open project has changes or questions waiting.</summary>
    public const string NeedsReview = "Needs review";

    /// <summary>The words for a file state, or null when the files can be read.</summary>
    public static string? Warning(ShelfFileState file) => file switch
    {
        ShelfFileState.ProjectMissing => "Project missing",
        ShelfFileState.ProjectUnreadable => "Can't read project",
        ShelfFileState.VideoMissing => "Video not found",
        ShelfFileState.VideoUnreadable => "Can't read video",
        ShelfFileState.Unsaved => "Unsaved project",
        _ => null,
    };

    /// <summary>The second line: a file warning, then Needs review, then the running job, then the meta.</summary>
    public static ShelfLine Status(ShelfFileState file, bool needsReview, ShelfJob? job, string meta)
    {
        if (Warning(file) is { } warning) return new(ShelfLineKind.Warning, warning);
        if (needsReview) return new(ShelfLineKind.Review, NeedsReview);
        return job is null ? new(ShelfLineKind.Meta, meta) : new(ShelfLineKind.Job, JobText(job));
    }

    /// <summary>"Transcribing 42%" or "Exporting 62%" when the job is determinate, else "Transcribing" or "Exporting".</summary>
    public static string JobText(ShelfJob job)
    {
        var word = job.Kind == ShelfJobKind.Exporting ? "Exporting" : "Transcribing";
        if (job.Fraction is not { } fraction || !double.IsFinite(fraction)) return word;
        // The small bias keeps 0.29 at 29: its binary value times 100 is 28.999….
        return $"{word} {(int)Math.Floor(Math.Clamp(fraction, 0, 1) * 100 + 1e-9)}%";
    }

    /// <summary>"2:36 · Today · 3 clips", leaving out what is unknown and a count of zero.</summary>
    public static string Meta(string? duration, string? day, int? clips)
    {
        var parts = new[] { duration, day }.Where(part => !string.IsNullOrEmpty(part)).Select(part => part!).ToList();
        if (clips is > 0 and var count) parts.Add($"{count} {(count == 1 ? "clip" : "clips")}");
        return string.Join(" · ", parts);
    }

    /// <summary>The saved title, else the file name without its extension, else "Untitled project".</summary>
    public static string Title(string? saved, string? path)
    {
        if (saved?.Trim() is { Length: > 0 } title) return title;
        var name = path?.Split('/', '\\').LastOrDefault();
        if (string.IsNullOrEmpty(name)) return "Untitled project";
        var dot = name.LastIndexOf('.');
        return dot > 0 ? name[..dot] : name;
    }

    /// <summary>The text cut in the middle to <paramref name="limit"/> characters, keeping its prefix and suffix. Counts
    /// text elements, as the Mac counts characters.</summary>
    public static string MiddleTruncated(string text, int limit)
    {
        var info = new StringInfo(text);
        var length = info.LengthInTextElements;
        if (limit <= 0 || length <= limit) return text;
        var head = limit / 2;
        var tail = (limit - 1) / 2;
        return (head == 0 ? "" : info.SubstringByTextElements(0, head)) + "…" + (tail == 0 ? "" : info.SubstringByTextElements(length - tail, tail));
    }

    /// <summary>Lists each project once per view: the open take first, expanded groups in list order, Recent, then the
    /// expanded import sections. Collapsed groups and sections only count. Empty import sections are left out.</summary>
    public static ShelfProjection Project(ShelfInput input)
    {
        var claims = new Claims();
        if (input.Open is { } open) claims.Claim(open);
        var groups = input.Groups.Select(group => Section(group, group.Expanded, claims)).ToArray();
        var recent = new List<ShelfReference>();
        foreach (var item in input.Recent)
        {
            if (input.RecentLimit is { } limit && recent.Count >= limit) break;
            if (claims.Claim(item)) recent.Add(item);
        }
        var history = input.History.Where(section => section.Members.Count > 0)
            .Select(section => Section(section, input.HistoryExpanded && section.Expanded, claims)).ToArray();
        return new(recent, groups, history, history.Length, input.HistoryExpanded);
    }

    private static ShelfSection Section(ShelfGroupInput group, bool shows, Claims claims)
    {
        var unique = new Claims();
        var members = group.Members.Where(unique.Claim).ToArray();
        if (!shows) return new(group.Id, group.Name, members.Length, group.Expanded, [], 0);
        var rows = members.Where(claims.Claim).ToArray();
        return new(group.Id, group.Name, members.Length, group.Expanded, rows, members.Length - rows.Length);
    }

    /// <summary>The projects a view already shows, by ID or by last known path.</summary>
    private sealed class Claims
    {
        private readonly HashSet<string> ids = new(StringComparer.Ordinal);
        private readonly HashSet<string> paths = new(StringComparer.Ordinal);

        /// <summary>Claims the project and returns true, or returns false when the view already shows it.</summary>
        public bool Claim(ShelfReference project)
        {
            if (ids.Contains(project.Id) || project.Path is { } known && paths.Contains(known)) return false;
            ids.Add(project.Id);
            if (project.Path is { } path) paths.Add(path);
            return true;
        }
    }
}
