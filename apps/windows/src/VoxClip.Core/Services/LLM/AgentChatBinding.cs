using VoxClip.Core.Domain.Editing;

namespace VoxClip.Core.Services.LLM;

/// <summary>
/// The connector a chat's busy period runs on (#112). The app's provider returns it at the idle → busy edge, and the
/// session pins it until it is idle again, so nothing in that busy period goes anywhere else. Two bindings are equal when
/// they name the same connector, model, CLI path, base URL, effort, estimate, billing and default mode. Billing is a label
/// from sign-in detection, which can update later, so it isn't part of the key.
/// </summary>
/// <param name="ConnectorId">The connector the busy period runs on.</param>
/// <param name="Model">The model it asks for.</param>
/// <param name="CliPath">The CLI it runs, or empty.</param>
/// <param name="BaseUrl">The local server it reaches, or empty.</param>
/// <param name="Effort">The reasoning effort it asks for.</param>
/// <param name="EstimatedUSD">The per-request estimate shown before metered billing, or null.</param>
/// <param name="Billing">How it bills, as the app shows it.</param>
/// <param name="DefaultMode">The mode a new thread starts in.</param>
public sealed record AgentChatBinding(ConnectorId ConnectorId, string Model, string CliPath = "", string BaseUrl = "",
    Effort Effort = Effort.High, (decimal Minimum, decimal Maximum)? EstimatedUSD = null, string Billing = "",
    AgentMode DefaultMode = AgentMode.Propose)
{
    /// <summary>The billing line for <paramref name="connector"/> as a check found it (#112). A null <paramref name="usesKey"/>
    /// means VoxClip hasn't found out how a CLI is signed in yet, which is never shown as a plan.</summary>
    public static string BillingLabel(ConnectorId connector, bool? usesKey) => connector switch
    {
        ConnectorId.ClaudeCode or ConnectorId.Codex => usesKey switch
        {
            null => "billing unknown",
            true => "billed to your key",
            false => connector == ConnectorId.Codex ? "on your ChatGPT plan" : "on your plan",
        },
        ConnectorId.Ollama or ConnectorId.LmStudio => "on this PC",
        _ => "billed to your key",
    };

    /// <summary>The binding's identity: what key approval is kept under, and what Allow and Run on carry.</summary>
    public string Key =>
        string.Join('\n', ConnectorId.ToString(), Model, CliPath, BaseUrl, Effort.ToString(),
            EstimatedUSD is { } estimate ? $"{estimate.Minimum}-{estimate.Maximum}" : "", DefaultMode.ToString());
}

/// <summary>
/// What the app's provider says at the idle → busy edge: a binding with the connector it names, or why the chat can't
/// start (none selected, unsupported, still loading, or a local server on another machine).
/// </summary>
public abstract record AgentChatProvision
{
    private AgentChatProvision() { }

    /// <summary>The chat can start on this binding and connector.</summary>
    /// <param name="Binding">The binding to pin.</param>
    /// <param name="Connector">The connector it names.</param>
    public sealed record Bound(AgentChatBinding Binding, ILlmConnector Connector) : AgentChatProvision;

    /// <summary>The chat can't start, for this reason.</summary>
    /// <param name="Reason">The reason the composer shows.</param>
    public sealed record Refused(string Reason) : AgentChatProvision;
}

/// <summary>
/// The connector a session holds before its first busy period, when the provider had no binding to give. It never sends:
/// admission reads the provider again and refuses with its reason first.
/// </summary>
internal sealed class UnboundConnector(string reason) : ILlmConnector
{
    public ConnectorId Id => ConnectorId.ClaudeCode;
    public Task<ConnectorStatus> GetStatusAsync(CancellationToken ct) => Task.FromResult<ConnectorStatus>(new ConnectorStatus.Unavailable(reason));
    public Task<IReadOnlyList<LlmModel>> GetModelsAsync(bool refresh, CancellationToken ct) => Task.FromResult<IReadOnlyList<LlmModel>>([]);
    public Task<int?> GetContextTokensAsync(string model, CancellationToken ct) => Task.FromResult<int?>(null);
    public Task<RawCompletion> SendAsync(LlmRequest request, string model, CancellationToken ct) =>
        throw LlmErrors.Create(LlmErrorKind.NoConnector, "");
}
