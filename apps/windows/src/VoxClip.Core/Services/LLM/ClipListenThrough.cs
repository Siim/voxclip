using System.Text.Json.Nodes;
using System.Text;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;

namespace VoxClip.Core.Services.LLM;

internal sealed class ClipListenThrough(JsonObject document)
{
    internal string RepairInstruction => document["repairInstruction"]!.GetValue<string>();
    internal int RepairContextWords => document["repairContextWords"]!.GetValue<int>();

    internal string Feedback(IReadOnlyList<string> heard, ClipListenThroughVerdict verdict)
    {
        var report = new JsonObject
        {
            ["parts"] = new JsonArray(heard.Select(part => (JsonNode?)JsonValue.Create(part)).ToArray()),
            ["problem"] = verdict.Reason
        }.ToJsonString(LlmRuntime.CompactJson);
        return $"\n\n{RepairInstruction}\n{report}";
    }

    internal static ClipListenThrough? Load(string root)
    {
        try { return new(JsonNode.Parse(File.ReadAllText(Path.Combine(root, "prompts", "clip-listen-through.json")))!.AsObject()); }
        catch (IOException) { return null; }
        catch (System.Text.Json.JsonException) { return null; }
    }

    internal static string[] HeardParts(IEnumerable<(int Start, int End)> parts, IReadOnlyList<TimedWord> words,
        Func<int, bool> excluded, Func<int, string> text) => parts.Select(part => string.Join(" ",
            Enumerable.Range(part.Start, part.End - part.Start + 1)
                .Where(index => index >= 0 && index < words.Count && !excluded(index))
                .Where(index => words[index].IsUnclearSpeech || words[index].Kind == WordKind.Word)
                .Select(index => words[index].IsUnclearSpeech ? "[unclear]" : text(index)))).ToArray();

    internal async Task<ClipListenThroughVerdict?> CheckAsync(IReadOnlyList<string> parts, LlmFeature feature, LlmRunner runner,
        ILlmConnector connector, string model, TimeSpan timeout, string? language, CancellationToken ct)
    {
        var instruction = string.Join("\n", parts.Select((part, index) => $"Part {index + 1}: {part}"));
        var request = new LlmRequest(feature, document["system"]!.GetValue<string>(), null, instruction,
            document["schemaName"]!.GetValue<string>(), (JsonObject)document["schema"]!.DeepClone(),
            document["maxOutputTokens"]!.GetValue<int>(), null, timeout, language, "clip-listen-through");
        try
        {
            var reply = await runner.RunCoreAsync(request, connector, model, ct, reportErrors: false).ConfigureAwait(false);
            var problems = reply.Object["problems"]!.AsArray();
            if (problems.Count == 0) return new(true, null);
            var reasons = problems.Take(3).Select(problem => string.Join(" ", (problem?["reason"]?.GetValue<string>() ?? "")
                .Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries))).Where(reason => reason.Length > 0)
                .Select(reason => string.Concat(reason.EnumerateRunes().Take(160))).ToArray();
            return new(false, reasons.Length == 0 ? null : string.Join(" · ", reasons));
        }
        catch (LlmException exception) when (exception.Error.Kind != LlmErrorKind.Cancelled && !ct.IsCancellationRequested) { return null; }
    }
}
