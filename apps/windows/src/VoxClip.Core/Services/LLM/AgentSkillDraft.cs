using System.Globalization;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.Settings;

namespace VoxClip.Core.Services.LLM;

#pragma warning disable CS1591
public static class AgentSkillDraft
{
    public sealed class Dispatch(Action? onSent = null)
    {
        private int sent;
        public bool WasSent => Volatile.Read(ref sent) != 0;
        internal void MarkSent()
        {
            if (Interlocked.Exchange(ref sent, 1) == 0) onSent?.Invoke();
        }
    }

    public const string KeyApprovalReason = "Approve this key for the thread to draft a skill.";

    public static bool CanDraft(AgentTurn turn) => turn.Kind == AgentTurnKind.Agent && turn.CompletedAt is not null &&
        turn.State is not (AgentTurnState.Running or AgentTurnState.Failed or AgentTurnState.Stopped);

    public sealed class Prepared
    {
        private readonly ILlmConnector connector;
        private readonly string model;
        private readonly LlmRequest request;
        public decimal? MaximumUsd { get; }
        public ConnectorId ConnectorId => connector.Id;

        internal Prepared(ILlmConnector connector, string model, LlmRequest request, decimal? maximumUsd)
        {
            this.connector = connector;
            this.model = model;
            this.request = request;
            MaximumUsd = maximumUsd;
        }

        public async Task<string> SendAsync(bool approved, CancellationToken cancellationToken, Dispatch? dispatch = null, bool keyApproved = false)
        {
            if (MaximumUsd is not null && !approved) throw new SkillEditorStore.EditException("Confirm the price before drafting this skill.");
            if (MaximumUsd is not null && !keyApproved) throw new SkillEditorStore.EditException(KeyApprovalReason);
            RawCompletion response;
            try
            {
                response = await connector.SendAsync(request with
                {
                    AgentChatKeyApproved = keyApproved && MaximumUsd is not null,
                    ClaudeBudgetUsd = connector.Id == ConnectorId.ClaudeCode ? MaximumUsd : null,
                    SkillDraftDispatch = MaximumUsd is not null ? dispatch : null
                }, model, cancellationToken);
            }
            catch (LlmException error) when (connector.Id == ConnectorId.ClaudeCode && MaximumUsd is not null && error.Error.Kind == LlmErrorKind.CliTooOld)
            {
                throw new SkillEditorStore.EditException("Update Claude Code to set a budget for this request.");
            }
            if (response.Stop is not StopKind.Complete) throw new SkillEditorStore.EditException("The connector did not finish writing the skill.");
            JsonObject? output;
            try { output = response.Object as JsonObject ?? JsonNode.Parse(response.Text ?? "null") as JsonObject; }
            catch (JsonException) { output = null; }
            if (output?["markdown"] is not JsonValue field || !field.TryGetValue<string>(out var markdown) || SkillLibrary.DraftName(markdown) is null)
                throw new SkillEditorStore.EditException("This skill has an invalid header.");
            return markdown;
        }
    }

    public static async Task<Prepared> PrepareAsync(AgentTurn turn, string shared, ILlmConnector connector, CancellationToken cancellationToken)
    {
        if (!CanDraft(turn)) throw new SkillEditorStore.EditException("Wait until the turn finishes.");
        if (LlmCatalog.WireId(connector.Id) != turn.Connector || string.IsNullOrWhiteSpace(turn.Model))
            throw new SkillEditorStore.EditException("The connector that ran this turn is unavailable.");
        if (await connector.GetStatusAsync(cancellationToken) is not ConnectorStatus.Ready)
            throw new SkillEditorStore.EditException("The connector that ran this turn is not ready.");

        var usesKey = connector.Id switch
        {
            ConnectorId.ClaudeCode or ConnectorId.Codex => AgentChatApproval.UsesKey(connector.KnownCliAuthMethod, connector.Id)
                ?? throw new SkillEditorStore.EditException("VoxClip couldn't tell how this connector is signed in."),
            ConnectorId.Ollama or ConnectorId.LmStudio or ConnectorId.AppleFoundation => false,
            _ => true
        };
        if (usesKey && connector.Id == ConnectorId.Codex)
            throw new SkillEditorStore.EditException("VoxClip can’t cap this request with a Codex API key.");
        var prompt = JsonNode.Parse(File.ReadAllText(Path.Combine(shared, "prompts", "save-as-skill.json")))!.AsObject();
        var evidence = new JsonObject
        {
            ["request"] = turn.Request.Text,
            ["summary"] = turn.Summary,
            ["changes"] = new JsonArray(turn.Changes.Select(change => (JsonNode?)JsonValue.Create(change.Label)).ToArray())
        }.ToJsonString(new JsonSerializerOptions { Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping });
        var bytes = Encoding.UTF8.GetByteCount(evidence);
        if (bytes > prompt["maxEvidenceBytes"]!.GetValue<int>()) throw new SkillEditorStore.EditException("This turn is too long to save as a skill.");
        var request = new LlmRequest(LlmFeature.AgentChat, prompt["system"]!.GetValue<string>(), null, evidence,
            prompt["schemaName"]!.GetValue<string>(), prompt["schema"]!.AsObject(), prompt["maxOutputTokens"]!.GetValue<int>(), Effort.Low,
            TimeSpan.FromSeconds(prompt["timeoutSeconds"]!.GetValue<int>()), null, "save-as-skill-v1") { ExactSingleSend = true };
        if (!usesKey) return new(connector, turn.Model, request, null);

        var prices = JsonNode.Parse(File.ReadAllText(Path.Combine(shared, "catalog", "llm-image-prices.json")));
        var priced = connector.Id == ConnectorId.ClaudeCode ? ConnectorId.Anthropic : connector.Id;
        var rates = prices?["connectors"]?[LlmCatalog.WireId(priced)]?["usdPerMillionInputTokens"] as JsonObject;
        if (rates is null || rates.Count == 0) throw new SkillEditorStore.EditException("VoxClip can't price this request against the video’s cap.");
        static decimal Rate(JsonNode? value) => decimal.Parse(value!.GetValue<string>(), CultureInfo.InvariantCulture);
        var rate = rates[turn.Model] is { } exact ? Rate(exact) : rates.Max(pair => Rate(pair.Value));
        var input = bytes + Encoding.UTF8.GetByteCount(request.System) + Encoding.UTF8.GetByteCount(request.Schema.ToJsonString()) + 2048;
        var estimate = decimal.Ceiling((input * 1.25m + request.MaxOutputTokens * 10) * rate / 10000) / 100;
        return new(connector, turn.Model, request, estimate);
    }
}
