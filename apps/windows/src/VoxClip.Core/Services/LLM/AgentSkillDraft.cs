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
    /// <summary>Where one request stands against its sender (r24 D3): it is claimed right before it goes out, and one its
    /// owner withdrew first never goes out. One lock decides, so a request is either withdrawn or sent, never both.</summary>
    public sealed class Dispatch(Action? onSent = null)
    {
        private const int Idle = 0, Sending = 1, Sent = 2, Withdrawn = 3;
        private readonly Lock gate = new();
        private int state;
        private Action<bool>? waiters;
        private bool withdrawRequested;
        public bool WasSent { get { lock (gate) return state == Sent; } }
        public bool WasWithdrawn { get { lock (gate) return state == Withdrawn; } }
        public bool IsWithdrawRequested { get { lock (gate) return state == Withdrawn || withdrawRequested; } }

        /// <summary>Claims the request right before it goes out. False when its owner withdrew it: nothing may be sent.</summary>
        public bool BeginSend()
        {
            lock (gate)
            {
                if (state == Idle) state = Sending;
                return state != Withdrawn;
            }
        }

        /// <summary>Withdraws a request that hasn't started going out. False once it has: it may have been charged.</summary>
        public bool Withdraw()
        {
            lock (gate)
            {
                if (state != Idle) return false;
                state = Withdrawn;
                return true;
            }
        }

        public void RequestWithdraw(Action<bool> onSettled)
        {
            bool withdrawn;
            lock (gate)
            {
                if (state == Sending)
                {
                    withdrawRequested = true;
                    waiters += onSettled;
                    return;
                }
                if (state == Idle) state = Withdrawn;
                withdrawn = state == Withdrawn;
            }
            onSettled(withdrawn);
        }

        public Task<bool> SettleForLeaveAsync()
        {
            var result = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
            RequestWithdraw(result.SetResult);
            return result.Task;
        }

        /// <summary>The request couldn't start (its process didn't launch), so nothing went out (r25 E3): it isn't sent,
        /// isn't charged, and its owner can still withdraw it.</summary>
        public void FailedToStart()
        {
            Action<bool>? settled;
            lock (gate)
            {
                if (state != Sending) return;
                state = withdrawRequested ? Withdrawn : Idle;
                settled = waiters;
                waiters = null;
            }
            settled?.Invoke(true);
        }

        /// <summary>The request went out. False, telling no one, when it had been withdrawn.</summary>
        public bool MarkSent()
        {
            Action<bool>? settled;
            lock (gate)
            {
                if (state == Withdrawn) return false;
                if (state == Sent) return true;
                state = Sent;
                settled = waiters;
                waiters = null;
            }
            try { onSent?.Invoke(); }
            finally { settled?.Invoke(false); }
            return true;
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
        /// <summary>For a learning: the SHA-256 of the recipe this request quotes (<see cref="SkillPassages.Hash"/>).</summary>
        public string? Recipe { get; internal set; }
        public ConnectorId ConnectorId => connector.Id;
        /// <summary>The binding this request sends to (#112): its source turn's connector and model on the path it goes
        /// through. Key approval is checked for this binding, never the one the chat shows; null when none matches, so it
        /// asks.</summary>
        public AgentChatBinding? Binding { get; }

        internal Prepared(ILlmConnector connector, string model, LlmRequest request, decimal? maximumUsd, AgentChatBinding? binding = null)
        {
            this.connector = connector;
            this.model = model;
            this.request = request;
            MaximumUsd = maximumUsd;
            Binding = binding;
        }

        /// <summary>Whether <paramref name="session"/> approved the binding this request really sends to.</summary>
        public bool KeyApproved(AgentChatSession? session) => Binding is { } binding && session?.IsApproved(binding) == true;

        /// <summary>Sends a priced request only when <paramref name="approvedIn"/> approved this request's own binding (#112).</summary>
        public Task<string> SendAsync(bool approved, AgentChatSession? approvedIn, CancellationToken cancellationToken, Dispatch? dispatch = null) =>
            SendAsync(approved, cancellationToken, dispatch, KeyApproved(approvedIn));

        /// <summary>A <c>learn-into-skill-v1</c> reply, sent only when <paramref name="approvedIn"/> approved this request's own
        /// binding (#112).</summary>
        public Task<JsonObject> SendEditAsync(bool approved, AgentChatSession? approvedIn, CancellationToken cancellationToken, Dispatch? dispatch = null) =>
            SendEditAsync(approved, cancellationToken, dispatch, KeyApproved(approvedIn));

        internal async Task<string> SendAsync(bool approved, CancellationToken cancellationToken, Dispatch? dispatch = null, bool keyApproved = false)
        {
            var output = await CompleteAsync(approved, cancellationToken, dispatch, keyApproved);
            if (output?["markdown"] is not JsonValue field || !field.TryGetValue<string>(out var markdown) || SkillLibrary.DraftName(markdown) is null)
                throw new SkillEditorStore.EditException("This skill has an invalid header.");
            return markdown;
        }

        /// <summary>A <c>learn-into-skill-v1</c> reply, unvalidated: <see cref="LearningsStore.Approve"/> applies it or records why it couldn't.</summary>
        internal async Task<JsonObject> SendEditAsync(bool approved, CancellationToken cancellationToken, Dispatch? dispatch = null, bool keyApproved = false) =>
            await CompleteAsync(approved, cancellationToken, dispatch, keyApproved)
                ?? throw new SkillEditorStore.EditException(SkillPassages.Reason(SkillPassages.Failure.Invalid));

        private async Task<JsonObject?> CompleteAsync(bool approved, CancellationToken cancellationToken, Dispatch? dispatch, bool keyApproved)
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
                    // Every request reports when it goes out, so a failure after that can be told from one before it.
                    SkillDraftDispatch = dispatch
                }, model, cancellationToken);
            }
            catch (LlmException error) when (connector.Id == ConnectorId.ClaudeCode && MaximumUsd is not null && error.Error.Kind == LlmErrorKind.CliTooOld)
            {
                throw new SkillEditorStore.EditException("Update Claude Code to set a budget for this request.");
            }
            if (response.Stop is not StopKind.Complete) throw new SkillEditorStore.EditException("The connector did not finish writing the skill.");
            try { return response.Object as JsonObject ?? JsonNode.Parse(response.Text ?? "null") as JsonObject; }
            catch (JsonException) { return null; }
        }
    }

    /// <summary><paramref name="binding"/> is the one the request goes through (#112); it is kept only when it names this turn's
    /// connector and model.</summary>
    public static async Task<Prepared> PrepareAsync(AgentTurn turn, string shared, ILlmConnector connector, CancellationToken cancellationToken,
        AgentChatBinding? binding = null)
    {
        if (!CanDraft(turn)) throw new SkillEditorStore.EditException("Wait until the turn finishes.");
        var evidence = new JsonObject
        {
            ["request"] = turn.Request.Text,
            ["summary"] = turn.Summary,
            ["changes"] = new JsonArray(turn.Changes.Select(change => (JsonNode?)JsonValue.Create(change.Label)).ToArray())
        };
        return await PrepareAsync(evidence, "save-as-skill", "save-as-skill-v1", "This turn is too long to save as a skill.", turn.Connector, turn.Model,
            shared, connector, binding, cancellationToken);
    }

    /// <summary>
    /// Approve for a learning (#113): one skill-edit request with the recipe and the rule, on the connector and model of the
    /// turn that offered it, priced and capped exactly as Save as skill.
    /// </summary>
    public static async Task<Prepared> PrepareLearningAsync(Learning learning, SkillEditorStore skills, string shared, ILlmConnector connector,
        CancellationToken cancellationToken, AgentChatBinding? binding = null)
    {
        var recipe = skills.Library().Entries.FirstOrDefault(entry => entry.Name == learning.Skill)?.Markdown
            ?? throw new SkillEditorStore.EditException("This skill is no longer in your library.");
        var prepared = await PrepareAsync(new JsonObject { ["recipe"] = recipe, ["rule"] = learning.Rule }, "learn-into-skill", "learn-into-skill-v1",
            "This skill is too long to edit here.", learning.Connector, learning.Model, shared, connector, binding, cancellationToken);
        prepared.Recipe = SkillPassages.Hash(recipe);
        return prepared;
    }

    private static async Task<Prepared> PrepareAsync(JsonObject evidenceValue, string promptName, string tag, string tooLong, string wire, string model,
        string shared, ILlmConnector connector, AgentChatBinding? binding, CancellationToken cancellationToken)
    {
        if (binding is not null && (binding.ConnectorId != connector.Id || binding.Model != model)) binding = null;
        if (LlmCatalog.WireId(connector.Id) != wire || string.IsNullOrWhiteSpace(model))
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
        var prompt = JsonNode.Parse(File.ReadAllText(Path.Combine(shared, "prompts", promptName + ".json")))!.AsObject();
        var evidence = evidenceValue.ToJsonString(new JsonSerializerOptions { Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping });
        var bytes = Encoding.UTF8.GetByteCount(evidence);
        if (bytes > prompt["maxEvidenceBytes"]!.GetValue<int>()) throw new SkillEditorStore.EditException(tooLong);
        var request = new LlmRequest(LlmFeature.AgentChat, prompt["system"]!.GetValue<string>(), null, evidence,
            prompt["schemaName"]!.GetValue<string>(), prompt["schema"]!.AsObject(), prompt["maxOutputTokens"]!.GetValue<int>(), Effort.Low,
            TimeSpan.FromSeconds(prompt["timeoutSeconds"]!.GetValue<int>()), null, tag) { ExactSingleSend = true };
        if (!usesKey) return new(connector, model, request, null, binding);

        var prices = JsonNode.Parse(File.ReadAllText(Path.Combine(shared, "catalog", "llm-image-prices.json")));
        var priced = connector.Id == ConnectorId.ClaudeCode ? ConnectorId.Anthropic : connector.Id;
        var rates = prices?["connectors"]?[LlmCatalog.WireId(priced)]?["usdPerMillionInputTokens"] as JsonObject;
        if (rates is null || rates.Count == 0) throw new SkillEditorStore.EditException("VoxClip can't price this request against the video’s cap.");
        static decimal Rate(JsonNode? value) => decimal.Parse(value!.GetValue<string>(), CultureInfo.InvariantCulture);
        var rate = rates[model] is { } exact ? Rate(exact) : rates.Max(pair => Rate(pair.Value));
        var input = bytes + Encoding.UTF8.GetByteCount(request.System) + Encoding.UTF8.GetByteCount(request.Schema.ToJsonString()) + 2048;
        var estimate = decimal.Ceiling((input * 1.25m + request.MaxOutputTokens * 10) * rate / 10000) / 100;
        return new(connector, model, request, estimate, binding);
    }
}
