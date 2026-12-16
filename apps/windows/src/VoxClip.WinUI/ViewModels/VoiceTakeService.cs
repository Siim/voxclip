using VoxClip.App.Services;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Logging;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Speech;
using VoxClip.Core.Services.VoiceLab;
using VoxClip.Media.VoiceLab;
using Project = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.App.ViewModels;

internal sealed record VoiceTakePayload(IReadOnlyList<VoiceLabSegment> Segments, IReadOnlyList<VoiceLabAsset> Assets,
    VoiceLabVoiceReference? Voice, string AssetId, decimal SpentUsd);

internal sealed record VoiceTakeInlineResult(Project Placed, string AssetId, decimal SpentUsd);

/// <summary>The take was saved and charged, and placement did not finish (#129). Recovery places this payload without a second charge.</summary>
internal sealed class VoiceTakeInterrupted(VoiceTakePayload? payload) : Exception
{
    internal VoiceTakePayload? Payload { get; } = payload;
}

/// <summary>Headless voice takes shared by Rewrite and the change card (#129). Inline generation never opens Rewrite or writes the live project.</summary>
internal sealed class VoiceTakeService
{
    private readonly Dictionary<string, VoiceTakePayload> saved = new(StringComparer.Ordinal);

    internal Func<Project, string, IReadOnlyList<string>, string, decimal, CancellationToken, Task<VoiceTakePayload>>? Produce { get; set; }

    internal static RewriteGenerationBackend OpenBackend(DataLocations data, IKeyProvider keys, ILog log, VoiceLabPriceCatalog prices,
        ElevenLabsRegion region, string projectId, Func<bool> current, Func<Action, Task> onUi, VoiceLabLocalTiming? localTiming) =>
        new(data, keys, log, prices, region, projectId, current, onUi, localTiming);

    internal static Task ExecuteWindowAsync(RewriteGeneration window, Func<string, CancellationToken, Task<bool>> confirmChangedCost,
        VoiceLabTakeRunQuote quote) =>
        window.GenerateAsync(confirmChangedCost, quote, autoplay: false);

    internal static void AutoSelect(RewriteGeneration generation)
    {
        if (generation.VideoChoice is not null || generation.Selected is not { Selectable: true, Fits: false }) return;
        var valid = generation.ValidVideoChoices;
        generation.SetVideoChoice(valid.Count > 0 ? valid[0] : null);
    }

    internal VoiceTakePayload? Saved(string? assetId) =>
        assetId is not null && saved.TryGetValue(assetId, out var payload) ? payload : null;

    internal void Remember(VoiceTakePayload payload)
    {
        if (payload.AssetId.Length > 0) saved[payload.AssetId] = payload;
    }

    internal async Task<VoiceTakeInlineResult> GenerateInlineAsync(Project basis, string clipId, IReadOnlyList<string> wordIds,
        string replacementText, decimal approvedMaxUsd, Action<decimal> onAcceptedCharge, Action<string> onPersistedAsset, CancellationToken ct)
    {
        if (Produce is not { } produce) throw new InvalidOperationException("Voice Lab isn't ready to generate this version.");
        if (approvedMaxUsd < 0) throw new InvalidOperationException("This price is out of date. Review the offer again.");
        ct.ThrowIfCancellationRequested();
        onAcceptedCharge(approvedMaxUsd);
        VoiceTakePayload payload;
        try
        {
            payload = await produce(basis, clipId, wordIds, replacementText, approvedMaxUsd, ct);
        }
        catch (VoiceTakeInterrupted interrupted)
        {
            if (interrupted.Payload is { } savedTake) Remember(savedTake);
            if (interrupted.Payload?.AssetId is { Length: > 0 } asset) onPersistedAsset(asset);
            throw;
        }
        Remember(payload);
        if (payload.AssetId.Length > 0) onPersistedAsset(payload.AssetId);
        var scope = clipId.Length > 0 ? VoiceLabOutputScope.Clip(clipId) : VoiceLabOutputScope.Full;
        var words = Math.Max(1, wordIds.Count);
        var action = clipId.Length == 0 ? "Rewrite full take" : $"Rewrite {words} words";
        try
        {
            var placed = VoiceLabPlacement.Apply(basis, payload.Segments, payload.Assets, payload.Voice, scope, action, DateTimeOffset.UtcNow)
                with { ModifiedAt = basis.ModifiedAt };
            return new(placed, payload.AssetId, approvedMaxUsd);
        }
        catch (Exception exception) when (exception is not OutOfMemoryException and not OperationCanceledException)
        {
            throw new VoiceTakeInterrupted(payload);
        }
    }

#if DEBUG
    internal static (RewriteGeneration Generation, Func<int> HttpCalls, Action Release) FixtureGeneration(RewriteSession session, string state)
    {
        var fake = new DebugRewriteTakeRunner(Path.Combine(VoxClip.Core.Services.Project.SharedResources.ResolveRoot(), "fixtures", "voice-lab", "take-run-cases.json"))
        { State = state };
        var generation = new RewriteGeneration(fake, fake.DiscoverAsync,
            (voiceId, modelId, seed, ct) => session.GenerationInputAsync(voiceId, modelId, seed, true,
                (request, _) => Task.FromResult(RewriteSourceFixture.Silent(request)), ct),
            _ => Task.FromResult(true), _ => Task.FromResult<decimal?>(null), () => session.GenerationIsCurrent);
        return (generation, () => fake.HttpCalls, fake.Dispose);
    }
#endif
}
