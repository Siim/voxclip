#pragma warning disable CS1591

namespace VoxClip.Core.Services.LLM;

public sealed record AgentChatApproval
{
    public ConnectorId Connector { get; }
    public string Model { get; }
    public (decimal Minimum, decimal Maximum)? EstimatedUSD { get; }
    public string Action => "agentChat";
    public string Billing => $"Billed to your {(Connector is ConnectorId.OpenAI or ConnectorId.Codex ? "OpenAI" : "Anthropic")} key";
    internal string ThreadId { get; }
    /// <summary>The binding this approval is for (#112): Allow carries it, and approval is kept per thread and binding.</summary>
    internal string BindingKey { get; }
    private Guid Nonce { get; } = Guid.NewGuid();

    internal AgentChatApproval(ConnectorId connector, string model, (decimal Minimum, decimal Maximum)? estimatedUSD, string threadId,
        string bindingKey = "")
    {
        BindingKey = bindingKey;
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
