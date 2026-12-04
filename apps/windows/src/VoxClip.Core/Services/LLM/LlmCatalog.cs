using System.Text.Json;
using System.Text.Json.Nodes;
using System.Reflection;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Project;

namespace VoxClip.Core.Services.LLM;

public sealed partial class LlmCatalog
{
    private readonly string? root;
    private JsonObject? data;
    /// <summary>Resolve the one shared catalog lazily through SharedResources.</summary>
    public LlmCatalog() { }
    /// <summary>Eagerly load the shared provider catalog; plan §4.2.2 W7.</summary>
    public static LlmCatalog Load(string sharedRoot)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(sharedRoot);
        var catalog = new LlmCatalog(sharedRoot);
        _ = catalog.Data;
        return catalog;
    }
    internal LlmCatalog(string sharedRoot) => root = sharedRoot;
    internal string SharedRoot => root ?? SharedResources.ResolveRoot();
    internal JsonObject Data => data ??= ReadAsset("catalog/llm-providers.json");
    internal JsonObject ReadAsset(string relative)
    {
        try
        {
            var asset = JsonNode.Parse(File.ReadAllText(Path.Combine(SharedRoot, relative)))!.AsObject();
            if (asset["schemaVersion"]?.GetValue<int>() != 1) throw new JsonException();
            return asset;
        }
        catch (Exception exception) when (exception is IOException or JsonException or InvalidOperationException)
        {
            throw new VoxClipException(VoxClipErrorCode.SharedResourcesMissing, "VoxClip is missing some of its files. Reinstall VoxClip.");
        }
    }
    internal JsonObject Provider(ConnectorId id) => Data["connectors"]!.AsArray().OfType<JsonObject>().Single(provider => provider["id"]!.GetValue<string>() == WireId(id));
    internal async Task<int> ResolveContextTokensAsync(ILlmConnector connector, string model, CancellationToken ct,
        IReadOnlyList<LlmModel>? models = null, bool queryConnector = true)
    {
        if (queryConnector)
        {
            var context = await connector.GetContextTokensAsync(model, ct).ConfigureAwait(false);
            if (context is not null) return context.Value;
            models ??= await connector.GetModelsAsync(false, ct).ConfigureAwait(false);
            if (models.FirstOrDefault(candidate => candidate.Id == model)?.ContextTokens is { } selected) return selected;
        }
        if (Model(connector.Id, model)?["contextTokens"]?.GetValue<int>() is { } curated) return curated;
        return connector.Id switch {
            ConnectorId.Ollama or ConnectorId.LmStudio => 4096,
            ConnectorId.AppleFoundation => throw LlmErrors.Create(LlmErrorKind.Unavailable, "The runtime context size is unavailable."),
            _ => 128000
        };
    }

    internal JsonObject? Model(ConnectorId id, string model) => Provider(id)["models"]?.AsArray().OfType<JsonObject>().FirstOrDefault(item => item["id"]!.GetValue<string>() == model);
    internal IReadOnlyList<LlmModel> Models(ConnectorId id) => Provider(id)["models"]!.AsArray().OfType<JsonObject>()
        .Select(model => new LlmModel(model["id"]!.GetValue<string>(), model["name"]!.GetValue<string>(), model["tier"]?.GetValue<string>(), model["contextTokens"]?.GetValue<int>(), ModelSource.Curated)).ToArray();
    internal string? Fallback(ConnectorId id, string model) => Provider(id)["fallbackOrder"]!.AsArray().Select(item => item!.GetValue<string>()).FirstOrDefault(item => item != model);
    /// <summary>The connector's catalog effort levels (<c>effort.values</c>), lowercased; empty when it takes no effort.</summary>
    internal IReadOnlyList<string> EffortLevels(ConnectorId id) => (Provider(id)["effort"]?["values"] as JsonArray ?? [])
        .Select(value => value?.GetValue<string>().ToLowerInvariant()).OfType<string>().ToArray();
    /// <summary>The level an AI decision feature sends on <paramref name="id"/>, from the catalog alone; null for a connector that ignores
    /// effort (local servers, Apple, xAI). Codex shows its catalog default; a named model may list more (AI §6.9).</summary>
    public Effort? DecisionEffort(ConnectorId id) => EffortLevel.Resolve(EffortLevel.Decision, EffortLevels(id));
    /// <summary>Whether the connector passes a request's images on (<c>images.supported</c>, ai.md §19.3); false when the entry says
    /// nothing.</summary>
    public bool SupportsImages(ConnectorId id) => Provider(id)["images"]?["supported"] is JsonValue supported && supported.TryGetValue<bool>(out var value) && value;
    /// <summary>The most images one request may carry (<c>images.maxPerRequest</c>); 0 for a connector that takes none.</summary>
    public int MaximumImages(ConnectorId id) => SupportsImages(id) && Provider(id)["images"]?["maxPerRequest"] is JsonValue maximum && maximum.TryGetValue<int>(out var count) ? Math.Max(0, count) : 0;
    /// <summary>The images a send to <paramref name="id"/> passes on: none for a connector without image support, else at most its maximum.</summary>
    internal IReadOnlyList<LlmImage> Images(LlmRequest request, ConnectorId id) => request.Images.Take(MaximumImages(id)).ToArray();
    /// <summary>The CLI flags Claude Code's <c>--help</c> must list before images go as stream-json (<c>images.requiredFlags</c>).</summary>
    internal IReadOnlyList<string> ImageRequiredFlags(ConnectorId id) => (Provider(id)["images"]?["requiredFlags"] as JsonArray ?? [])
        .Select(flag => flag is JsonValue value && value.TryGetValue<string>(out var text) ? text : null).OfType<string>().ToArray();
    internal TimeSpan Timeout(string kind) => TimeSpan.FromSeconds(Data["policy"]!["timeoutsSeconds"]![kind]!.GetValue<double>());
    internal int Cap(ConnectorId id, int requested) => Math.Min(requested, Provider(id)["maxOutputTokensCap"]?.GetValue<int>() ?? requested);
    internal double BytesPerToken => Data["policy"]!["tokenEstimate"]!["utf8BytesPerToken"]!.GetValue<double>();
    internal int Estimate(string? text) => Domain.Clips.ClipWindowing.Estimate(text, BytesPerToken);
    internal TimeSpan RetryBackoff(int attempt) => TimeSpan.FromSeconds(Data["policy"]!["retry"]!["backoffSeconds"]![attempt]!.GetValue<double>());
    internal TimeSpan MaxRetryAfter => TimeSpan.FromSeconds(Data["policy"]!["retry"]!["maxRetryAfterSeconds"]!.GetValue<double>());
    internal static string WireId(ConnectorId id) => id switch { ConnectorId.OpenAI => "openai", ConnectorId.LmStudio => "lmstudio", ConnectorId.AppleFoundation => "apple-foundation", ConnectorId.ClaudeCode => "claude-code", _ => id.ToString().ToLowerInvariant() };
    internal static string FeatureId(LlmFeature feature) => feature switch { LlmFeature.ClipFinder => "clipFinder", LlmFeature.AiTighten => "aiTighten", LlmFeature.VoiceRewrite => "voiceRewrite", LlmFeature.CaptionPick => "captionPick", LlmFeature.ClipAutopilot => "clipAutopilot", LlmFeature.AskClaude => "askClaude", LlmFeature.ProjectGroupSuggestion => "projectGroupSuggestion", _ => "test" };
    /// <summary>Build the shared catalog's connection test with the connector's timeout; AI §10.2.</summary>
    public LlmRequest TestRequest(ConnectorId id)
    {
        var test = Data["testRequest"]!;
        return new(LlmFeature.Test, test["system"]!.GetValue<string>(), null, test["instruction"]!.GetValue<string>(),
            test["schemaName"]!.GetValue<string>(), test["schema"]!.DeepClone().AsObject(), test["maxOutputTokens"]!.GetValue<int>(),
            Effort.Low, Timeout(id is ConnectorId.ClaudeCode or ConnectorId.Codex ? "cliTest" : "test"), "en", "test");
    }
}

internal static class LlmRuntime
{
    internal static readonly JsonSerializerOptions CompactJson = VoxClip.Core.Domain.Shared.JsonFormatting.CreateOptions(new() { Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping });
    internal static readonly HttpClient Http = new(CreateHttpHandler()) { Timeout = System.Threading.Timeout.InfiniteTimeSpan };
    internal static readonly AsyncLocal<HttpClient?> ScopedKeyedHttp = new();
    internal static HttpClient KeyedHttp => ScopedKeyedHttp.Value ?? Http;
    internal static SocketsHttpHandler CreateHttpHandler() => new() { UseCookies = false, AllowAutoRedirect = false };
    internal static readonly string Version = typeof(LlmRuntime).Assembly.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion.Split('+')[0] ?? "0.0.0";
}

internal sealed class EmptyKeys : IKeyProvider
{
    public Task<string?> GetKeyAsync(string account, CancellationToken ct) { ct.ThrowIfCancellationRequested(); return Task.FromResult<string?>(null); }
}
