using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Project;

namespace VoxClip.Core.Services.LLM;

internal sealed class AgentChatPrompt
{
    internal string System { get; }
    internal string SchemaName { get; }
    internal JsonObject Schema { get; }
    internal string HarnessSystem { get; }
    internal JsonObject HarnessSchema { get; }
    private readonly string pendingHeading;
    private readonly JsonObject headings;
    private readonly string tools;

    internal AgentChatPrompt(string sharedRoot)
    {
        var prompt = JsonNode.Parse(File.ReadAllText(Path.Combine(sharedRoot, "prompts", "agent-chat.json")));
        if (prompt?["promptVersion"]?.GetValue<int>() != 12 || String(prompt["system"]) is not { } system || String(prompt["mark"]) is not { } mark ||
            prompt["request"] is not JsonObject request || String(prompt["output"]?["name"]) is not { } name ||
            prompt["output"]?["schema"] is not JsonObject schema ||
            schema["properties"]?["calls"]?["items"]?["properties"] is not JsonObject fields)
            throw Invalid("The agent chat prompt is missing or invalid.");
        System = system + "\n\n" + mark;
        HarnessSystem = System + "\n\n" + (String(prompt["harnessSession"]?["system"]) ?? "");
        pendingHeading = String(prompt["harnessSession"]?["pending"]) ?? "Pending turn (data)";
        SchemaName = name;
        headings = request;
        fields["args"] = JsonNode.Parse("""{"type":"object","additionalProperties":false,"required":["json"],"properties":{"json":{"type":"string"}}}""");
        Schema = LlmConnector.HttpStructuredSchema(schema).AsObject();
        var finalSchema = schema.DeepClone().AsObject();
        finalSchema["properties"]!.AsObject().Remove("calls");
        if (finalSchema["required"] is JsonArray required)
            foreach (var call in required.Where(value => String(value) == "calls").ToArray()) required.Remove(call);
        HarnessSchema = LlmConnector.HttpStructuredSchema(finalSchema).AsObject();
        tools = Text(HarnessToolDefinition.AgentDefinitions(sharedRoot));
    }

    internal string HarnessInstruction(AgentTurn turn, JsonNode thread, JsonNode aim, JsonArray steering,
        AgentReviewLevel reviewLevel, bool claude, string recordingNotes = "", StyleKit? projectKit = null, JsonNode? learnings = null)
    {
        var sections = new List<string> { $"{String(headings["thread"]) ?? "Thread"}\n{Text(thread)}",
            $"{String(headings["message"]) ?? "Message"}\n{Text(MessageData(turn.Request, projectKit))}",
            $"{String(headings["aim"]) ?? "Aim"}\n{Text(aim)}{recordingNotes}" };
        if (turn.Changes.Count > 0)
        {
            var changes = new JsonArray([.. turn.Changes.Select(change => new JsonObject { ["id"] = change.Id, ["label"] = change.Label })]);
            var pending = new JsonObject { ["id"] = turn.Id, ["summary"] = turn.Summary, ["changes"] = changes };
            sections.Add($"{pendingHeading}\n{Text(pending)}");
        }
        if (steering.Count > 0) sections.Add($"{String(headings["steer"]) ?? "Steer"}\n{Text(steering)}");
        if (learnings is not null && String(headings["learnings"]) is { } learningsHeading) sections.Add($"{learningsHeading}\n{Text(learnings)}");
        AppendReviewGuidance(sections, reviewLevel, claude);
        return string.Join("\n\n", sections);
    }

    internal string Instruction(JsonNode digest, JsonNode thread, AgentRequest message, JsonNode aim, JsonNode results, JsonArray steering, string? feedback,
        AgentReviewLevel reviewLevel, bool claude, string recordingNotes, JsonNode? learnings = null)
    {
        var sections = new (string Key, string Content)[]
        {
            ("tools", tools), ("project", Text(digest)), ("thread", Text(thread)),
            ("message", Text(MessageData(message))), ("aim", Text(aim) + recordingNotes), ("results", Text(results))
        };
        var blocks = sections.Select(section => $"{String(headings[section.Key]) ?? section.Key}\n{section.Content}").ToList();
        AppendReviewGuidance(blocks, reviewLevel, claude);
        if (learnings is not null && String(headings["learnings"]) is { } learningsHeading) blocks.Add($"{learningsHeading}\n{Text(learnings)}");
        if (String(headings["strictArgs"]) is { } strictArgs) blocks.Add(strictArgs);
        if (steering.Count > 0) blocks.Add($"{String(headings["steer"]) ?? "Steer:"}\n{Text(steering)}");
        if (feedback is not null) blocks.Add(feedback);
        return string.Join("\n\n", blocks);
    }

    private static JsonNode MessageData(AgentRequest message, StyleKit? projectKit = null)
    {
        var kit = message.StyleKit ?? projectKit;
        if (kit?.EffectTemplates is { } templates)
        {
            var bounded = templates.Where(template => Encoding.UTF8.GetByteCount(template.Value.GetRawText()) <= 2_048)
                .ToDictionary(template => template.Key, template => template.Value);
            kit = kit with { EffectTemplates = bounded.Count == 0 ? null : bounded };
        }
        try { kit?.Validate(); }
        catch (Exception error) when (error is StyleKitException or VoxClipException) { kit = null; }
        // The skill recipe travels here as data, like the style kit, never as prompt prose (ADR-R57). The aim is in its own
        // section; a message carries one only when a steer moved the run's aim off the message's own mark (#114 J3).
        return JsonSerializer.SerializeToNode(message with { StyleKit = kit }, AgentChatJsonContext.Default.AgentRequest)!;
    }

    private void AppendReviewGuidance(List<string> blocks, AgentReviewLevel reviewLevel, bool claude)
    {
        var level = claude ? AgentReviewLevel.Less : reviewLevel;
        if (String(headings[AgentPaidVersions.GenerationEnabled ? "paidReviewRule" : "reviewRule"]) is { } reviewRule) blocks.Add(reviewRule);
        if (String(headings[$"review{level}"]) is { } guidance) blocks.Add(guidance);
        if (claude && String(headings["reviewClaude"]) is { } claudeRule) blocks.Add(claudeRule);
    }

    internal static string? String(JsonNode? node) => node is JsonValue value && value.TryGetValue<string>(out var text) ? text : null;
    internal static string Text(JsonNode? node) => node?.ToJsonString(LlmRuntime.CompactJson) ?? "null";
    internal static LlmException Invalid(string detail) => LlmErrors.Create(LlmErrorKind.InvalidOutput, "", feature: LlmFeature.AgentChat, detail: detail);

    /// <summary>The summary a turn that ends with a question keeps: what it said, then the question unless it said it,
    /// trimmed to the 600 characters a summary holds so the question stays whole (#114 V1).</summary>
    internal static string QuestionSummary(string say, string question)
    {
        var said = say.Trim();
        var asked = question.Trim();
        if (said.Length == 0 || said.Contains(asked, StringComparison.Ordinal)) return said.Length == 0 ? asked : said;
        var room = 600 - asked.EnumerateRunes().Count() - 1;
        return room <= 0 ? asked : $"{string.Concat(said.EnumerateRunes().Take(room))} {asked}";
    }
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.CamelCase)]
[JsonSerializable(typeof(AgentChangeState))]
[JsonSerializable(typeof(AgentContext))]
[JsonSerializable(typeof(AgentEventKind))]
[JsonSerializable(typeof(AgentMode))]
[JsonSerializable(typeof(AgentRequest))]
[JsonSerializable(typeof(FrameMark))]
[JsonSerializable(typeof(AgentTurnState))]
[JsonSerializable(typeof(ClipStyle))]
[JsonSerializable(typeof(IReadOnlyList<AgentOffer>))]
[JsonSerializable(typeof(JsonObject))]
internal partial class AgentChatJsonContext : JsonSerializerContext;

// Learn is the raw learn offer; AgentLearning.Read validates it and drops anything invalid without failing the turn.
internal sealed record AgentChatReply(string Say, IReadOnlyList<AgentChatReply.Call> Calls, bool Done, AgentChatSession.Question? Question,
    IReadOnlyList<string> Next, JsonNode? Learn = null)
{
    internal sealed record Call(string Tool, JsonObject Args);

    internal static AgentChatReply Read(RawCompletion raw, bool harness = false)
    {
        static LlmException Invalid() => AgentChatPrompt.Invalid("Expected an agent_step with say, calls and done, and valid optional question and next fields.");
        var root = raw.Object is null ? LlmOutput.Extract(raw.Text) :
            LlmOutput.TryParse(raw.Object.ToJsonString(), out var parsed) ? parsed as JsonObject : null;
        if (raw.Stop is not StopKind.Complete || root is null || root.Any(field => field.Key is not ("say" or "calls" or "done" or "question" or "next" or "learn")) ||
            (harness && root.ContainsKey("calls")) ||
            AgentChatPrompt.String(root["say"]) is not { } say || say.EnumerateRunes().Count() > 600 ||
            (!harness && root["calls"] is not JsonArray { Count: <= 6 }) || root["done"] is not JsonValue doneValue || !doneValue.TryGetValue<bool>(out var done))
            throw Invalid();
        var steps = new List<Call>();
        foreach (var item in root["calls"]?.AsArray() ?? [])
        {
            if (item is not JsonObject { Count: 2 } call || AgentChatPrompt.String(call["tool"]) is not { } tool || call["args"] is not JsonObject args)
                throw Invalid();
            if (args.Count == 1 && AgentChatPrompt.String(args["json"]) is { } text)
            {
                if (!LlmOutput.TryParse(text, out var read) || read is not JsonObject objectArgs) throw Invalid();
                args = objectArgs;
            }
            steps.Add(new(tool, args));
        }
        AgentChatSession.Question? question = null;
        if (root["question"] is { } questionNode)
        {
            if (questionNode is not JsonObject { Count: 2 } fields || AgentChatPrompt.String(fields["text"]) is not { } text ||
                fields["answers"] is not JsonArray { Count: >= 2 } answers || answers.Any(answer => AgentChatPrompt.String(answer) is null)) throw Invalid();
            question = new(text, answers.Select(answer => AgentChatPrompt.String(answer)!).ToArray());
        }
        IReadOnlyList<string> next = [];
        if (root.ContainsKey("next"))
        {
            if (root["next"] is not JsonArray { Count: <= 2 } items || items.Any(item => AgentChatPrompt.String(item) is null)) throw Invalid();
            next = items.Select(item => AgentChatPrompt.String(item)!).ToArray();
        }
        return new(say, steps, done, question, next, root["learn"]?.DeepClone());
    }
}
