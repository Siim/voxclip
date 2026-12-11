#pragma warning disable CS1591

using System.Globalization;
using System.Text.Json;

namespace VoxClip.Core.Services.LLM;

public sealed record AgentChatApproval
{
    public ConnectorId Connector { get; }
    public string Model { get; }
    public (decimal Minimum, decimal Maximum)? EstimatedUSD { get; }
    public string Action => "agentChat";
    public string Billing => $"Billed to your {(Connector is ConnectorId.OpenAI or ConnectorId.Codex ? "OpenAI" : "Anthropic")} key";
    internal string ThreadId { get; }
    private Guid Nonce { get; } = Guid.NewGuid();

    internal AgentChatApproval(ConnectorId connector, string model, (decimal Minimum, decimal Maximum)? estimatedUSD, string threadId)
    {
        Connector = connector;
        Model = model;
        EstimatedUSD = estimatedUSD;
        ThreadId = threadId;
    }

    public static bool? UsesKey(string? auth, ConnectorId connector)
    {
        var method = auth?.Trim().ToLowerInvariant().Replace('-', '_').Replace('.', '_');
        if (method is "api_key" or "apikey") return true;
        if (method == "plan" || (connector == ConnectorId.ClaudeCode ? method is "claude_ai" or "claudeai" or "oauth" or "oauth_token" : method == "chatgpt")) return false;
        return null;
    }
}

public static class AgentChatPricing
{
    public const decimal FallbackMaxQuoteUsd = 0.15m;
    private const decimal TokensPerTurnScale = 0.03m;
    private const string ImagePricesPath = "catalog/llm-image-prices.json";

    public static (decimal Minimum, decimal Maximum)? EstimatedTurnUsd(string model) =>
        model == "claude-sonnet-5-5" ? (0.02m, 0.06m) : null;

    public static bool IsPaid(ConnectorId connector, bool? usesKey = null) => connector switch
    {
        ConnectorId.Anthropic or ConnectorId.OpenAI or ConnectorId.Xai or ConnectorId.Gemini => true,
        ConnectorId.ClaudeCode or ConnectorId.Codex => usesKey == true,
        _ => false,
    };

    public static decimal SpendQuoteUsd(
        ConnectorId connector,
        string model,
        string? sharedRoot,
        (decimal Minimum, decimal Maximum)? estimatedUsd = null,
        bool? usesKey = null)
    {
        if (!IsPaid(connector, usesKey)) return 0m;
        if (estimatedUsd is { } estimate) return Math.Max(0m, estimate.Maximum);
        var catalogConnector = connector switch
        {
            ConnectorId.ClaudeCode => "anthropic",
            ConnectorId.Codex => "openai",
            _ => LlmCatalog.WireId(connector),
        };
        if (TryLoadRate(sharedRoot, catalogConnector, model) is { } rate)
            return RoundUpToCent(rate * TokensPerTurnScale);
        return FallbackMaxQuoteUsd;
    }

    private static decimal? TryLoadRate(string? sharedRoot, string connectorKey, string model)
    {
        if (string.IsNullOrWhiteSpace(sharedRoot)) return null;
        try
        {
            var path = Path.Combine(sharedRoot, ImagePricesPath);
            if (!File.Exists(path)) return null;
            using var doc = JsonDocument.Parse(File.ReadAllBytes(path));
            if (!doc.RootElement.TryGetProperty("connectors", out var connectors) ||
                !connectors.TryGetProperty(connectorKey, out var entry) ||
                !entry.TryGetProperty("usdPerMillionInputTokens", out var models) ||
                models.ValueKind != JsonValueKind.Object)
                return null;
            var prices = new Dictionary<string, decimal>(StringComparer.Ordinal);
            foreach (var prop in models.EnumerateObject())
            {
                if (prop.Value.ValueKind == JsonValueKind.String &&
                    decimal.TryParse(prop.Value.GetString(), NumberStyles.Number, CultureInfo.InvariantCulture, out var parsed) &&
                    parsed > 0)
                    prices[prop.Name] = parsed;
            }
            if (prices.Count == 0) return null;
            return prices.TryGetValue(model, out var exact) ? exact : prices.Values.Max();
        }
        catch (Exception) { return null; }
    }

    private static decimal RoundUpToCent(decimal value) =>
        Math.Max(0.01m, Math.Ceiling(Math.Max(0m, value) * 100m) / 100m);
}
