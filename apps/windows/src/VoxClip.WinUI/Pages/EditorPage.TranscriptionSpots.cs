using System.Security.Cryptography;
using System.Text;
using Microsoft.UI.Xaml.Controls;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Media.Pipeline;

namespace VoxClip.App.Pages;

public sealed partial class EditorPage
{
    internal Task RetryTranscriptionSpotsAsync(IReadOnlySet<string>? ids = null) => RunAsync(async () =>
    {
        if (ViewModel.Busy || ViewModel.IsReadOnly || MediaPath is not { } path || ViewModel.Project.Transcript is not { } transcript) return;
        var spots = ViewModel.TranscriptionSpots(ids);
        if (spots.Count == 0) return;
        var baseline = ViewModel.Project;
        var paid = ViewModel.PaidTranscriptionSpots;
        var quote = ViewModel.EstimateTranscriptionSpots(spots);
        if (paid && quote is null) { ViewModel.Notice = "Price unavailable. No audio was sent."; return; }
        var ct = lifetime.Token;
        ViewModel.Busy = true;
        App.Services.BusyOperations++;
        try
        {
            if (paid)
            {
                var confirmation = new ContentDialog
                {
                    XamlRoot = XamlRoot, Title = "Transcribe these spots again?",
                    Content = $"Only these unclear spots and a little surrounding audio are sent to ElevenLabs. Estimated cost: {ViewModel.TranscriptionSpotPriceLabel(quote)}.",
                    PrimaryButtonText = "Upload and Transcribe", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close,
                };
                if (await confirmation.ShowAsync() != ContentDialogResult.Primary) return;
            }
            void RequireCurrent()
            {
                ct.ThrowIfCancellationRequested();
                if (!ReferenceEquals(ViewModel.Project, baseline) || MediaPath != path || ViewModel.IsReadOnly)
                    throw new OperationCanceledException();
            }
            RequireCurrent();
            ViewModel.Notice = "Transcribing unclear spots…";
            var source = baseline.Media.Source;
            using var sourceRead = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
            using var lease = await App.Services.CacheKeys.LeaseAsync(source.ContentKey, ct);
            var media = await App.Services.Probe.ProbeAsync(path, ct);
            if (media.Audio is null || Math.Abs(media.DurationSeconds - source.DurationSeconds) > 0.05 ||
                await App.Services.Projects.ComputeContentKeyAsync(path, null, ct) != source.ContentKey)
                throw new InvalidOperationException("This video changed or has no audio. Find the original video before transcribing. Your edits are saved.");
            var audio = await App.Services.Cache.ExtractAudioAsync(App.Services.Audio, media, source.ContentKey, null, ct);
            RequireCurrent();
            LanguageChoice language = transcript.Language is null or "auto" or "" ? new LanguageChoice.Auto() : new LanguageChoice.Forced(transcript.Language);
            var plan = new TranscriptionPlan(transcript.Engine.Id, transcript.Engine.ModelId, language, new());
            var day = DateOnly.FromDateTime(DateTime.Now);
            var duration = spots.Sum(spot => spot.End - spot.Start);
            var count = await ViewModel.TranscribeSpotsAsync(spots.Select(spot => spot.Id).ToHashSet(StringComparer.Ordinal), paid, async (spot, token) =>
            {
                var folder = Directory.CreateTempSubdirectory("voxclip-spot-");
                try
                {
                    var (slice, offset) = await FfmpegAudioExtractor.SliceAsync(audio.Audio, spot, Path.Combine(folder.FullName, "spot.wav"), token);
                    RequireCurrent();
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
            }, ct);
            ViewModel.Notice = count == 0 ? "No more words found." : $"Recovered words in {count} unclear spots.";
        }
        finally
        {
            if (ViewModel.Notice == "Transcribing unclear spots…") ViewModel.Notice = "";
            App.Services.BusyOperations--;
            ViewModel.Busy = false;
        }
    }, "Transcribe these spots again");
}
