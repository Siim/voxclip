#pragma warning disable CS1591
using System.Text.RegularExpressions;
using System.Text.Json.Nodes;
using System.Text.Json;
using System.Text.Json.Serialization;
using VoxClip.Core.Services.Settings;

namespace VoxClip.Core.Domain.Editing;

public sealed record ResolvedSkill(string Name, string Text);

public sealed partial class SkillLibrary
{
    public static IReadOnlyList<string> Categories { get; } = Array.AsReadOnly(new[] { "Clips", "Story and pacing", "Sound", "Picture and captions", "Posting" });
    public sealed record Preference(
        [property: JsonPropertyName("enabled"), JsonRequired] bool Enabled = true,
        [property: JsonPropertyName("starred"), JsonRequired] bool Starred = false);
    public sealed record BoundRecipe(ResolvedSkill Skill, string? Notice);
    public sealed record Entry(string Name, string Description, string Category, string? Runs, ResolvedSkill? Resolved,
        string? Reason, string Markdown, IReadOnlyList<string> Bases, bool HasShipped, bool IsOverride, Preference Preference)
    {
        internal string Folder { get; init; } = Name;
    }
    private sealed record Source(string Name, string Description, string Category, string? Runs, string[] Bases, string Body, bool Valid);
    private sealed record Resolution(string? Text, string? Reason, HashSet<string>? Cycle = null);
    public IReadOnlyList<Entry> Entries { get; }

    private readonly IReadOnlyDictionary<string, string> shipped;

    public static SkillLibrary Load(string shared, string data)
    {
        var root = Path.Combine(data, "skills");
        Dictionary<string, Preference>? preferences;
        try { preferences = SkillEditorStore.ReadPreferences(Path.Combine(root, "preferences.json")); }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or JsonException) { preferences = null; }
        return new(Read(Path.Combine(shared, "skills")), Read(root), preferences);
    }

    public static IReadOnlyDictionary<string, string> SuggestionBindings(string shared)
    {
        var bindings = new Dictionary<string, string>(StringComparer.Ordinal);
        try
        {
            var rules = JsonNode.Parse(File.ReadAllText(Path.Combine(shared, "data", "agent-suggestion-skills.json"))) as JsonObject;
            if (rules is not null)
                foreach (var (id, value) in rules)
                    if (value is JsonValue scalar && scalar.TryGetValue<string>(out var name)) bindings[id] = name;
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        catch (System.Text.Json.JsonException) { }
        return bindings;
    }

    public SkillLibrary(IReadOnlyDictionary<string, string> shipped, IReadOnlyDictionary<string, string> creator,
        IReadOnlyDictionary<string, Preference>? preferences = null)
    {
        this.shipped = shipped;
        var sources = new Dictionary<string, Source>(StringComparer.Ordinal);
        var files = new Dictionary<string, (string Folder, string Markdown)>(StringComparer.Ordinal);
        var shippedNames = new HashSet<string>(StringComparer.Ordinal);
        var shippedBindings = new Dictionary<string, string?>(StringComparer.Ordinal);
        var creatorNames = new HashSet<string>(StringComparer.Ordinal);
        foreach (var (library, names) in new[] { (shipped, shippedNames), (creator, creatorNames) })
        {
            foreach (var (folder, markdown) in library.OrderBy(pair => pair.Key, StringComparer.Ordinal))
            {
                var source = Parse(folder, markdown);
                sources[source.Name] = source;
                files[source.Name] = (folder, markdown);
                names.Add(source.Name);
                if (ReferenceEquals(names, shippedNames)) shippedBindings[source.Name] = source.Runs;
            }
        }

        var resolved = new Dictionary<string, Resolution>(StringComparer.Ordinal);
        Resolution Resolve(string name, List<string> path)
        {
            if (resolved.TryGetValue(name, out var cached)) return cached;
            if (path.IndexOf(name) is var cycleStart && cycleStart >= 0)
                return new(null, "Skill inheritance contains a cycle.", path.Skip(cycleStart).ToHashSet(StringComparer.Ordinal));
            var source = sources[name];
            if (!source.Valid) return new(null, "This skill has an invalid header.");
            var parts = new List<string>();
            path.Add(name);
            try
            {
                foreach (var basis in source.Bases)
                {
                    if (!sources.ContainsKey(basis)) return new(null, $"Base skill is missing: {basis}.");
                    var inherited = Resolve(basis, path);
                    if (inherited.Text is not { } text)
                        return inherited.Cycle?.Contains(name) == true ? inherited : new(null, $"Base skill is unavailable: {basis}.");
                    parts.Add(text);
                }
            }
            finally { path.RemoveAt(path.Count - 1); }
            parts.Add(source.Body);
            return resolved[name] = new(string.Join("\n\n---\n\n", parts), null);
        }

        Entries = sources.Values.OrderBy(source => source.Name, StringComparer.Ordinal).Select(source =>
        {
            var result = Resolve(source.Name, []);
            var file = files[source.Name];
            var preference = preferences?.GetValueOrDefault(source.Name) ?? new();
            var hasShipped = shippedNames.Contains(source.Name);
            var shippedBinding = shippedBindings.GetValueOrDefault(source.Name);
            var runs = hasShipped && (!preference.Enabled || result.Text is null) ? shippedBinding : source.Runs ?? shippedBinding;
            return new Entry(source.Name, source.Description, source.Category, runs,
                result.Text is { } text ? new(source.Name, text) : null, result.Reason, file.Markdown, source.Bases,
                hasShipped, creatorNames.Contains(source.Name), preference) { Folder = file.Folder };
        }).ToArray();
    }

    public IReadOnlyList<Entry> Matching(string query) => Search(query).Where(entry => entry.Preference.Enabled)
        .OrderByDescending(entry => entry.Preference.Starred).ToArray();

    public IReadOnlyList<Entry> Search(string query) => Entries.Where(entry =>
        entry.Name.Contains(query.Trim(), StringComparison.OrdinalIgnoreCase) ||
        entry.Description.Contains(query.Trim(), StringComparison.OrdinalIgnoreCase)).ToArray();

    public ResolvedSkill? EnabledSkill(string name) => Entries.FirstOrDefault(entry => entry.Name == name && entry.Preference.Enabled)?.Resolved;

    public BoundRecipe? BoundSkill(string action)
    {
        var matches = Entries.Where(entry => entry.Runs == action);
        foreach (var entry in matches)
            if (entry.IsOverride && entry.Preference.Enabled && entry.Resolved is { } skill) return new(skill, null);
        foreach (var entry in matches)
            if (entry.HasShipped && BoundSkillNamed(entry.Name) is { } fallback) return fallback;
        return null;
    }

    public BoundRecipe? BoundSkillNamed(string name)
    {
        if (Entries.FirstOrDefault(entry => entry.Name == name) is not { } entry) return null;
        if (entry.Preference.Enabled && entry.Resolved is { } selected) return new(selected, null);
        var reason = entry.Preference.Enabled ? "invalid" : "off";
        return new SkillLibrary(shipped, new Dictionary<string, string>()).EnabledSkill(name) is { } fallback
            ? new(fallback, $"Using the shipped {name}; yours is {reason}") : null;
    }

    public static string? DraftName(string markdown) => Parse("", markdown) is { Valid: true } source ? source.Name : null;

    /// <summary>
    /// The recipe's lines, split at CR, LF or CRLF alike, the index of the closing <c>---</c> line (-1 without a header),
    /// and the offset where the header ends (after the closing line's break; 0 without a header). Skill parsing and
    /// Approve's header guard both read the header here.
    /// </summary>
    internal static (string[] Lines, int Closing, int End) Header(string markdown)
    {
        var lines = new List<string>();
        var ends = new List<int>();
        var start = 0;
        for (var index = 0; index < markdown.Length; index++)
        {
            var character = markdown[index];
            if (character is not ('\r' or '\n')) continue;
            lines.Add(markdown[start..index]);
            if (character == '\r' && index + 1 < markdown.Length && markdown[index + 1] == '\n') index++;
            ends.Add(index + 1);
            start = index + 1;
        }
        lines.Add(markdown[start..]);
        ends.Add(markdown.Length);
        var closing = lines[0] == "---" ? lines.IndexOf("---", 1) : -1;
        return ([.. lines], closing, closing < 0 ? 0 : ends[closing]);
    }

    private static Source Parse(string folder, string markdown)
    {
        var (lines, end, _) = Header(markdown);
        var fields = new Dictionary<string, string>(StringComparer.Ordinal);
        var valid = end > 0;
        for (var index = 1; index < end; index++)
        {
            var line = lines[index];
            if (line.Length == 0) continue;
            var colon = line.IndexOf(':');
            if (colon < 0 || colon + 1 == line.Length || line[colon + 1] is not (' ' or '\t')) { valid = false; continue; }
            var key = line[..colon];
            var value = line[(colon + 1)..].Trim();
            var block = key == "description" && value is "|" or ">";
            if (block)
            {
                var separator = value == "|" ? "\n" : " ";
                var contents = new List<string>();
                while (index + 1 < end && lines[index + 1].StartsWith("  ", StringComparison.Ordinal))
                    contents.Add(lines[++index][2..].Trim());
                value = string.Join(separator, contents).Trim();
            }
            if (key is not ("name" or "description" or "category" or "extends" or "runs") ||
                value.Length == 0 || (!block && ("&*!|>[]{},\"'".Contains(value[0]) || value.Contains(": ", StringComparison.Ordinal))) ||
                !fields.TryAdd(key, value)) valid = false;
        }
        var name = fields.GetValueOrDefault("name", "");
        var category = fields.GetValueOrDefault("category", "");
        var description = fields.GetValueOrDefault("description", "");
        var bases = fields.TryGetValue("extends", out var extends) ? extends.Split(',').Select(item => item.Trim()).ToArray() : [];
        var body = end > 0 ? string.Join('\n', lines[(end + 1)..]).Trim() : "";
        var named = SkillName().IsMatch(name);
        var categorized = Categories.Contains(category, StringComparer.Ordinal);
        return new(named ? name : folder, description, categorized ? category : Categories[0], fields.GetValueOrDefault("runs"), bases, body,
            valid && named && categorized && description.Length > 0 && body.Length > 0 && bases.All(SkillName().IsMatch));
    }

    internal static Dictionary<string, string> Read(string root)
    {
        var sources = new Dictionary<string, string>(StringComparer.Ordinal);
        try
        {
            foreach (var folder in Directory.EnumerateDirectories(root))
            {
                if (Path.GetFileName(folder).StartsWith('.') || File.GetAttributes(folder).HasFlag(FileAttributes.ReparsePoint)) continue;
                var file = Path.Combine(folder, "SKILL.md");
                if (!File.Exists(file) || (File.GetAttributes(file) & (FileAttributes.Directory | FileAttributes.ReparsePoint)) != 0) continue;
                try { sources.Add(Path.GetFileName(folder), File.ReadAllText(file)); }
                catch (IOException) { sources.Add(Path.GetFileName(folder), ""); }
                catch (UnauthorizedAccessException) { sources.Add(Path.GetFileName(folder), ""); }
            }
        }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
        return sources;
    }

    [GeneratedRegex("^[a-z0-9]+(?:-[a-z0-9]+)*\\z", RegexOptions.CultureInvariant)]
    private static partial Regex SkillName();

    internal static bool IsSkillName(string name) => SkillName().IsMatch(name);
}
