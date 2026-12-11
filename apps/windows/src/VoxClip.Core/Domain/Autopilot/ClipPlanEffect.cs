using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.Core.Domain.Autopilot;

/// <summary>One reasoned effect proposal anchored to an inclusive span of transcript items.</summary>
public sealed class ClipPlanEffect
{
    private static JsonElement Element(JsonObject value)
    {
        using var document = JsonDocument.Parse(value.ToJsonString());
        return document.RootElement.Clone();
    }

    /// <summary>Maximum proposals per plan.</summary>
    public const int MaximumEntries = 12;
    /// <summary>The shared effect kind.</summary>
    public string Kind { get; }
    /// <summary>The first spoken word's transcript index.</summary>
    public int StartWord { get; }
    /// <summary>The last spoken word's transcript index.</summary>
    public int EndWord { get; }
    /// <summary>Why the effect helps on that beat.</summary>
    public string Reason { get; }
    private readonly string payloadKey;
    private readonly JsonNode payload;
    private readonly JsonObject shape;
    private double? FadeIn => AiJson.Number(shape["fadeIn"]);
    private double? FadeOut => AiJson.Number(shape["fadeOut"]);
    internal string? TemplateName => Kind == "motionTemplate" ? AiJson.String(payload["name"]) : null;
    internal string? TitleText => Kind == "motionTitle" ? AiJson.String(payload)
        : TemplateName == "titleCard" ? AiJson.String(payload["text"]) : null;
    internal double? PartSpeed => Kind == "speedForPart" ? AiJson.Number(payload) : null;

    private ClipPlanEffect(string kind, int startWord, int endWord, string reason, string payloadKey, JsonNode payload, JsonObject shape)
    {
        Kind = kind; StartWord = startWord; EndWord = endWord; Reason = reason;
        this.payloadKey = payloadKey; this.payload = payload.DeepClone();
        this.shape = shape;
    }

    private static string[] ShapeKeys(string kind) => kind switch
    {
        "zoom" or "punchIn" or "blur" => ["region"],
        "motionTitle" or "lowerThird" or "bRoll" => ["fadeIn", "fadeOut", "region"],
        "speedForPart" => [],
        "soundEffect" => ["fadeIn", "fadeOut", "gainDb", "soundFrom", "volume"],
        _ => ["fadeIn", "fadeOut"],
    };

    private static ClipEffectRect? ReadRegion(JsonNode? value) => value is JsonObject { Count: 4 } rect &&
        AiJson.Number(rect["x"]) is { } x && AiJson.Number(rect["y"]) is { } y &&
        AiJson.Number(rect["width"]) is { } width && AiJson.Number(rect["height"]) is { } height && ClipEffects.RectIsValid(Element(rect))
        ? new(x, y, width, height) : null;

    private static string? PayloadKey(string? kind) => kind switch
    {
        "zoom" or "punchIn" => "scale",
        "motionTitle" or "lowerThird" or "emojiPop" => "text",
        "motionTemplate" => "template",
        "soundEffect" => "query", "illustration" => "prompt", "colourLook" => "look", "speedForPart" => "rate",
        "blur" => "rect",
        "bRoll" or "screenshot" or "videoStack" => "footage",
        _ => null
    };

    /// <summary>The canonical plan entry, with just the payload for its kind.</summary>
    public JsonObject ToJson()
    {
        var result = (JsonObject)shape.DeepClone();
        result["kind"] = Kind; result["startWord"] = StartWord; result["endWord"] = EndWord;
        result["reason"] = Reason; result[payloadKey] = payload.DeepClone();
        return result;
    }

    private static string? Line(JsonNode? value, int limit) => AiJson.String(value) is { Length: > 0 } text && text == text.Trim() &&
        text.EnumerateRunes().Count() <= limit && !text.EnumerateRunes().Any(rune => Rune.GetUnicodeCategory(rune) is
            UnicodeCategory.Control or UnicodeCategory.LineSeparator or UnicodeCategory.ParagraphSeparator) ? text : null;

    /// <summary>Reads a valid canonical entry, or null for a malformed proposal.</summary>
    public static ClipPlanEffect? Read(JsonNode? raw)
    {
        if (raw is not JsonObject item || AiJson.String(item["kind"]) is not { } kind ||
            // A present payload must hold a value, so a blur's `rect: null` is refused even beside a mark region (the tool schema).
            PayloadKey(kind) is not { } key || (item.ContainsKey(key) ? item[key] : kind == "blur" ? item["region"] : null) is not { } payload ||
            AiJson.Integer(item["startWord"]) is not { } start || start < 0 ||
            AiJson.Integer(item["endWord"]) is not { } end || end < start || Line(item["reason"], 240) is not { } reason) return null;
        var shape = new JsonObject();
        var allowed = ShapeKeys(kind);
        var fadeLimit = kind is "bRoll" or "screenshot" or "videoStack" ? 2 : 5;
        foreach (var (name, value) in item)
        {
            if (name == key || name is "kind" or "startWord" or "endWord" or "reason") continue;
            if (!allowed.Contains(name) || value is null) return null;
            if (name == "region" && ReadRegion(value) is null) return null;
            if (name is "fadeIn" or "fadeOut" && !(AiJson.Number(value) is >= 0 and var fade && fade <= fadeLimit)) return null;
            if (name == "gainDb" && AiJson.Number(value) is not (>= -30 and <= 6)) return null;
            if (name == "soundFrom" && !(AiJson.Number(value) is >= 0 and var offset && double.IsFinite(offset))) return null;
            if (name == "volume")
            {
                if (value is not JsonArray { Count: >= 1 and <= ItemShape.MaximumGainPoints } points) return null;
                var previous = -1;
                foreach (var node in points)
                {
                    if (node is not JsonObject { Count: 2 } point || AiJson.Integer(point["word"]) is not { } word ||
                        word < start || word > end || word <= previous || AiJson.Number(point["db"]) is not (>= -60 and <= 12)) return null;
                    previous = word;
                }
            }
            shape[name] = value.DeepClone();
        }
        var valid = kind switch
        {
            "zoom" or "punchIn" => AiJson.Number(payload) is >= 1.05 and <= ClipAutopilotMapping.MaximumZoomScale,
            "motionTitle" or "lowerThird" => Line(payload, 80) is not null,
            "emojiPop" => Line(payload, 16) is not null,
            "motionTemplate" => MotionTemplate.Read(payload) is not null,
            "soundEffect" => Line(payload, 120) is not null,
            "blur" => payload is JsonObject { Count: 4 } rect &&
                new[] { "x", "y", "width", "height" }.All(key => AiJson.Number(rect[key]) is not null) &&
                ClipEffects.RectIsValid(Element(rect)),
            "illustration" => Line(payload, 500) is not null,
            "colourLook" => AiJson.String(payload) is "original" or "muted" or "warm" or "bw",
            "speedForPart" => AiJson.Number(payload) is >= 0.5 and <= 2,
            "bRoll" or "screenshot" or "videoStack" => Footage(payload) is not null,
            _ => false
        };
        return valid ? new(kind, start, end, reason, key, payload, shape) : null;
    }

    private static FootageSelection? Footage(JsonNode value) => value is JsonObject { Count: 2 } fields &&
        AiJson.String(fields["sourceKey"]) is { } key && Regex.IsMatch(key, @"\A[A-Za-z0-9_-]{1,128}\z") &&
        AiJson.Number(fields["start"]) is { } start && double.IsFinite(start) && start >= 0 ? new(key, start) : null;

    /// <summary>Resolves a companion effect only if its kept anchors and selected recording fit.</summary>
    public ProjectFootage? FootagePlacement(string id, string clipId, WordSpan scope,
        Func<int, (double Start, double End)?> anchor, Func<int, bool> isCut, IReadOnlyDictionary<string, double> sources)
    {
        if (Kind is not ("bRoll" or "screenshot" or "videoStack") || Footage(payload) is not { } selection ||
            !sources.TryGetValue(selection.SourceKey, out var length) || StartWord < scope.Start || EndWord > scope.End ||
            anchor(StartWord) is not { } first || anchor(EndWord) is not { } last ||
            last.End - first.Start is not (>= 0.1 and <= 60) || Enumerable.Range(StartWord, EndWord - StartWord + 1).Any(isCut)) return null;
        var placement = new ProjectFootage(id, clipId, Kind, first.Start, last.End, selection)
            { FadeInSeconds = FadeIn, FadeOutSeconds = FadeOut, Region = ReadRegion(shape["region"]) };
        return placement.Fits(length) ? placement : null;
    }

    internal static ClipPlanEffect? ProviderEntry(JsonNode? raw)
    {
        if (raw is not JsonObject item || AiJson.String(item["kind"]) is not { } kind || PayloadKey(kind) is not { } key) return null;
        var projected = new JsonObject();
        foreach (var name in new[] { "kind", "startWord", "endWord", "reason", key }) projected[name] = item[name]?.DeepClone();
        foreach (var name in ShapeKeys(kind)) if (item[name] is { } value) projected[name] = value.DeepClone();
        if (projected["template"] is JsonObject template)
        {
            if (AiJson.String(template["name"]) == "counter") template.Remove("text");
            else { template.Remove("from"); template.Remove("to"); }
            if (AiJson.String(template["position"]) == "") template.Remove("position");
        }
        return Read(projected);
    }

    /// <summary>Resolves kept words to a reviewable render operation or asset request.</summary>
    public ClipAutopilotOperation? Operation(string id, string clipId, WordSpan scope,
        Func<int, (double Start, double End)?> anchor, Func<int, bool> isCut, IReadOnlySet<string> stickers)
    {
        var maxDuration = Kind == "blur" ? 60.0 : 5.0;
        if (StartWord < scope.Start || EndWord > scope.End || anchor(StartWord) is not { } first || anchor(EndWord) is not { } last ||
            Enumerable.Range(StartWord, EndWord - StartWord + 1).Any(isCut) ||
            !double.IsFinite(first.Start) || !double.IsFinite(last.End) || first.Start < 0 || last.End - first.Start is not (>= 0.1 and var span) || span > maxDuration) return null;

        if (Kind is "zoom" or "punchIn")
        {
            var scale = AiJson.Number(payload)!.Value;
            MotionKeyframe Frame(double progress, double amount = 1) => new(progress, amount, 0.5, 0.5);
            MotionKeyframe[] frames = Kind == "zoom" ? [Frame(0), Frame(0.28, scale), Frame(0.7, scale), Frame(1)] : [Frame(0, scale), Frame(1, scale)];
            return new(id, ClipAutopilotDecision.Zoom, new ClipAutopilotAction.Motion(new(id, clipId, first.Start, last.End, frames)
                { Region = ReadRegion(shape["region"]) }), Reason);
        }
        if (Kind is "colourLook" or "speedForPart")
        {
            var timed = new JsonObject { ["id"] = id, ["clipId"] = clipId, ["kind"] = Kind, ["start"] = first.Start,
                ["end"] = last.End, [payloadKey] = payload.DeepClone() };
            WriteFades(timed);
            using var document = JsonDocument.Parse(timed.ToJsonString());
            return new(id, Kind == "colourLook" ? ClipAutopilotDecision.Look : ClipAutopilotDecision.Stretch,
                new ClipAutopilotAction.Effect(document.RootElement.Clone()), Reason);
        }
        if (Kind == "blur")
        {
            var blur = new JsonObject
            {
                ["id"] = id, ["clipId"] = clipId, ["kind"] = Kind, ["start"] = first.Start, ["end"] = last.End,
                ["rect"] = (shape["region"] ?? payload).DeepClone(), ["tracking"] = "none", ["track"] = new JsonArray()
            };
            return new(id, ClipAutopilotDecision.Blur, new ClipAutopilotAction.Effect(Element(blur)), Reason);
        }
        if (Kind == "soundEffect" && shape["soundFrom"] is null && shape["volume"] is null &&
            AskClaudeValidator.BundledSound(AiJson.String(payload)!.ToLowerInvariant()) is { } sound)
        {
            var wire = new JsonObject
            {
                ["id"] = id, ["clipId"] = clipId, ["kind"] = "sound", ["start"] = first.Start,
                ["end"] = first.Start + sound["durationSeconds"]!.GetValue<double>(), ["sound"] = sound,
                ["gainDb"] = AiJson.Number(shape["gainDb"]) ?? AskClaudeValidator.DefaultSoundGainDb
            };
            WriteFades(wire);
            return new(id, ClipAutopilotDecision.Sound, new ClipAutopilotAction.Effect(Element(wire)), Reason);
        }
        if (Kind is "soundEffect" or "illustration")
        {
            var volume = shape["volume"] as JsonArray;
            GainPoint[]? points = volume?.Select(point => anchor(AiJson.Integer(point!["word"])!.Value) is { } position
                ? new GainPoint(position.Start - first.Start, AiJson.Number(point["db"])!.Value) : new(double.NaN, 0)).ToArray();
            if (points is not null && !ItemShape.ValidGainPoints(points)) return null;
            return new(id, Kind == "soundEffect" ? ClipAutopilotDecision.Sound : ClipAutopilotDecision.Overlay,
                new ClipAutopilotAction.Asset(id, Kind, clipId, first.Start, last.End, AiJson.String(payload)!) {
                    Shape = new(FadeIn, FadeOut, points), GainDb = AiJson.Number(shape["gainDb"]), SoundFrom = AiJson.Number(shape["soundFrom"]) }, Reason);
        }
        if (Kind is not ("motionTitle" or "lowerThird" or "emojiPop" or "motionTemplate")) return null;
        var overlay = new JsonObject { ["id"] = id, ["clipId"] = clipId, ["start"] = first.Start, ["end"] = last.End };
        WriteFades(overlay);
        if (Kind == "motionTemplate")
        {
            var template = (JsonObject)payload.DeepClone();
            if (TemplateName != "titleCard") template["position"] ??= "auto";
            overlay["kind"] = Kind;
            overlay["template"] = template;
        }
        else
        {
            var text = AiJson.String(payload)!;
            if (Kind == "emojiPop" && !stickers.Contains(text)) return null;
            var (kind, position, animation) = Kind switch
            {
                "motionTitle" => ("title", "top", "rise"), "lowerThird" => ("lowerThird", "bottom", "rise"), _ => ("sticker", "topRight", "pop")
            };
            overlay["kind"] = kind; overlay["text"] = text; overlay["position"] = position; overlay["animation"] = animation;
            if (shape["region"] is { } region) overlay["rect"] = region.DeepClone();
            if (kind == "sticker") overlay["scale"] = 1;
        }
        using var stored = JsonDocument.Parse(overlay.ToJsonString());
        return new(id, ClipAutopilotDecision.Overlay, new ClipAutopilotAction.Effect(stored.RootElement.Clone()), Reason);
    }

    private void WriteFades(JsonObject target)
    {
        if (FadeIn is { } fadeIn) target["fadeInSeconds"] = fadeIn;
        if (FadeOut is { } fadeOut) target["fadeOutSeconds"] = fadeOut;
    }

    internal ClipAutopilotOperation? Operation(string id, string clipId, WordSpan scope, IReadOnlyList<TimedWord> words,
        IReadOnlySet<string> cut, IReadOnlySet<int> tightenedAfter, IReadOnlySet<string> stickers,
        IReadOnlyDictionary<string, double>? sources = null)
    {
        if (EndWord >= words.Count || tightenedAfter.Any(index => StartWord <= index && index < EndWord)) return null;
        if (sources is not null && Kind is "bRoll" or "screenshot" or "videoStack")
        {
            var placement = FootagePlacement(id, clipId, scope,
                index => words[index] is { Kind: WordKind.Word } word ? (word.Start, word.End) : null,
                index => cut.Contains(words[index].Id), sources);
            return placement is null ? null : new(id, ClipAutopilotDecision.Overlay, new ClipAutopilotAction.Footage(placement), Reason);
        }
        return Operation(id, clipId, scope, index => words[index] is { Kind: WordKind.Word } word &&
            double.IsFinite(word.Start) && double.IsFinite(word.End) && word.End > word.Start ? (word.Start, word.End) : null,
            index => cut.Contains(words[index].Id), stickers);
    }
}
