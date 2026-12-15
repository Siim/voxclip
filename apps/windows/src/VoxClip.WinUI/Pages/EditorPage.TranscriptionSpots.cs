using System.Security.Cryptography;
using System.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.Models;
using VoxClip.Core.Services.Speech;
using VoxClip.Media.Pipeline;

namespace VoxClip.App.Pages;

public sealed partial class EditorPage
{
    internal Task RetryTranscriptionSpotsAsync(IReadOnlySet<string>? ids = null, TranscriptEngine? choice = null) =>
        RetryTranscriptionSpotsAsync(ids, choice, null);

    private async void ConfirmPaidSpotRetryClicked(object sender, RoutedEventArgs args)
    {
        if (ViewModel.ConfirmPaidSpotRetry() is { } approved)
            await RetryTranscriptionSpotsAsync(approved.Ids, TranscriptEngine.Elevenlabs, approved);
    }

    private void CancelPaidSpotRetryClicked(object sender, RoutedEventArgs args) => ViewModel.CancelPaidSpotRetry();

    private void EditorNoticeClosed(InfoBar sender, object args) => ViewModel.CancelPaidSpotRetry();

    /// <summary>The restore warning's own InfoBar was closed: it stays closed until the next refusal (r23 C1).</summary>
    private void RestoreWarningClosed(InfoBar sender, object args) => ViewModel.DismissRestoreWarning();

    private Task RetryTranscriptionSpotsAsync(IReadOnlySet<string>? ids, TranscriptEngine? choice, EditorViewModel.PaidSpotRetry? approved) => RunAsync(async () =>
    {
        if (ViewModel.Busy || ViewModel.IsReadOnly || MediaPath is not { } path || ViewModel.Project.Transcript is not { } transcript) return;
        ViewModel.CancelPaidSpotRetry();
        var engine = choice ?? transcript.Engine.Id;
        if (!EditorViewModel.SupportsSpotEngine(engine)) { ViewModel.Notice = EditorViewModel.AppleSpeechSpotsReason; return; }
        var spots = ViewModel.TranscriptionSpots(ids);
        if (spots.Count == 0) return;
        var baseline = ViewModel.Project;
        var sources = new[] { baseline.Media.Source }.Concat(baseline.Media.AdditionalSources ?? [])
            .ToDictionary(source => source.ContentKey, StringComparer.Ordinal);
        var paths = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (var key in spots.Select(spot => spot.SourceKey!).Distinct(StringComparer.Ordinal))
        {
            var recordingPath = key == baseline.Media.Source.ContentKey ? path : ViewModel.ResolvedRecordingPath(sources[key]);
            if (recordingPath is null) { ViewModel.Notice = "Locate the original recording before transcribing its spots. No audio was sent."; return; }
            paths.Add(key, recordingPath);
        }
        var paid = engine == TranscriptEngine.Elevenlabs;
        if (paid && approved is null)
        {
            if (!ViewModel.OfferPaidSpotRetry(spots)) ViewModel.Notice = "Price unavailable. No audio was sent.";
            return;
        }
        var quote = approved?.Quote;
        var ct = lifetime.Token;
        ViewModel.Busy = true;
        App.Services.BusyOperations++;
        try
        {
            void RequireCurrent()
            {
                ct.ThrowIfCancellationRequested();
                if (!ReferenceEquals(ViewModel.Project, baseline) || MediaPath != path || ViewModel.IsReadOnly)
                    throw new OperationCanceledException();
            }
            RequireCurrent();
            LanguageChoice language = transcript.Language is null or "auto" or "" ? new LanguageChoice.Auto() : new LanguageChoice.Forced(transcript.Language);
            var plan = new TranscriptionPlan(engine, paid ? ElevenLabsScribe.ModelId : transcript.Engine.ModelId, language, new());
            if (!paid && engine != transcript.Engine.Id)
            {
                var route = await TranscriptionRouting.RouteAsync(App.Services.Models as ModelCatalog ?? new ModelCatalog(), App.Services.Downloads,
                    null, transcript.Language ?? "auto", TranscriptionRouting.InstalledMemoryBytes, false, null, ct);
                if (route.Plan is { } localPlan) plan = localPlan;
                else if (route.Detector is { } detector) plan = new(engine, detector, language, new());
                else { ViewModel.Notice = string.IsNullOrEmpty(route.Message) ? "Install a Whisper model before retrying these spots." : route.Message; return; }
            }
            RequireCurrent();
            ViewModel.Notice = "Transcribing unclear spots…";
            var day = DateOnly.FromDateTime(DateTime.Now);
            var duration = spots.Sum(spot => spot.End - spot.Start);
            await ViewModel.TranscribeSpotsAsync(spots.Select(spot => spot.Id).ToHashSet(StringComparer.Ordinal), approved is not null, async (spot, token) =>
            {
                var source = sources[spot.SourceKey!];
                var recordingPath = paths[source.ContentKey];
                using var sourceRead = new FileStream(recordingPath, FileMode.Open, FileAccess.Read, FileShare.Read);
                using var lease = await App.Services.CacheKeys.LeaseAsync(source.ContentKey, token);
                var media = await App.Services.Probe.ProbeAsync(recordingPath, token);
                if (media.Audio is null || Math.Abs(media.DurationSeconds - source.DurationSeconds) > 0.05 ||
                    await App.Services.Projects.ComputeContentKeyAsync(recordingPath, null, token) != source.ContentKey)
                    throw new InvalidOperationException("This recording changed or has no audio. Find the original recording before transcribing. Your edits are saved.");
                var audio = await App.Services.Cache.ExtractAudioAsync(App.Services.Audio, media, source.ContentKey, null, token);
                var folder = Directory.CreateTempSubdirectory("voxclip-spot-");
                try
                {
                    var (slice, offset) = await FfmpegAudioExtractor.SliceAsync(audio.Audio, spot, Path.Combine(folder.FullName, "spot.wav"), token);
                    token.ThrowIfCancellationRequested();
                    if (ViewModel.IsReadOnly || !ViewModel.IsCurrentSpot(spot)) return [];
                    var identity = FormattableString.Invariant($"{source.ContentKey}-spot-{offset:R}-{slice.SampleCount}");
                    var key = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(identity))).ToLowerInvariant();
                    var cost = quote * (decimal)((spot.End - spot.Start) / duration);
                    var job = Guid.NewGuid();
                    var uploaded = 0;
                    if (cost is { } amount) TranscriptionSpendState.Shared.Begin(job, amount);
                    try
                    {
                        var request = new TranscriptionRequest(plan, slice, key)
                        {
                            Observe = cost is { } estimate ? evidence =>
                            {
                                if (evidence.Kind == TranscriptionEvidenceKind.UploadStarted) Interlocked.Exchange(ref uploaded, 1);
                                TranscriptionSpendState.Shared.Observe(job, day, estimate, evidence);
                            } : null,
                        };
                        var result = await App.Services.Transcription.TranscribeAsync(request, null, null, token);
                        if (cost is { } charged) TranscriptionSpendState.Shared.Completed(job, day, charged, result.FromCache);
                        return result.Words.Select(word => word with { Start = word.Start + offset, End = word.End + offset,
                            RawStart = word.RawStart + offset, RawEnd = word.RawEnd + offset }).ToArray();
                    }
                    finally { if (cost is not null) TranscriptionSpendState.Shared.End(job, Volatile.Read(ref uploaded) != 0); }
                }
                finally { folder.Delete(true); }
            }, ct, choice);
        }
        finally
        {
            if (ViewModel.Notice == "Transcribing unclear spots…") ViewModel.Notice = "";
            App.Services.BusyOperations--;
            ViewModel.Busy = false;
        }
    }, "Transcribe these spots again");
}
