using System.Text.Json.Nodes;
using System.Globalization;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Services.LLM;

namespace VoxClip.Core.Services.Project;

/// <summary>Defines the tool schemas shared by the CLI and live agent chat.</summary>
public static class HarnessToolDefinition
{
    internal static IReadOnlyDictionary<string, HarnessTool> AgentTools { get; } = new Dictionary<string, HarnessTool>(StringComparer.Ordinal)
    {
        ["read_transcript"] = HarnessTool.ReadTranscript, ["read_clips"] = HarnessTool.ReadClips,
        ["read_takes"] = HarnessTool.ReadTakes, ["read_decisions"] = HarnessTool.ReadDecisions,
        ["read_frames"] = HarnessTool.ReadFrames, ["propose_timeline"] = HarnessTool.ProposeTimeline,
        ["check"] = HarnessTool.Check, ["find_music"] = HarnessTool.FindMusic,
        ["offer"] = HarnessTool.Offer, ["point_to"] = HarnessTool.PointTo
    };

    internal static JsonArray AgentDefinitions(string sharedRoot)
    {
        var definitions = JsonNode.Parse(File.ReadAllText(Path.Combine(sharedRoot, "schemas", "agent-tools.schema.json")))!["$defs"]!;
        var alternateShape = AlternateShape(sharedRoot);
        var paid = AgentPaidVersions.GenerationEnabled ? AlternateText("paidAlternates", sharedRoot) : null;
        return new([.. AgentTools.Select(tool =>
        {
            if (definitions[tool.Key] is not JsonObject schema) return Create(tool.Key, tool.Value, sharedRoot);
            var definition = new JsonObject { ["name"] = tool.Key, ["inputSchema"] = WithoutRepeatedAlternates(schema.DeepClone(), alternateShape, paid) };
            if (tool.Value == HarnessTool.ProposeTimeline)
            {
                var fonts = ClipAutopilotFonts.Load(sharedRoot).Keys
                    .Select(font => $"{font.Family} ({font.Weight.ToString(CultureInfo.InvariantCulture)})").Order(StringComparer.Ordinal);
                definition["description"] = "A blur requires a known normalized source box; soundEffect queries whoosh, pop and ding use bundled sounds. Supported bundled caption fonts (family and weight): " + string.Join(", ", fonts);
            }
            return definition;
        })]);
    }

    /// <summary>The wording that stands in for an alternate's schema in what the model reads. It names every key a version
    /// can't carry, and lives with the prompt text both platforms share (#114 D1).</summary>
    internal static string AlternateShape(string sharedRoot) => AlternateText("alternateShape", sharedRoot);

    private static string AlternateText(string key, string sharedRoot) =>
        JsonNode.Parse(File.ReadAllText(Path.Combine(sharedRoot, "prompts", "agent-chat.json")))!["request"]![key]!.GetValue<string>();

    /// <summary>
    /// An alternate is a whole timeline, so the schema file repeats the timeline inside every <c>alternates</c> list and
    /// doubles the tool list in every chat prompt; a 32K local model then has no room left. What the model reads names
    /// that shape once. Dispatch still checks every alternate in full. <paramref name="paid"/> replaces the free-only wording
    /// of the list while paid versions can be offered.
    /// </summary>
    private static JsonNode WithoutRepeatedAlternates(JsonNode node, string shape, string? paid)
    {
        switch (node)
        {
            case JsonObject value:
                foreach (var child in value.Select(pair => pair.Value).OfType<JsonNode>().ToArray()) WithoutRepeatedAlternates(child, shape, paid);
                if (value["properties"]?["alternates"] is JsonObject alternates && alternates.ContainsKey("items"))
                {
                    alternates["items"] = new JsonObject { ["type"] = "object", ["description"] = shape };
                    if (paid is not null) alternates["description"] = paid;
                }
                break;
            case JsonArray items:
                foreach (var child in items.OfType<JsonNode>().ToArray()) WithoutRepeatedAlternates(child, shape, paid);
                break;
        }
        return node;
    }

    /// <summary>
    /// The agent definitions as MCP tools. An MCP input schema must be one root object: Claude Code drops a server's whole
    /// tool list when one schema's root is a bare <c>oneOf</c>. A root <c>oneOf</c> becomes one object holding every branch's
    /// properties; each call is still validated against the full schema when it is dispatched.
    /// </summary>
    internal static JsonArray McpDefinitions(string sharedRoot)
    {
        var definitions = AgentDefinitions(sharedRoot);
        foreach (var definition in definitions.OfType<JsonObject>())
        {
            if (definition["inputSchema"] is not JsonObject schema || schema["type"] is not null || schema["oneOf"] is not JsonArray branches) continue;
            var properties = new JsonObject();
            foreach (var branch in branches.OfType<JsonObject>())
                if (branch["properties"] is JsonObject fields)
                    foreach (var (key, value) in fields)
                        if (!properties.ContainsKey(key)) properties[key] = value?.DeepClone();
            definition["inputSchema"] = new JsonObject { ["type"] = "object", ["additionalProperties"] = false, ["properties"] = properties };
        }
        return definitions;
    }

    /// <summary>Builds the definition for a harness tool.</summary>
    public static JsonObject Create(string name, HarnessTool tool, string sharedRoot)
    {
        var (description, schema) = tool switch
        {
            HarnessTool.ReadTranscript => ("Read corrected transcript words with recording labels, project-clock times and zero-based item indices.",
                ObjectSchema(new()
                {
                    ["offset"] = new JsonObject { ["type"] = "integer", ["minimum"] = 0 },
                    ["limit"] = new JsonObject { ["type"] = "integer", ["minimum"] = 1, ["maximum"] = 500 },
                    ["recordingKey"] = new JsonObject { ["type"] = "string", ["description"] = "Preview indices for a companion with a cached local transcript before proposing useRecording." }
                })),
            HarnessTool.ReadClips => ("List clips with kind, ordered parts, recordings, inclusive transcript indices and source spans.", ObjectSchema(new())),
            HarnessTool.ReadTakes => ("Read matched beats, aligned spans, delivery signals and solo runs across spoken recordings.", ObjectSchema(new())),
            HarnessTool.ReadDecisions => ("Read the clip's saved title context, framing, cover, captions, effects and music choices.",
                ObjectSchema(new() { ["clipId"] = new JsonObject { ["type"] = "string" } }, "clipId")),
            HarnessTool.ReadFrames => ("Decode one to four JPEG frames at project seconds: unedited source thumbnails, or with picture finished and a clipId, the clip as its export draws it (crop, look, captions, titles, stickers, B-roll), also with a proposal before anyone keeps it.",
                ObjectSchema(new()
                {
                    ["times"] = new JsonObject { ["type"] = "array", ["minItems"] = 1, ["maxItems"] = 4,
                        ["items"] = new JsonObject { ["type"] = "number", ["minimum"] = 0 } },
                    ["picture"] = new JsonObject { ["type"] = "string", ["enum"] = new JsonArray("source", "finished"),
                        ["description"] = "source (the default): the recording as filmed. finished: the clip's finished frames." },
                    ["clipId"] = new JsonObject { ["type"] = "string", ["description"] = "With picture finished, the clip to draw; it may be left out for a proposal of one clip." },
                    ["proposal"] = new JsonObject { ["type"] = "string", ["description"] = "With picture finished, a proposal nobody has kept yet: a change id from this turn's propose_timeline, or on the command line the staged proposal's id (id#index for one of several timelines on one clip)." }
                }, "times")),
            HarnessTool.ProposeTimeline => ("Stage one to six timelines, each for Keep or Undo in VoxClip. Use newClip and ordered parts for a story or showreel. A blur requires a known normalized source box; soundEffect queries whoosh, pop and ding use bundled sounds. Never applies edits, sends data, spends money or captures consent.", TimelineSchema(sharedRoot)),
            _ => throw new HarnessException("Unknown tool or invalid call.")
        };
        return new() { ["name"] = name, ["description"] = description, ["inputSchema"] = schema,
            ["annotations"] = new JsonObject { ["readOnlyHint"] = tool != HarnessTool.ProposeTimeline, ["destructiveHint"] = false, ["openWorldHint"] = false } };
    }

    private static JsonObject ObjectSchema(JsonObject properties, params string[] required) => new()
    {
        ["type"] = "object", ["additionalProperties"] = false, ["properties"] = properties,
        ["required"] = new JsonArray([.. required.Select(name => JsonValue.Create(name))])
    };

    private static JsonObject TimelineSchema(string root)
    {
        JsonObject Load(string file) => JsonNode.Parse(File.ReadAllText(Path.Combine(root, "schemas", file)))!.AsObject();
        var timeline = Load("harness-timeline.schema.json");
        var effect = Load("clip-plan-effect.schema.json");
        var template = Load("motion-template.schema.json");
        effect.Remove("$id");
        effect.Remove("$schema");
        template.Remove("$id");
        template.Remove("$schema");
        if (timeline["properties"]?["effects"] is not JsonObject effects ||
            effects["items"]?["$ref"]?.GetValue<string>() != "clip-plan-effect.schema.json" ||
            effect["properties"] is not JsonObject effectProperties)
            throw new HarnessException("The harness timeline schema is missing or invalid.");
        effectProperties["template"] = template;
        effects["items"] = effect;
        timeline.Remove("$id");
        timeline.Remove("$schema");
        var series = new JsonObject { ["type"] = "array", ["minItems"] = 1, ["maxItems"] = 6, ["items"] = timeline.DeepClone() };
        var properties = timeline["properties"]!.DeepClone().AsObject();
        properties["timelines"] = series.DeepClone();
        return new() { ["type"] = "object", ["properties"] = properties, ["oneOf"] = new JsonArray(timeline,
            ObjectSchema(new() { ["timelines"] = series }, "timelines")) };
    }
}
