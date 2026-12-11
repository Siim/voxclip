#pragma warning disable CS1591
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Domain.Clips;

public sealed record StyleKit(string Id, string Name, int Version, ClipStyle ClipStyle,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Look = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? TitleTemplateId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? MotionTemplateId = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? MusicTaste = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyList<string>? SoundEffectIds = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Intro = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Outro = null,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] IReadOnlyDictionary<string, JsonElement>? EffectTemplates = null)
{
    public const string MigrationId = "my-style";
    private const int FileLimit = 262_144;

    public static StyleKit Create(string id, string name, ClipStyle clipStyle) =>
        new(id, name, 1, clipStyle with { CaptionPicks = new Dictionary<string, ClipCaptionPick>() });

    public string Summary() => string.Join(" · ", new[] { ClipStyle.Captions, Look, MusicTaste, $"{ClipStyle.MaxLengthSec} s" }
        .Where(value => value is not null));

    public string MentionName() => string.Join('-', new string(Name.ToLowerInvariant()
        .Select(character => char.IsAsciiLetterOrDigit(character) ? character : '-').ToArray())
        .Split('-', StringSplitOptions.RemoveEmptyEntries)) is { Length: > 0 } slug ? slug : Id;

    internal static bool ValidId(string? value) => value is { Length: <= 80 } && ClipStyle.IsSlug(value);

    public void Validate()
    {
        static void Check(bool condition, string field)
        {
            if (!condition) throw new StyleKitException(field);
        }
        Check(ValidId(Id), "id");
        Check(!string.IsNullOrWhiteSpace(Name) && Name.EnumerateRunes().Count() <= 80 && !Name.Any(char.IsControl), "name");
        Check(Version > 0, "version");
        Check(ClipStyle is not null, "clipStyle");
        Check(ClipStyle!.Shapes is not null, "clipStyle.shapes");
        Check(ClipStyle.CaptionPicks is { Count: 0 }, "clipStyle.captionPicks");
        ClipStyle.Validate();
        foreach (var (field, value) in new (string, string?)[] { ("look", Look), ("titleTemplateId", TitleTemplateId),
            ("motionTemplateId", MotionTemplateId), ("intro", Intro), ("outro", Outro) })
            if (value is not null) Check(ValidId(value) || field == "look" && ClipColorGrade.IsPresetId(value), field);
        if (MusicTaste is not null) Check(MusicTaste.EnumerateRunes().Count() <= 1000, "musicTaste");
        if (SoundEffectIds is not null)
            Check(SoundEffectIds.Count <= 32 && SoundEffectIds.Distinct(StringComparer.Ordinal).Count() == SoundEffectIds.Count &&
                SoundEffectIds.All(ValidId), "soundEffectIds");
        if (EffectTemplates is not null)
            foreach (var (key, value) in EffectTemplates)
                Check(key is "title" or "overlay-text" or "look" or "zoom" or "sound" && value.ValueKind == JsonValueKind.Object,
                    $"effectTemplates.{key}");
    }

    internal static StyleKit ReadFile(string path)
    {
        using var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
        if (file.Length > FileLimit) throw new StyleKitException("file size");
        var buffer = new byte[FileLimit + 1];
        var count = file.ReadAtLeast(buffer, buffer.Length, false);
        return Read(buffer.AsSpan(0, count));
    }

    public static StyleKit Read(ReadOnlySpan<byte> data)
    {
        if (data.Length > FileLimit) throw new StyleKitException("file size");
        StyleKit kit;
        try
        {
            using var document = JsonDocument.Parse(data.ToArray());
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) throw new StyleKitException("JSON");
            if (root.TryGetProperty("musicTaste", out var music) && music.ValueKind == JsonValueKind.Null)
                throw new StyleKitException("musicTaste");
            if (root.TryGetProperty("clipStyle", out var style) && style.ValueKind == JsonValueKind.Object &&
                style.TryGetProperty("tone", out var tone) && tone.ValueKind == JsonValueKind.Null)
                throw new StyleKitException("clipStyle.tone");
            kit = root.Deserialize(StyleKitJsonContext.Default.StyleKit) ?? throw new StyleKitException("JSON");
        }
        catch (JsonException error) { throw new StyleKitException(error.Path is null or "$" ? "JSON" : error.Path.TrimStart('$', '.')); }
        kit.Validate();
        return kit;
    }

    public byte[] Data()
    {
        Validate();
        var data = JsonSerializer.SerializeToUtf8Bytes(this, StyleKitJsonContext.Default.StyleKit);
        if (data.Length > FileLimit) throw new StyleKitException("file size");
        return data;
    }

    public Project Recording(Project project)
    {
        Validate();
        return project with { StyleKit = this };
    }

    public Project Applying(Project project, IReadOnlySet<string> captionStyles, string? targetClipId = null, ClipLookLibrary? looks = null)
    {
        var next = Recording(project);
        var style = ClipStyle with { CaptionPicks = project.ClipStyle?.CaptionPicks ?? ClipStyle.CaptionPicks };
        if ((targetClipId ?? project.Edits.ActiveClipId) is not { } clipId || !project.Edits.Clips.Any(clip => clip.Id == clipId))
            return ClipStyleCard.Choose(next, style, captionStyles);
        next = next with { ClipStyle = style with { Captions = project.ClipStyle?.Captions ?? "auto" } };
        if (style.FixedCaptionStyle is { } caption && (caption == "off" || captionStyles.Contains(caption)) &&
            (!style.CaptionPicks.TryGetValue(clipId, out var existing) || !existing.ByUser || existing.StyleId != caption))
        {
            var current = project.CaptionsFor(clipId);
            next = ClipCaptionStyles.Restoring(next, clipId, new(caption, "")
            {
                By = "user", Overrides = current.StyleId == caption && current.Overrides.ValueKind == JsonValueKind.Object ? current.Overrides : null
            });
        }
        else if (style.Captions == "auto" && IsNewerThan(project.StyleKit) &&
            project.StyleKit?.ClipStyle.FixedCaptionStyle is { } previousCaption &&
            style.CaptionPicks.TryGetValue(clipId, out var previousPick) && previousPick.ByUser && previousPick.StyleId == previousCaption)
            next = ClipCaptionStyles.Restoring(next, clipId, null);
        if (Look is { } look && looks?.Look(look) is not null)
        {
            var amount = EffectTemplates?.TryGetValue("look", out var template) == true && template.ValueKind == JsonValueKind.Object &&
                template.TryGetProperty("amount", out var value) && value.ValueKind == JsonValueKind.Number && value.TryGetInt32(out var expected) ? expected : 100;
            next = ClipControlsProject.SettingLookPreset(look, amount, null, clipId, next, looks);
        }
        else if (Look is "original" or "muted" or "warm" or "bw" && Enum.TryParse<ClipLook>(Look, true, out var choice))
            next = ClipControlsProject.SettingLook(choice, clipId, next);
        return next;
    }

    public bool IsNewerThan(StyleKit? snapshot) => snapshot is not null && Id == snapshot.Id && Version > snapshot.Version;

    public string UpdateNotice(StyleKit snapshot, Project before, Project after)
    {
        var clipId = before.Edits.ActiveClipId;
        var captionsChanged = before.CaptionsFor(clipId).StyleId != after.CaptionsFor(clipId).StyleId;
        var settingsChanged = before.ClipStyle?.SettingsDefault.SameAs(after.ClipStyle?.SettingsDefault) != true;
        var lookChanged = ClipControlsProject.Controls(clipId, before) != ClipControlsProject.Controls(clipId, after);
        var summary = (captionsChanged, settingsChanged, lookChanged) switch
        {
            (true, true, true) => "Updated captions, clip settings and look.",
            (true, true, false) => "Updated captions and clip settings.",
            (true, false, true) => "Updated captions and look.",
            (true, false, false) => "Updated captions.",
            (false, true, true) => "Updated clip settings and look.",
            (false, true, false) => "Updated clip settings.",
            (false, false, true) => "Updated look.",
            _ => $"Updated to {Name}."
        };
        var sentences = new List<string> { summary };
        bool Changed(string key)
        {
            var current = EffectTemplates?.GetValueOrDefault(key) ?? default;
            var previous = snapshot.EffectTemplates?.GetValueOrDefault(key) ?? default;
            return current.ValueKind != previous.ValueKind || current.ValueKind != JsonValueKind.Undefined && !JsonElement.DeepEquals(current, previous);
        }
        bool Has(string key) => EffectTemplates?.ContainsKey(key) == true;
        if (TitleTemplateId != snapshot.TitleTemplateId || Changed("title") || Changed("overlay-text"))
            sentences.Add(TitleTemplateId is not null || Has("title") || Has("overlay-text")
                ? "New title template applies to the next title." : "Cleared the title template.");
        if (MotionTemplateId != snapshot.MotionTemplateId || Changed("zoom"))
            sentences.Add(MotionTemplateId is not null || Has("zoom")
                ? "New motion template applies to the next motion effect." : "Cleared the motion template.");
        if (MusicTaste != snapshot.MusicTaste)
            sentences.Add(MusicTaste is not null ? "New music note applies to the next music choice." : "Cleared the music note.");
        return string.Join(' ', sentences);
    }

    public static string? EffectPart(AgentEffectCard card) => card.CatalogueLook is not null ? "look" : card.Effect?.Kind switch
    {
        "title" => "title", "lowerThird" or "sticker" => "overlay-text", "colourLook" => "look",
        "motionTemplate" => "zoom", "sound" => "sound", _ => card.Motion is null ? null : "zoom"
    };

    public StyleKit Saving(AgentEffectCard card)
    {
        var part = EffectPart(card) ?? throw new StyleKitException("effect");
        var next = this;
        var fields = new Dictionary<string, JsonElement>();
        if (card.CatalogueLook is { } look)
        {
            next = next with { Look = look.Id };
            fields["look"] = JsonSerializer.SerializeToElement(look.Id, StyleKitJsonContext.Default.String);
            fields["amount"] = JsonSerializer.SerializeToElement(look.Amount, StyleKitJsonContext.Default.Int32);
        }
        else if (card.Effect is { } effect)
        {
            var raw = JsonSerializer.SerializeToElement(effect, StyleKitJsonContext.Default.ClipEffect);
            foreach (var key in new[] { "kind", "text", "position", "animation", "scale", "template", "look", "gainDb" })
                if (raw.TryGetProperty(key, out var value)) fields[key] = value;
            if (part is "title" or "overlay-text") next = next with { TitleTemplateId = part };
            if (part == "look") next = next with { Look = effect.Look };
            if (part == "zoom") next = next with { MotionTemplateId = "motion-template" };
            if (effect.Sound is { Source: "bundled", Id: { } id } && ValidId(id))
            {
                next = next with { SoundEffectIds = (SoundEffectIds ?? []).Append(id).Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal).ToArray() };
                fields["id"] = JsonSerializer.SerializeToElement(id, StyleKitJsonContext.Default.String);
            }
        }
        else if (card.Motion is { } motion)
        {
            next = next with { MotionTemplateId = "zoom" };
            fields["keyframes"] = JsonSerializer.SerializeToElement(motion.Keyframes, StyleKitJsonContext.Default.IReadOnlyListMotionKeyframe);
        }
        var effects = new Dictionary<string, JsonElement>(EffectTemplates ?? new Dictionary<string, JsonElement>())
        {
            [part] = JsonSerializer.SerializeToElement(fields, StyleKitJsonContext.Default.DictionaryStringJsonElement)
        };
        return next with { EffectTemplates = effects };
    }
}

public sealed class StyleKitException(string field) : FormatException($"Couldn't read the style kit: {field}.")
{
    public string Field { get; } = field;
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase,
    DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull, WriteIndented = true,
    UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow)]
[JsonSerializable(typeof(StyleKit))]
[JsonSerializable(typeof(ClipEffect))]
[JsonSerializable(typeof(IReadOnlyList<MotionKeyframe>))]
[JsonSerializable(typeof(Dictionary<string, JsonElement>))]
internal partial class StyleKitJsonContext : JsonSerializerContext;
