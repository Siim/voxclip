using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.Media;
using VoxClip.Core.Services.Models;

namespace VoxClip.App.Services;

internal static class RecordingImportSpeech
{
    internal sealed record PreviewAudio(AudioExtractionResult Result, string Key, IDisposable Lease) : IDisposable
    {
        public void Dispose() => Lease.Dispose();
    }

    internal static Task<PreviewAudio?> TryExtractAsync(MediaInfo? preview, CancellationToken ct) =>
        preview is null ? Task.FromResult<PreviewAudio?>(null) : Task.Run(() => ExtractAsync(preview, ct), ct);

    private static async Task<PreviewAudio?> ExtractAsync(MediaInfo preview, CancellationToken ct)
    {
        IDisposable? lease = null;
        try
        {
            var services = App.Services;
            using var source = File.OpenRead(preview.Path);
            var key = await services.Projects.ComputeContentKeyAsync(preview.Path, null, ct).ConfigureAwait(false);
            lease = await services.CacheKeys.LeaseAsync(key, ct).ConfigureAwait(false);
            var audio = await services.Cache.ExtractAudioAsync(services.Audio, preview, key, null, ct).ConfigureAwait(false);
            var result = new PreviewAudio(audio, key, lease);
            lease = null;
            return result;
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or VoxClipException) { return null; }
        finally { lease?.Dispose(); }
    }

    internal static async Task<Transcript?> TryTranscribeAsync(MediaInfo? preview, CancellationToken ct)
    {
        if (preview is null) return null;
        try
        {
            var services = App.Services;
            if (services.Get("transcription.engineMode", "local") != "local") return null;
            var language = services.Get("transcription.language", "auto");
            var catalogue = services.Models as ModelCatalog ?? new ModelCatalog();
            var route = await TranscriptionRouting.RouteAsync(catalogue, services.Downloads, null, language,
                TranscriptionRouting.InstalledMemoryBytes, false, null, ct).ConfigureAwait(false);
            if (route.Plan is null && route.Detector is null) return null;
            using var previewAudio = await TryExtractAsync(preview, ct).ConfigureAwait(false);
            if (previewAudio is null) return null;
            var audio = previewAudio.Result.Audio;
            if (route.Detector is not null)
                route = await TranscriptionRouting.RouteAsync(catalogue, services.Downloads, null, language,
                    TranscriptionRouting.InstalledMemoryBytes, false, (detector, token) => services.DetectLanguageAsync(
                        new(new(TranscriptEngine.Whispercpp, detector, new LanguageChoice.Auto(), new()), audio, previewAudio.Key), token), ct).ConfigureAwait(false);
            return route.Plan is { } plan ? await services.Transcription.TranscribeAsync(new(plan, audio, previewAudio.Key),
                new Progress<TranscriptionProgress>(), ct).ConfigureAwait(false) : null;
        }
        catch (Exception error) when (error is not OperationCanceledException and not OutOfMemoryException)
        {
            App.Services.Log.Write(Core.Services.Logging.LogLevel.Warn, "project", $"action=Preview transcription code={error.GetType().Name}");
            return null;
        }
    }
}
