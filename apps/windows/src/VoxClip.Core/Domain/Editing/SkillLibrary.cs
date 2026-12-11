#pragma warning disable CS1591
using System.Text.RegularExpressions;
using VoxClip.Core.Services.Project;
using System.Text.Json.Nodes;
using System.Text.Json;
using System.Text.Json.Serialization;
using VoxClip.Core.Services.Settings;

namespace VoxClip.Core.Domain.Editing;

public sealed record ResolvedSkill(string Name, string Text)
{
    internal string TasteBlock(string heading = "The creator's skill for this request:") => $"{heading} {Name}\n{Text}";
}

public sealed partial class SkillLibrary
{
    public const string ClaudeMode = "Claude mode";
    public const string FindClips = "Find clips";
    public const string ShowreelShape = "Showreel shape";
    public const string SingleStretchShape = "Single stretch shape";
    public const string MakeItPostable = "Make it postable";
    public const string LookChoices = "Look choices";
    public const string BRollChoices = "B-roll choices";
    public static IReadOnlyList<string> Runs { get; } = Array.AsReadOnly(new[] { ClaudeMode, FindClips, ShowreelShape, SingleStretchShape, MakeItPostable, LookChoices, BRollChoices });
    public sealed record FallbackNotice(string Name, string Text);
    public sealed record Binding(ResolvedSkill Skill, string? Notice)
    {
        internal FallbackNotice? Fallback => Notice is { } text ? new(Skill.Name, text) : null;
    }
    public static IReadOnlyList<string> Categories { get; } = Array.AsReadOnly(new[] { "Clips", "Story and pacing", "Sound", "Picture and captions", "Posting" });
    public sealed record Preference(
        [property: JsonPropertyName("enabled"), JsonRequired] bool Enabled = true,
        [property: JsonPropertyName("starred"), JsonRequired] bool Starred = false);
    public sealed record Entry(string Name, string Description, string Category, string? Runs, ResolvedSkill? Resolved,
        string? Reason, string Markdown, IReadOnlyList<string> Bases, bool HasShipped, bool IsOverride, Preference Preference)
    {
        internal string Folder { get; init; } = Name;
    }
    private sealed record Source(string Name, string Description, string Category, string? Runs, string[] Bases, string Body, bool Valid);
    private sealed record Resolution(string? Text, string? Reason, HashSet<string>? Cycle = null);
    public IReadOnlyList<Entry> Entries { get; }
    private readonly IReadOnlyList<Entry> shippedEntries;

    public static SkillLibrary Load(string shared, string? data)
    {
        if (data is null) return new(Read(Path.Combine(shared, "skills")), new Dictionary<string, string>());
        var root = Path.Combine(data, "skills");
        Dictionary<string, Preference>? preferences;
        try { preferences = SkillEditorStore.ReadPreferences(Path.Combine(root, "preferences.json")); }
        catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or JsonException) { preferences = null; }
        return new(Read(Path.Combine(shared, "skills")), Read(root), preferences);
    }

    internal static SkillLibrary ForRequests(string shared) => Load(shared,
        TestProcess.IsRunning && string.IsNullOrEmpty(Environment.GetEnvironmentVariable("VOXCLIP_DATA_DIR")) ? null : DataLocations.Resolve().Root);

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
        shippedEntries = ResolveEntries(shipped, new Dictionary<string, string>(), null);
        Entries = creator.Count == 0 && (preferences is null || preferences.Count == 0)
            ? shippedEntries : ResolveEntries(shipped, creator, preferences);
    }

    private HashSet<string> ValidCreatorOverrides => Entries
        .Where(entry => entry.IsOverride && entry.Preference.Enabled && entry.Resolved is not null)
        .Select(entry => entry.Name).ToHashSet(StringComparer.Ordinal);

    private IEnumerable<Entry> EffectiveEntries(string run) => Entries
        .Where(entry => entry.Preference.Enabled && entry.Resolved is not null && Actions(entry.Runs).Contains(run));

    public IReadOnlyList<ResolvedSkill> Choices(string run) => !Runs.Contains(run) ? [] :
        EffectiveEntries(run).Select(entry => entry.Resolved!).Concat(ActiveShippedChoices(run))
            .DistinctBy(skill => skill.Name, StringComparer.Ordinal).OrderBy(skill => skill.Name, StringComparer.Ordinal).ToArray();

    public IReadOnlyList<ResolvedSkill> CreatorChoices(string run) => !Runs.Contains(run) ? [] :
        EffectiveEntries(run).Where(entry => entry.IsOverride).Select(entry => entry.Resolved!)
            .OrderBy(skill => skill.Name, StringComparer.Ordinal).ToArray();

    public Binding? Bind(string run, string? preferred = null)
    {
        if (!Runs.Contains(run)) return null;
        var effective = EffectiveEntries(run).ToArray();
        var shipped = ActiveShippedChoices(run).ToArray();
        var defaultName = ShippedChoices(run).FirstOrDefault()?.Name;
        if (preferred is not null)
        {
            // An enabled, valid choice that no longer declares this action has moved: the action runs as if nothing were chosen.
            if (Entries.FirstOrDefault(entry => entry.Name == preferred && entry.IsOverride && entry.Preference.Enabled) is { Resolved: { } chosen } choice)
                return Actions(choice.Runs).Contains(run) ? new(chosen, null) : Bind(run);
            var fallback = shipped.FirstOrDefault(choice => choice.Name == preferred) ?? shipped.FirstOrDefault()
                ?? effective.FirstOrDefault(entry => entry.Name == defaultName)?.Resolved;
            return fallback is null ? null : new(fallback, UnavailableNotice(fallback, run));
        }
        var selected = (effective.FirstOrDefault(entry => entry.IsOverride)
            ?? effective.FirstOrDefault(entry => entry.Name == defaultName) ?? effective.FirstOrDefault())?.Resolved;
        if (selected is not null) return new(selected, null);
        if (shipped.FirstOrDefault() is { } fallbackShipped)
            return new(fallbackShipped, UnavailableNotice(fallbackShipped, run));
        return null;
    }

    /// <summary>A fallback notice names the text that went out: the shipped recipe, or the creator's own override of the default.</summary>
    private string UnavailableNotice(ResolvedSkill fallback, string run) => ShippedChoices(run).Contains(fallback)
        ? $"Using the shipped skill {fallback.Name} because your skill is unavailable."
        : $"Using your skill {fallback.Name} because your chosen skill is unavailable.";

    internal Binding? Bind(string run, string? preferred, int? contextTokens, Func<string, int> estimate)
    {
        var binding = Bind(run, preferred);
        if (binding is null || contextTokens is not { } context || estimate(binding.Skill.Text) <= context / 4) return binding;
        var shipped = ShippedChoices(run).ToArray();
        if (shipped.Contains(binding.Skill)) return binding;
        var overridden = ValidCreatorOverrides;
        var eligible = shipped.Where(skill => skill.Name == binding.Skill.Name || !overridden.Contains(skill.Name)).ToArray();
        var fallback = eligible.FirstOrDefault(skill => skill.Name == binding.Skill.Name) ?? eligible.FirstOrDefault()
            ?? (shipped.FirstOrDefault()?.Name is { } defaultName
                ? Choices(run).FirstOrDefault(skill => skill.Name == defaultName && estimate(skill.Text) <= context / 4) : null);
        if (fallback is not null)
            return new(fallback, $"Your {binding.Skill.Name} skill is too long for this model, so VoxClip used {(shipped.Contains(fallback) ? "the shipped one" : $"your {fallback.Name}")}.");
        return shipped.Length == 0 ? binding : null;
    }

    private IEnumerable<ResolvedSkill> ActiveShippedChoices(string run)
    {
        var overridden = ValidCreatorOverrides;
        return ShippedChoices(run).Where(skill => !overridden.Contains(skill.Name));
    }

    private IEnumerable<ResolvedSkill> ShippedChoices(string run) =>
        shippedEntries.Where(entry => Actions(entry.Runs).Contains(run)).Select(entry => entry.Resolved).OfType<ResolvedSkill>();

    private static IReadOnlyList<Entry> ResolveEntries(IReadOnlyDictionary<string, string> shipped, IReadOnlyDictionary<string, string> creator,
        IReadOnlyDictionary<string, Preference>? preferences)
    {
        var sources = new Dictionary<string, Source>(StringComparer.Ordinal);
        var shippedSources = new Dictionary<string, Source>(StringComparer.Ordinal);
        var files = new Dictionary<string, (string Folder, string Markdown)>(StringComparer.Ordinal);
        var shippedNames = new HashSet<string>(StringComparer.Ordinal);
        var creatorNames = new HashSet<string>(StringComparer.Ordinal);
        foreach (var (library, names) in new[] { (shipped, shippedNames), (creator, creatorNames) })
        {
            foreach (var (folder, markdown) in library.OrderBy(pair => pair.Key, StringComparer.Ordinal))
            {
                var source = Parse(folder, markdown);
                sources[source.Name] = source;
                if (ReferenceEquals(names, shippedNames)) shippedSources[source.Name] = source;
                files[source.Name] = (folder, markdown);
                names.Add(source.Name);
            }
        }

        var resolved = new Dictionary<string, Resolution>(StringComparer.Ordinal);
        Resolution Resolve(Source source, bool local, List<string> path)
        {
            var name = source.Name;
            var key = (local ? "creator/" : "shipped/") + name;
            if (resolved.TryGetValue(key, out var cached)) return cached;
            if (path.IndexOf(name) is var cycleStart && cycleStart >= 0)
                return new(null, "Skill inheritance contains a cycle.", path.Skip(cycleStart).ToHashSet(StringComparer.Ordinal));
            if (!source.Valid) return new(null, "This skill has an invalid header.");
            var parts = new List<string>();
            path.Add(name);
            try
            {
                foreach (var basis in source.Bases)
                {
                    if (Inherit(basis, path) is not { } inherited) return new(null, $"Base skill is missing: {basis}.");
                    if (inherited.Text is not { } text)
                        return inherited.Cycle?.Contains(name) == true ? inherited : new(null, $"Base skill is unavailable: {basis}.");
                    parts.Add(text);
                }
            }
            finally { path.RemoveAt(path.Count - 1); }
            parts.Add(source.Body);
            return resolved[key] = new(string.Join("\n\n---\n\n", parts), null);
        }

        // A base resolves through its effective entry: the creator's recipe while it is on and valid, otherwise the shipped
        // recipe of that name. Off or invalid creator text is never inherited.
        Resolution? Inherit(string name, List<string> path)
        {
            if (creatorNames.Contains(name) && sources.TryGetValue(name, out var own))
            {
                if (preferences?.GetValueOrDefault(name)?.Enabled ?? true)
                {
                    var result = Resolve(own, true, path);
                    if (result.Text is not null || !shippedSources.ContainsKey(name)) return result;
                }
                else if (!shippedSources.ContainsKey(name)) return new(null, $"Base skill is unavailable: {name}.");
            }
            return shippedSources.TryGetValue(name, out var basis) ? Resolve(basis, false, path) : null;
        }

        return sources.Values.OrderBy(source => source.Name, StringComparer.Ordinal).Select(source =>
        {
            var result = Resolve(source, creatorNames.Contains(source.Name), []);
            var file = files[source.Name];
            var preference = preferences?.GetValueOrDefault(source.Name) ?? new();
            return new Entry(source.Name, source.Description, source.Category, source.Runs,
                result.Text is { } text ? new(source.Name, text) : null, result.Reason, file.Markdown, source.Bases,
                shippedNames.Contains(source.Name), creatorNames.Contains(source.Name), preference) { Folder = file.Folder };
        }).ToArray();
    }

    public IReadOnlyList<Entry> Matching(string query) => Search(query).Where(entry => entry.Preference.Enabled)
        .OrderByDescending(entry => entry.Preference.Starred).ToArray();

    public IReadOnlyList<Entry> Search(string query) => Entries.Where(entry =>
        entry.Name.Contains(query.Trim(), StringComparison.OrdinalIgnoreCase) ||
        entry.Description.Contains(query.Trim(), StringComparison.OrdinalIgnoreCase)).ToArray();

    public ResolvedSkill? EnabledSkill(string name) => Entries.FirstOrDefault(entry => entry.Name == name && entry.Preference.Enabled)?.Resolved;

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
            valid && named && categorized && description.Length > 0 && body.Length > 0 && bases.All(SkillName().IsMatch)
            && Actions(fields.GetValueOrDefault("runs")).All(Runs.Contains));
    }

    private static string[] Actions(string? runs) => runs?.Split(',', StringSplitOptions.TrimEntries) ?? [];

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
