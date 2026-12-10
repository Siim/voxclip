#pragma warning disable CS1591
using System.Text.RegularExpressions;
using System.Text.Json.Nodes;

namespace VoxClip.Core.Domain.Editing;

public sealed record ResolvedSkill(string Name, string Text);

public sealed partial class SkillLibrary
{
    public static IReadOnlyList<string> Categories { get; } = Array.AsReadOnly(new[] { "Clips", "Story and pacing", "Sound", "Picture and captions", "Posting" });
    public sealed record Entry(string Name, string Description, string Category, string? Runs, ResolvedSkill? Resolved, string? Reason);
    private sealed record Source(string Name, string Description, string Category, string? Runs, string[] Bases, string Body, bool Valid);
    private sealed record Resolution(string? Text, string? Reason, HashSet<string>? Cycle = null);
    public IReadOnlyList<Entry> Entries { get; }

    public static SkillLibrary Load(string shared, string data) => new(Read(Path.Combine(shared, "skills")), Read(Path.Combine(data, "skills")));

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

    public SkillLibrary(IReadOnlyDictionary<string, string> shipped, IReadOnlyDictionary<string, string> creator)
    {
        var sources = new Dictionary<string, Source>(StringComparer.Ordinal);
        foreach (var (folder, markdown) in shipped.OrderBy(pair => pair.Key, StringComparer.Ordinal)
                     .Concat(creator.OrderBy(pair => pair.Key, StringComparer.Ordinal)))
        {
            var source = Parse(folder, markdown);
            sources[source.Name] = source;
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
            return new Entry(source.Name, source.Description, source.Category, source.Runs,
                result.Text is { } text ? new(source.Name, text) : null, result.Reason);
        }).ToArray();
    }

    public IReadOnlyList<Entry> Matching(string query) => Entries.Where(entry =>
        entry.Name.Contains(query.Trim(), StringComparison.OrdinalIgnoreCase) ||
        entry.Description.Contains(query.Trim(), StringComparison.OrdinalIgnoreCase)).ToArray();

    private static Source Parse(string folder, string markdown)
    {
        var lines = markdown.Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n').Split('\n');
        var end = lines[0] == "---" ? Array.IndexOf(lines, "---", 1) : -1;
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

    private static Dictionary<string, string> Read(string root)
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
}
