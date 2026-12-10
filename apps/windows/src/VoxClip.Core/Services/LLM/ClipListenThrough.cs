using System.Text.Json.Nodes;
using System.Text;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;

namespace VoxClip.Core.Services.LLM;

internal sealed class ClipListenThrough(JsonObject document)
{
    internal string RepairInstruction => document["repairInstruction"]!.GetValue<string>();
    internal int RepairContextWords => document["repairContextWords"]!.GetValue<int>();
    internal TimeSpan TimeLimit => TimeSpan.FromSeconds(document["timeoutSeconds"]!.GetValue<int>());
    internal static ClipListenThroughVerdict Unavailable => new(false, null) { NotChecked = ClipListenThroughVerdict.SkipReason.Unavailable };

    internal static ClipListenThroughVerdict? Skipped(ILlmConnector connector)
    {
        var signIn = AgentChatApproval.UsesKey(connector.KnownCliAuthMethod, connector.Id) switch
        {
            true => CliSignIn.ApiKey,
            false => CliSignIn.Plan,
            null => (CliSignIn?)null,
        };
        if (VoiceLabCostPresentation.KindForLlmSend(connector.Id, signIn, LlmCatalog.WireId(connector.Id)).Kind == VoiceLabCostPresentationKind.Inline) return null;
        return connector.Id is ConnectorId.ClaudeCode or ConnectorId.Codex && signIn is null
            ? Unavailable : new(false, null) { NotChecked = ClipListenThroughVerdict.SkipReason.Metered };
    }

    internal static async Task<LlmResult> SendAsync(LlmRequest request, LlmRunner runner, ILlmConnector connector, string model, CancellationToken ct)
    {
        if (request.Timeout <= TimeSpan.Zero) throw new TimeoutException();
        using var deadline = CancellationTokenSource.CreateLinkedTokenSource(ct);
        try
        {
            return await runner.RunCoreAsync(request, connector, model, deadline.Token, reportErrors: false, allowRetries: false)
                .WaitAsync(request.Timeout, ct).ConfigureAwait(false);
        }
        finally { deadline.Cancel(); }
    }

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
        Func<int, bool> excluded, Func<int, string> text, IReadOnlyList<VoiceLabSegment>? voiceSegments = null)
    {
        var replacements = new Dictionary<int, (int End, string Text)>();
        if (voiceSegments is { Count: > 0 })
        {
            var positions = words.Select((word, index) => (word.Id, index)).ToDictionary(pair => pair.Id, pair => pair.index, StringComparer.Ordinal);
            foreach (var segment in voiceSegments.Where(segment => segment.Enabled && segment.Kind != VoiceLabSegmentKind.VoiceChanger))
            {
                if (!positions.TryGetValue(segment.Replace.FirstWordId, out var start) ||
                    !positions.TryGetValue(segment.Replace.LastWordId, out var end) || start > end) continue;
                var spoken = string.Join(" ", (segment.Words ?? []).Select(word => word.Text));
                replacements[start] = (end, spoken.Length == 0 ? segment.Text?.New ?? "" : spoken);
            }
        }
        return parts.Select(part =>
        {
            var heard = new List<string>();
            for (var index = part.Start; index <= part.End; ++index)
            {
                if (replacements.TryGetValue(index, out var replacement) && replacement.End <= part.End)
                {
                    if (replacement.Text.Length > 0) heard.Add(replacement.Text);
                    index = replacement.End;
                }
                else if (index >= 0 && index < words.Count && !excluded(index))
                {
                    if (words[index].IsUnclearSpeech) heard.Add("[unclear]");
                    else if (words[index].Kind == WordKind.Word) heard.Add(text(index));
                }
            }
            return string.Join(" ", heard);
        }).ToArray();
    }

    internal async Task<ClipListenThroughVerdict?> CheckAsync(IReadOnlyList<string> parts, LlmFeature feature, LlmRunner runner,
        ILlmConnector connector, string model, TimeSpan timeout, string? language, CancellationToken ct, string notesBlock = "")
    {
        ct.ThrowIfCancellationRequested();
        if (Skipped(connector) is { } skipped) return skipped;
        var limit = timeout < TimeLimit ? timeout : TimeLimit;
        if (limit <= TimeSpan.Zero) return Unavailable;
        var instruction = string.Join("\n", parts.Select((part, index) => $"Part {index + 1}: {part}"));
        var request = new LlmRequest(feature, document["system"]!.GetValue<string>(), notesBlock.Length == 0 ? null : notesBlock, instruction,
            document["schemaName"]!.GetValue<string>(), (JsonObject)document["schema"]!.DeepClone(),
            document["maxOutputTokens"]!.GetValue<int>(), null, limit, language, "clip-listen-through");
        try
        {
            var reply = await SendAsync(request, runner, connector, model, ct).ConfigureAwait(false);
            if (reply.DroppedItems != 0) return Unavailable;
            var problems = reply.Object["problems"]!.AsArray();
            if (problems.Count == 0) return new(true, null);
            var reasons = problems.Select(problem => string.Join(" ", (problem?["reason"]?.GetValue<string>() ?? "")
                .Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries))).Where(reason => reason.Length > 0)
                .Select(reason => string.Concat(reason.EnumerateRunes().Take(160))).ToArray();
            return reasons.Length != problems.Count || reasons.Length > 3 ? Unavailable : new(false, string.Join(" · ", reasons));
        }
        catch (Exception exception) when (!ct.IsCancellationRequested && exception is TimeoutException or LlmException) { return Unavailable; }
    }
}
