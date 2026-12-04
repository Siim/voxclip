using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Clips;

namespace VoxClip.Core.Services.LLM;

/// <summary>Suggests a group without sending project data to metered or unconfigured connectors.</summary>
public static class ProjectGroupSuggestion
{
    /// <summary>Sends only the title and a bounded opening excerpt and returns one optional group name.</summary>
    public static async Task<string?> SuggestAsync(string shared, LlmRunner runner, ILlmConnector? connector, string model,
        string title, IReadOnlyList<string> words, CancellationToken ct)
    {
        if (connector is null || words.Count == 0) return null;
        if (ClipListenThrough.Skipped(connector)?.NotChecked == ClipListenThroughVerdict.SkipReason.Unavailable
            && await connector.GetStatusAsync(ct).ConfigureAwait(false) is not ConnectorStatus.Ready) return null;
        if (ClipListenThrough.Skipped(connector) is not null) return null;
        var config = await File.ReadAllTextAsync(Path.Combine(shared, "prompts", "project-group-suggestion.json"), ct).ConfigureAwait(false);
        var prompt = JsonNode.Parse(config)!.AsObject();
        int Limit(string key) => prompt[key]!.GetValue<int>();
        var opening = string.Join(' ', words.SelectMany(word => word.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries)).Take(Limit("maxWords")));
        if (opening.Length == 0) return null;
        var instruction = new JsonObject { ["title"] = Prefix(title, Limit("maxTitleCharacters")), ["firstWords"] = Prefix(opening, Limit("maxExcerptCharacters")) }.ToJsonString();
        var request = new LlmRequest(LlmFeature.ProjectGroupSuggestion, prompt["system"]!.GetValue<string>(), null, instruction,
            prompt["schemaName"]!.GetValue<string>(), prompt["schema"]!.AsObject(), Limit("maxOutputTokens"), null,
            TimeSpan.FromSeconds(Limit("timeoutSeconds")), null, "project-group-suggestion");
        var result = await ClipListenThrough.SendAsync(request, runner, connector, model, ct).ConfigureAwait(false);
        var name = result.Object["group"]?.GetValue<string>().Trim();
        return name is { Length: > 0 } && Prefix(name, Limit("maxGroupCharacters")) == name && !name.Any(char.IsControl) ? name : null;
    }

    private static string Prefix(string text, int limit)
    {
        var elements = System.Globalization.StringInfo.ParseCombiningCharacters(text);
        return elements.Length > limit ? text[..elements[limit]] : text;
    }
}
