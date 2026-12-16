using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Music;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.VoiceLab;

namespace VoxClip.App.ViewModels;

internal sealed record MusicInlineResult(Project Placed, string AssetId, decimal SpentUsd);

/// <summary>Paid music was charged and stored, and placement did not finish (#129).</summary>
internal sealed class MusicBedInterrupted(string? assetId, decimal spent, string? detail = null) : Exception(detail)
{
    internal string? AssetId { get; } = assetId;
    internal decimal Spent { get; } = spent;
}

/// <summary>The quoted price moved before anything was charged (#129).</summary>
internal sealed class PaidPriceUpdated(decimal usd) : Exception
{
    internal decimal Usd { get; } = usd;
}

/// <summary>Headless music beds shared by the Music section and the change card (#129). Inline generation never opens the Music panel.</summary>
internal sealed class MusicBedService
{
    private (MusicCandidate Candidate, (string File, string Sha256, string Path) Stored, string? ClipId, ClipPlanMusicShape? Shape, string? Mood)? pending;

    internal static ProjectMusic Unique(ProjectMusic entry, Project basis, Project live)
    {
        var taken = basis.Music.Concat(live.Music).Select(item => item.Id).ToHashSet(StringComparer.Ordinal);
        if (!taken.Contains(entry.Id)) return entry;
        var suffix = 2;
        while (taken.Contains(entry.Id + "-" + suffix.ToString(System.Globalization.CultureInfo.InvariantCulture))) suffix++;
        return entry with { Id = entry.Id + "-" + suffix.ToString(System.Globalization.CultureInfo.InvariantCulture) };
    }

    internal static async Task<ProjectMusic> ShapeAsync(MusicCandidate candidate, (string File, string Sha256, string Path) stored,
        Func<string, CancellationToken, Task<double>> duration, string? clipId, Project basis, Project live,
        ClipPlanMusicShape? timelineShape, double? gainDb, string? mood, double? seriesLength, CancellationToken ct)
    {
        var seconds = await duration(stored.Path, ct);
        var entry = MusicAssetStore.Entry(candidate, stored, seconds, clipId);
        MusicAssetStore.RememberGenerated(entry, stored.Path, mood);
        if (seriesLength > seconds) timelineShape = timelineShape?.WholeBed;
        if (gainDb is { } gain) entry = entry with { GainDb = Math.Round(Math.Clamp(gain, -40, 0) * 2) / 2 };
        if (timelineShape is not null)
        {
            try { entry = timelineShape.Place(entry, basis, clipId); }
            catch (Exception exception) when (exception is HarnessException or VoxClipException) { }
        }
        return Unique(entry, basis, live);
    }

    internal bool TryPending(string? assetId, out (MusicCandidate Candidate, (string File, string Sha256, string Path) Stored, string? ClipId, ClipPlanMusicShape? Shape, string? Mood) saved)
    {
        saved = default;
        if (pending is not { } held || assetId is null || MusicAssetStore.Id(held.Stored.Sha256) != assetId) return false;
        saved = held;
        return true;
    }

    internal async Task<MusicInlineResult> GenerateInlineAsync(Project basis, Project live, string clipId, string brief,
        ClipPlanMusicShape? musicShape, decimal approvedMaxUsd, string projectId, string dataRoot, string? sharedRoot,
        Func<MusicQuote, Action, CancellationToken, Task<byte[]>> compose, Func<string, CancellationToken, Task<double>> duration,
        Action<decimal> onAcceptedCharge, Action<string> onPersistedAsset, CancellationToken ct)
    {
        var requote = QuotedUsd(basis, clipId, sharedRoot);
        if (requote is { } updated && updated > approvedMaxUsd) throw new PaidPriceUpdated(updated);
        var price = requote ?? approvedMaxUsd;
        var length = Length(basis, clipId);
        var estimate = new CostEstimate("elevenlabs", "musicCompose", length, "second", price, null, "catalog");
        var quote = new MusicQuote(Guid.NewGuid(), brief, length, estimate, DateTimeOffset.UtcNow);
        var candidate = new MusicCandidate("inline-" + quote.Id.ToString("N"), MusicSource.Generated, brief, MusicLicense.Generated, "mp3")
        {
            Prompt = brief, DurationSeconds = length, Estimate = estimate,
        };
        var charged = false;
        string? assetId = null;
        try
        {
            var audio = await compose(quote, () =>
            {
                if (charged) return;
                charged = true;
                onAcceptedCharge(price);
            }, ct);
            var stored = MusicAssetStore.Store(audio, candidate.Title, candidate.FileExtension, projectId, dataRoot);
            assetId = MusicAssetStore.Id(stored.Sha256);
            pending = (candidate, stored, clipId, musicShape, brief);
            onPersistedAsset(assetId);
            var entry = await ShapeAsync(candidate, stored, duration, clipId, basis, live, musicShape, null, brief, null, ct);
            var placed = MusicProject.Setting(entry, clipId, basis);
            return new(placed, assetId, price);
        }
        catch (PaidPriceUpdated) { throw; }
        catch (Exception exception) when (charged && exception is not OutOfMemoryException)
        {
            throw new MusicBedInterrupted(assetId, price, exception.Message);
        }
    }

    internal async Task<Project> PlaceStoredAsync(Project basis, Project live, string assetId,
        Func<string, CancellationToken, Task<double>> duration, CancellationToken ct)
    {
        if (!TryPending(assetId, out var saved)) throw new InvalidOperationException("The paid track is saved but isn't ready to place.");
        var entry = await ShapeAsync(saved.Candidate, saved.Stored, duration, saved.ClipId, basis, live, saved.Shape, null, saved.Mood, null, ct);
        return MusicProject.Setting(entry, saved.ClipId, basis);
    }

    internal static decimal? QuotedUsd(Project basis, string clipId, string? sharedRoot)
    {
        if (string.IsNullOrEmpty(sharedRoot)) return null;
        var seconds = RenderCallerInputs.Timeline(basis, clipId).Duration;
        var estimate = MusicPricing.Estimate(MusicPricing.LengthSeconds(seconds), VoiceLabPrices.Load(sharedRoot));
        return estimate.Usd is { } usd ? Math.Ceiling(usd * 100) / 100 : null;
    }

    private static int Length(Project basis, string clipId)
    {
        var seconds = RenderCallerInputs.Timeline(basis, clipId).Duration;
        return MusicPricing.LengthSeconds(seconds);
    }
}
