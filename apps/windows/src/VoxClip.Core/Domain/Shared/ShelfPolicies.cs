using System.Globalization;
using System.Text;

namespace VoxClip.Core.Domain.Shared;

/// <summary>One searchable file occurrence, with a trusted ID only when known.</summary>
public sealed record ShelfCandidate(string? Id, string? Path, string? Title)
{
    /// <summary>Stable automation identity shared by matching copies.</summary>
    public string FilterId => Id is null ? "explorer.row.filterPath." + ShelfSearch.Encode(Path ?? "") : "explorer.row.filter." + Id;
}

/// <summary>A manual group in display order, independent of disclosure.</summary>
public sealed record ShelfMembership(string Id, string Name, IReadOnlyList<string> Ids);

/// <summary>Literal shelf search over uncapped occurrences.</summary>
public static class ShelfSearch
{
    /// <summary>Index of the first matching occurrence and all its memberships.</summary>
    public sealed record Hit(int Index, string[] Groups, string? Secondary);

    /// <summary>Escapes path bytes for an automation identifier.</summary>
    public static string Encode(string path)
    {
        var result = new StringBuilder();
        foreach (var value in Encoding.UTF8.GetBytes(path))
            if (char.IsAsciiLetterOrDigit((char)value) || (char)value is '_' or '-') result.Append((char)value);
            else result.Append('%').Append(value.ToString("X2", CultureInfo.InvariantCulture));
        return result.ToString();
    }

    private static string Fold(string text)
    {
        var result = new StringBuilder();
        foreach (var rune in text.Normalize(NormalizationForm.FormD).EnumerateRunes())
            if (Rune.GetUnicodeCategory(rune) != UnicodeCategory.NonSpacingMark) result.Append(Rune.ToUpperInvariant(rune));
        return result.ToString();
    }

    /// <summary>Indexes memberships before matching and deduplicates only hits.</summary>
    public static IReadOnlyList<Hit> Match(string query, IReadOnlyList<ShelfCandidate> files, IEnumerable<ShelfMembership> manual)
    {
        var needle = Fold(query.Trim());
        if (needle.Length == 0) return [];
        var memberships = manual.DistinctBy(group => group.Id)
            .SelectMany(group => group.Ids.Distinct().Select(id => (id, group))).ToLookup(pair => pair.id, pair => pair.group);
        var seen = new HashSet<(string?, string?)>();
        var hits = new List<Hit>();
        for (var index = 0; index < files.Count; index++)
        {
            var file = files[index];
            ShelfMembership[] groups = file.Id is null ? [] : memberships[file.Id].ToArray();
            var leaf = file.Path?.Split('/', '\\').Last() ?? "";
            var fields = groups.Select(group => group.Name).Prepend(leaf).Prepend(ProjectShelf.Title(file.Title, file.Path));
            if (!fields.Any(field => Fold(field).Contains(needle, StringComparison.Ordinal))) continue;
            if (!seen.Add((file.Id, file.Id is null ? file.Path : null))) continue;
            hits.Add(new(index, groups.Select(group => group.Id).ToArray(), groups.Length == 0 ? null : string.Join(" · ", groups.Select(group => group.Name))));
        }
        return hits;
    }
}

/// <summary>Retains the initial library position across edits to one query.</summary>
public sealed class ShelfFilterSession<TBookmark>
{
    private TBookmark? original;
    /// <summary>The active filter, empty in library mode.</summary>
    public string Query { get; private set; } = "";
    /// <summary>Returns the original bookmark when leaving the filter.</summary>
    public TBookmark? Update(string text, TBookmark bookmark)
    {
        if (string.IsNullOrWhiteSpace(text))
        {
            Query = "";
            var restore = original;
            original = default;
            return restore;
        }
        if (Query.Length == 0) original = bookmark;
        Query = text;
        return default;
    }
}

/// <summary>An observed file outcome and the corresponding invocation route.</summary>
public sealed record ShelfDiagnosis(string State, string? Cause, string? Warning, string Action)
{
    /// <summary>Classifies an off-thread probe, distinguishing missing files from read errors.</summary>
    public static ShelfDiagnosis Classify(string? read, string? decode = null, string? media = null) => read switch
    {
        null => new("unsaved", "unsaved", "Unsaved project", "explain"),
        "pending" => new("checking", null, null, "wait"),
        "notFound" => new("projectMissing", read, "Project missing", "repair"),
        "read" when decode == "valid" => media switch
        {
            "notFound" => new("videoMissing", "mediaNotFound", "Video not found", "openAndRelinkMedia"),
            "ready" => new("available", null, null, "open"),
            _ => new("videoUnreadable", "mediaUnreadable", "Can't read video", "openAndRelinkMedia"),
        },
        _ => new("projectUnreadable", read == "read" ? "decodeFailed" : read, "Can't read project", "repair"),
    };

    /// <summary>Classifies the complete reference union before visibility rules.</summary>
    public static string Library(IEnumerable<ShelfDiagnosis> items)
    {
        var result = "firstRun";
        foreach (var item in items)
        {
            if (item.Action is "open" or "openAndRelinkMedia") return "library";
            if (item.Action == "wait") result = "checking";
            else if (result == "firstRun") result = "recovery";
        }
        return result;
    }
}

/// <summary>File-safe decisions for repairing stored references.</summary>
public static class ShelfRecovery
{
    /// <summary>Finds the nearest reachable directory without crossing a volume boundary.</summary>
    public static (string? Path, string? Reason) Parent(string? path, string? root, Func<string, bool> reachable)
    {
        if (path is null) return (null, "This project hasn't been saved.");
        const string unavailable = "No parent folder is reachable.";
        if (string.IsNullOrEmpty(root)) return (null, unavailable);
        var separator = root[0] == '/' ? '/' : '\\';
        var prefix = root.EndsWith(separator) ? root : root + separator;
        while (path != root && path.StartsWith(prefix, StringComparison.Ordinal))
        {
            path = path[..Math.Max(root.Length, path.LastIndexOf(separator))];
            if (reachable(path)) return (path, null);
        }
        return (null, unavailable);
    }

    /// <summary>Applies a fully decoded candidate only while its source still owns the reference.</summary>
    public static string? Locate(Dictionary<string, List<ShelfReference>> stores, string source, ShelfReference target, string? path, string? decodedId)
    {
        if (path is null || !stores.TryGetValue(source, out var owner) || !owner.Contains(target)) return null;
        if (decodedId is null) return "Can't read project";
        if (decodedId != target.Id) return "This is a different project. Choose the original project.";
        foreach (var (key, records) in stores)
            for (var index = 0; index < records.Count; index++)
                if (records[index].Id == target.Id && (key != "recent" || records[index].Path == target.Path))
                    records[index] = records[index] with { Path = path };
        return null;
    }

    /// <summary>The outcome of a read that found no file, from that file's <see cref="Parent"/>: "notFound", or "readError" while its
    /// drive or share can't be reached, because the file may still be there.</summary>
    public static string NotFound(string? parent) => parent is null ? "readError" : "notFound";

    /// <summary>The verified copy (open now, then Recent) that stands for a group member while nothing, or another project, is at its own
    /// path. Null when the member's own path holds. Only an opened project saves the result (design.md §3.4).</summary>
    public static string? VerifiedPath(ShelfReference member, string read, string? foundId, IEnumerable<ShelfReference> verified)
    {
        if (string.IsNullOrEmpty(member.Id)) return null;
        if (member.Path is not null && read != "notFound" && (read != "read" || foundId is null || foundId == member.Id)) return null;
        var copies = verified.Where(copy => copy.Id == member.Id && copy.Path is not null).ToArray();
        return copies.Any(copy => copy.Path == member.Path) ? null : copies.FirstOrDefault()?.Path;
    }

    /// <summary>What a click does once its own read of the project file ends: "open", "repair", or "recheck" for a Recent file that
    /// changed since its row loaded. A member never opens another project.</summary>
    public static string Opening(string read, string? foundId, string? expectedId, bool member)
    {
        if (read != "read" || foundId is null) return "repair";
        if (expectedId is null || expectedId == foundId) return "open";
        return member ? "repair" : "recheck";
    }

    /// <summary>Takes back one Locate or removal and leaves later edits alone. Returns false, changing nothing, when the edit is out of
    /// date: its list is gone, the located file moved on, or the list has that project again (Recent, which lists files: that file).</summary>
    public static bool Undo(Dictionary<string, List<ShelfReference>> stores, IReadOnlyDictionary<string, List<ShelfReference>> before,
        IReadOnlyDictionary<string, List<ShelfReference>> after)
    {
        static bool SameFile(ShelfReference first, ShelfReference second) => string.Equals(first.Path, second.Path, StringComparison.OrdinalIgnoreCase);
        var restored = new Dictionary<string, List<ShelfReference>>();
        foreach (var (key, original) in before)
        {
            var expected = after[key];
            if (original.SequenceEqual(expected)) continue;
            if (!stores.TryGetValue(key, out var records)) return false;
            // A Recent file's project ID may still be loading, so Recent is matched by file.
            var recent = key == "recent";
            var current = records.ToList();
            for (var index = 0; index < original.Count; index++)
            {
                var old = original[index];
                if (expected.Exists(item => recent ? SameFile(item, old) : item == old)) continue;
                if (original.Count > expected.Count)
                {
                    if (current.Exists(item => recent ? SameFile(item, old) : item.Id == old.Id)) return false;
                    current.Insert(Math.Min(index, current.Count), old);
                }
                else
                {
                    var slot = current.FindIndex(item => recent ? SameFile(item, expected[index]) : item == expected[index]);
                    if (slot < 0) return false;
                    current[slot] = old;
                }
            }
            restored[key] = current;
        }
        foreach (var (key, records) in restored) stores[key] = records;
        return true;
    }

    /// <summary>A scoped inverse that does not snapshot unrelated settings.</summary>
    public sealed record Removal(string Source, int Index, ShelfReference Target, string Label, string Notice)
    {
        /// <summary>Restores the removed reference at its previous position.</summary>
        public void Restore(Dictionary<string, List<ShelfReference>> stores)
        {
            if (stores.TryGetValue(Source, out var records) && !records.Contains(Target)) records.Insert(Math.Min(Index, records.Count), Target);
        }
    }

    /// <summary>Removes one occurrence and returns its inline notice and inverse.</summary>
    public static Removal? Remove(Dictionary<string, List<ShelfReference>> stores, string source, ShelfReference target, string title, string group)
    {
        if (!stores.TryGetValue(source, out var records)) return null;
        var index = records.IndexOf(target);
        if (index < 0) return null;
        records.RemoveAt(index);
        var name = source switch { "recent" => "Recent", "imports" => "Import history", _ => group };
        var label = source is "recent" or "imports" ? "Remove from list" : "Remove from " + group;
        return new(source, index, target, label, $"Removed “{title}” from {name}.");
    }
}

/// <summary>Windows sidebar layout in logical pixels, independent of persistence.</summary>
public sealed class ShelfDock(double? preference = null)
{
    private bool narrow;
    /// <summary>Preferred expanded width, even while hidden.</summary>
    public double Width { get; private set; } = Clamp(preference ?? 224);
    /// <summary>Whether the editor temporarily uses the project rail.</summary>
    public bool Rail { get; private set; }
    /// <summary>True only on entry into narrow Home.</summary>
    public bool AutoClose { get; private set; }
    /// <summary>User choice retained across temporary rail layouts.</summary>
    public bool Open { get; set; } = true;
    /// <summary>Whether the dock splitter is available.</summary>
    public bool Enabled => Open && !Rail;
    /// <summary>Space reserved beside the workspace.</summary>
    public double Occupied => Rail ? 48 : Open ? Width : 0;
    /// <summary>Normalizes the expanded preference, defaulting invalid values to 224.</summary>
    public static double Clamp(double value) => double.IsFinite(value) ? Math.Clamp(value, 220, 320) : 224;
    /// <summary>Commits an expanded width without persisting a rail or closed size.</summary>
    public double Commit(double value) => Enabled ? Width = Clamp(value) : Width;
    /// <summary>Applies the total client width without changing the saved preference.</summary>
    public void Measure(double? client, bool home)
    {
        AutoClose = false;
        if (client is not > 0) return;
        Rail = !home && client < 1200;
        AutoClose = home && client < 1000 && !narrow;
        narrow = home && client < 1000;
        if (AutoClose) Open = false;
    }
}
