using System.Buffers.Binary;
using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Speech;
using VoxClip.Core.Services.VoiceLab;
using VoxClip.Media.VoiceLab;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Media.Tests.VoiceLab;

public sealed partial class VoiceLabTakeRunTests
{
    [Fact]
    public async Task NewTakeRunCarriesHardJoinMetadataThroughQa()
    {
        await using var fixture = new Fixture(input => input with { HardJoinSmoothing = true });
        fixture.Remote.Duration = 3.72;
        var quote = await fixture.Prepare();
        var result = await fixture.Run.ExecuteAsync(quote, true, ct: Token);
        var row = Assert.Single(result.Rows);
        var audio = Assert.IsType<VoiceLabTakeAudio>(row.Audio);
        Assert.True(audio.Fit.Plan.HardJoinSmoothing);
        Assert.NotNull(audio.MicroPauseIn);
        Assert.NotNull(audio.MicroPauseOut);
        Assert.Equal(2, audio.SeamExcesses!.Count);
        Assert.DoesNotContain(row.Qa!.Failures, failure => failure != VoiceLabTakeQaFailure.Loudness);
        Assert.True(row.Fits);
    }

    [Fact]
    public async Task JoinOnlyAdvisoriesDoNotStopTheRunEarly()
    {
        await using var fixture = new Fixture(input =>
        {
            var samples = input.Source.Samples(0, input.Source.TotalFrames)!.Value.ToArray();
            for (var index = 0; index < samples.Length; index++)
                if (index / 24000d is >= 1.5 and < 2.5 or >= 5.5 and < 6.5) samples[index] *= .05f;
            return input with { ContentKey = new string('a', 64), Source = VoiceLabSourceExcerpt.Whole(samples), SourceEnvelope = VoiceLabTakeProcessing.Envelope(samples, 24000) };
        });
        var result = await fixture.Run.ExecuteAsync(await fixture.Prepare(), true, ct: Token);
        Assert.Equal(VoiceLabTakeRunEnd.Completed, result.End);
        Assert.Equal(3, result.Rows.Count);
        Assert.All(result.Rows, row =>
        {
            Assert.Equal(new[] { VoiceLabTakeQaFailure.Loudness }, row.Qa!.Failures);
            Assert.True(row.Selectable, row.Failure?.ToString());
            Assert.True(row.Fits);
            Assert.True(row.RequiresJoinAdvisoryAcceptance);
            Assert.False(row.AutomaticallySelectable);
        });
        Assert.Null(result.BestAutomatic);
        var row = result.Rows[0];
        Assert.Equal(new[] { "left", "right" }, row.Qa!.JoinSeams.Select(seam => seam.Side));
        Assert.Equal(row.Qa.LufsJumpLu, row.Qa.JoinSeams.Max(seam => seam.ExcessLu));
        foreach (var seam in row.Qa.JoinSeams)
            Assert.Equal(VoiceLabLoudness.SeamJumpLu(row.Audio!.Mixed, row.Audio.SampleRate,
                seam.Side == "left" ? row.Audio.PatchStart : row.Audio.PatchEnd), seam.ExcessLu);
        var acceptedAt = DateTimeOffset.UtcNow;
        var (publication, consent) = await fixture.Run.PublishForAcceptanceAsync(row.Id, acceptedAt, Token);
        var published = new VoiceLabPublishedTake(publication.Assets, publication.Audio, publication.OutDuration, publication.Words, publication.Chunks);
        Assert.Throws<VoiceLabProjectException>(() => VoiceLabRecipeBuilder.Candidate(row, fixture.Input, published, consent, acceptedAt));
        var accepted = row.AcceptingJoinAdvisory(acceptedAt);
        var candidate = VoiceLabRecipeBuilder.Candidate(accepted, fixture.Input, published, consent, acceptedAt);
        Assert.Equal(accepted.AcceptedJoinAdvisory, candidate.Recipe!.Qa.JoinAdvisory);
        Assert.Equal(acceptedAt, candidate.Recipe.Qa.JoinAdvisory!.AcceptedAt);
        Assert.Throws<VoiceLabProjectException>(() => VoiceLabRecipeBuilder.Candidate(accepted, fixture.Input, published, consent, acceptedAt.AddTicks(-1)));
        foreach (var failure in new[] { VoiceLabTakeQaFailure.Transcript, VoiceLabTakeQaFailure.Clipping, VoiceLabTakeQaFailure.Speaker, VoiceLabTakeQaFailure.InsufficientGeneratedSpeech })
        {
            var failed = accepted with { Qa = accepted.Qa! with { Failures = [VoiceLabTakeQaFailure.Loudness, failure] } };
            Assert.Throws<VoiceLabProjectException>(() => failed.AcceptingJoinAdvisory(acceptedAt));
            Assert.Throws<VoiceLabProjectException>(() => VoiceLabRecipeBuilder.Candidate(failed, fixture.Input, published, consent, acceptedAt));
        }
        Assert.Throws<VoiceLabProjectException>(() => VoiceLabRecipeBuilder.Candidate(accepted, fixture.Input with { RecordId = "other" }, published, consent, acceptedAt));
        var segment = VoiceLabRecipeBuilder.Segment("advisory-take", [candidate], 0, fixture.Input, row.Audio!.Fit.Plan);
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/voice-lab/passage-render-v3.voxclip"));
        project = project with
        {
            Id = publication.Assets[0].File.Split('/')[0], SchemaVersion = 1, VoiceLab = new([]),
            Media = new(project.Media.Source with { DurationSeconds = 8, ContentKey = fixture.Input.ContentKey, Audio = new(24000, 1) }),
            Transcript = project.Transcript! with { Words = fixture.Input.Items },
            Edits = project.Edits with { CutWordIds = [], CutPauseIds = [], Corrections = new Dictionary<string, string>(), Clips = [], ActiveClipId = null },
            Share = new(new Dictionary<string, string>())
        };
        var voice = new VoiceLabVoiceReference(consent.RecordId, consent.Provider, consent.VoiceId, consent.RecordId, consent.VoiceName, VoiceLabVoiceStatus.Active);
        project = new VoiceLabEditCommand.Accept(segment, publication.Assets, voice).ApplyingTo(project);
        var roundTrip = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(project));
        var prepared = VoiceLabRenderContract.Prepare(roundTrip, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight);
        Assert.Equal(accepted.AcceptedJoinAdvisory!.Seams, Assert.Single(prepared.SelectedSegmentRecipes).Recipe.Qa.JoinAdvisory!.Seams);
    }

    [Fact]
    public async Task SlowTakeCarriesPaceThroughOptionsQuotesReceiptsAndRecipe()
    {
        await using var fixture = new Fixture(input => input with { Pace = 0.8, ContentKey = new string('a', 64) });
        Assert.Equal(0.8, fixture.Input.Snapshot().Pace);
        for (var index = 0; index < 3; index++) Assert.Equal(0.8, fixture.Input.Options(index).Pace);
        var quote = await fixture.Prepare();
        Assert.All(quote.Takes, take => Assert.Equal(0.8, take.Synthesis.Review.Pace));
        var result = await fixture.Run.ExecuteAsync(quote, true, ct: Token);
        var row = Assert.Single(result.Rows);
        Assert.True(row.Selectable, row.Failure?.ToString());
        Assert.Equal(0.8, row.Receipt!.Pace);
        var (publication, consent) = await fixture.Run.PublishForAcceptanceAsync(row.Id, DateTimeOffset.UtcNow, Token);
        var published = new VoiceLabPublishedTake(publication.Assets, publication.Audio, publication.OutDuration, publication.Words, publication.Chunks);
        var candidate = VoiceLabRecipeBuilder.Candidate(row, fixture.Input, published, consent, DateTimeOffset.UtcNow);
        Assert.Equal(0.8, candidate.Recipe!.Provenance.Pace);
    }
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task DialogueTakeUsesQaAndRecipeAndRecoversMissingTimingFromItsWordCheck(bool missingAlignment)
    {
        await using var fixture = new Fixture(input => input with { ModelId = "eleven_v4", ContentKey = new string('a', 64) });
        fixture.Remote.MissingAlignment = missingAlignment;
        var quote = await fixture.Prepare();
        Assert.All(quote.Takes, take => Assert.Equal("/v1/text-to-dialogue/with-timestamps?output_format=pcm_24000", take.Synthesis.Review.Endpoint));
        var result = await fixture.Run.ExecuteAsync(quote, true, ct: Token);
        var row = Assert.Single(result.Rows);
        Assert.Single(fixture.Remote.Seeds);
        var total = await fixture.Ledger.TotalAsync("elevenlabs", DateTimeOffset.UnixEpoch, Token);
        // voice-lab §8.5 timing recovery: a paid take with no provider timing is timed from its own word check, the take's
        // one approved Scribe request, which is then its QA. No second synthesis or Scribe request is made.
        Assert.NotNull(row.Generated!.Alignment);
        var wav = Assert.Single(fixture.Remote.QaWavs);
        var heardSeconds = (wav.Length - 44) / 2.0 / BinaryPrimitives.ReadInt32LittleEndian(wav.AsSpan(24));
        // A recovered take's word check hears the take's own PCM; otherwise it hears the QA mix with its source context.
        if (missingAlignment) Assert.Equal(fixture.Remote.Duration, heardSeconds, 2);
        else Assert.True(heardSeconds > fixture.Remote.Duration + 0.5, heardSeconds.ToString(System.Globalization.CultureInfo.InvariantCulture));
        Assert.Equal(VoiceLabTakeRunEnd.EarlyStop, result.End);
        Assert.True(row.Selectable, row.Failure?.ToString());
        Assert.True(row.Fits);
        Assert.True(row.Qa!.Passed);
        Assert.Equal(1, fixture.Remote.Qa);
        Assert.Equal(quote.Takes[0].Synthesis.Estimate.Usd + quote.Takes[0].Qa.Estimate.Usd, total!.Usd);
        var (publication, consent) = await fixture.Run.PublishForAcceptanceAsync(row.Id, DateTimeOffset.UtcNow, Token);
        var published = new VoiceLabPublishedTake(publication.Assets, publication.Audio, publication.OutDuration, publication.Words, publication.Chunks);
        var candidate = VoiceLabRecipeBuilder.Candidate(row, fixture.Input, published, consent, DateTimeOffset.UtcNow);
        Assert.Equal("v1/text-to-dialogue/with-timestamps", candidate.Recipe!.Provenance.Endpoint);
        Assert.Equal("eleven_v4", candidate.Recipe.Provenance.Model);
        Assert.Equal(1, candidate.Recipe.Provenance.Pace);
        Assert.True(candidate.Recipe.Qa.SpeakerPassed);
        var segment = VoiceLabRecipeBuilder.Segment("dialogue-take", [candidate], 0, fixture.Input, row.Audio!.Fit.Plan);
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/voice-lab/passage-render-v3.voxclip"));
        project = project with
        {
            Id = publication.Assets[0].File.Split('/')[0], SchemaVersion = 1, VoiceLab = new([]),
            Media = new(project.Media.Source with { DurationSeconds = 8, ContentKey = fixture.Input.ContentKey, Audio = new(24000, 1) }),
            Transcript = project.Transcript! with { Words = fixture.Input.Items },
            Edits = project.Edits with { CutWordIds = [], CutPauseIds = [], Corrections = new Dictionary<string, string>(), Clips = [], ActiveClipId = null },
            Share = new(new Dictionary<string, string>())
        };
        var voice = new VoiceLabVoiceReference(consent.RecordId, consent.Provider, consent.VoiceId, consent.RecordId, consent.VoiceName, VoiceLabVoiceStatus.Active);
        project = new VoiceLabEditCommand.Accept(segment, publication.Assets, voice).ApplyingTo(project);
        var roundTrip = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(project));
        var prepared = VoiceLabRenderContract.Prepare(roundTrip, VoiceLabOutputScope.Full, VoiceLabLabelPosition.TopRight);
        Assert.Equal("v1/text-to-dialogue/with-timestamps", Assert.Single(prepared.SelectedSegmentRecipes).Recipe.Provenance.Endpoint);
    }
    /// <summary>The word check heard nothing: no timing can be recovered without the on-device transcriber, so the take fails
    /// alone (InvalidAlignment) and the run goes on to the next take: timing is never run-fatal (Mac
    /// <c>anUnrecoverableTakeFailsAloneAndTheRunGoesOn</c>). Recovery buys nothing: one synthesis and one Scribe request per take.</summary>
    [Fact]
    public async Task AnUnrecoverableTakeFailsAloneAndTheRunGoesOn()
    {
        await using var fixture = new Fixture();
        fixture.Remote.MissingAlignment = true;
        fixture.Remote.Heard = "";
        var quote = await fixture.Prepare();
        var result = await fixture.Run.ExecuteAsync(quote, true, ct: Token);
        Assert.Equal(VoiceLabTakeRunEnd.Completed, result.End);
        Assert.Equal(quote.Takes.Count, result.Rows.Count);
        Assert.All(result.Rows, row =>
        {
            Assert.Equal(VoiceLabErrorKind.InvalidAlignment, Assert.IsType<VoiceLabException>(row.Failure).Kind);
            Assert.NotNull(row.QaReceipt);
            Assert.False(row.Selectable);
        });
        Assert.Equal(quote.Takes.Count, fixture.Remote.Seeds.Count);
        Assert.Equal(quote.Takes.Count, fixture.Remote.Qa);
        var total = await fixture.Ledger.TotalAsync("elevenlabs", DateTimeOffset.UnixEpoch, Token);
        Assert.Equal(quote.Takes.Sum(take => take.Synthesis.Estimate.Usd + take.Qa.Estimate.Usd), total!.Usd);
    }
    /// <summary>When the word check gives no timing, the free on-device transcriber does (voice-lab §8.5 step 2). The word
    /// check still decides the words: a take its word check heard nothing in fails that check, never on timing.</summary>
    [Fact]
    public async Task TheOnDeviceTranscriberTimesATakeItsWordCheckCouldNot()
    {
        await using var fixture = new Fixture();
        fixture.Remote.MissingAlignment = true;
        fixture.Remote.Heard = "";
        var local = new List<(int Samples, int Rate, string Language)>();
        fixture.Run.LocalTiming = (samples, rate, language, ct) =>
        {
            local.Add((samples.Length, rate, language));
            return Task.FromResult<IReadOnlyList<VoiceLabWord>>([new("hello", 0.1, fixture.Remote.Duration - 0.1, true)]);
        };
        var quote = await fixture.Prepare();
        var result = await fixture.Run.ExecuteAsync(quote, true, ct: Token);
        Assert.Equal(VoiceLabTakeRunEnd.Completed, result.End);
        Assert.Equal(quote.Takes.Count, local.Count);
        Assert.All(local, call => Assert.Equal(((int)(fixture.Remote.Duration * 24000), 24000, "en"), call));
        Assert.All(result.Rows, row =>
        {
            Assert.Null(row.Failure);
            Assert.NotNull(row.Generated!.Alignment);
            Assert.Contains(VoiceLabTakeQaFailure.Transcript, row.Qa!.Failures);
        });
        Assert.Equal(quote.Takes.Count, fixture.Remote.Qa);
    }
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task BatchPinsTheUnionAndDiscardsTheCorrectRemainder(bool fatalSecond)
    {
        await using var fixture = new Fixture();
        await fixture.Client.DiscoverModelsAsync(Token); await fixture.Client.DiscoverVoicesAsync(Token);
        var (runner, inputs) = fixture.Batch(3);
        var runs = runner.Runs;
        try
        {
            var batch = await runner.PrepareAsync(inputs, ct: Token);
            Assert.Empty(fixture.Remote.Seeds);
            await runner.ApproveAsync(batch); Assert.Empty(fixture.Remote.Seeds);
            fixture.Remote.Mismatches = fatalSecond ? 0 : 4;
            var progress = new VoiceLabTakeBatchProgress(batch);
            var first = await runner.ExecuteAsync(batch, 0, ct: Token);
            Assert.Equal(fatalSecond ? VoiceLabTakeRunEnd.EarlyStop : VoiceLabTakeRunEnd.Completed, first.End);
            Assert.Equal(fatalSecond ? 1 : 3, first.Rows.Count); progress.Finish(0, first);
            fixture.Clock.Advance(600); // Later windows outlive quote TTL under the union's approval.
            // A rejected key is fatal (timing never is, voice-lab §8.5).
            if (fatalSecond) { fixture.Remote.FirstStatus = 401; fixture.Remote.StatusAtSeed = 2; }
            // The rejected synthesis bills nothing, so only the first window's two requests count as sent.
            var second = await runner.ExecuteAsync(batch, 1, ct: Token);
            if (fatalSecond)
            {
                progress.Finish(1, second);
                Assert.Equal(VoiceLabTakeRunEnd.Fatal, second.End); Assert.Null(progress.Window);
                Assert.Equal(2, progress.Sent.Count); Assert.Equal(16, progress.Discarded.Count);
                Assert.False(fixture.Client.QuotesAreFresh(batch.Windows[2].Quote.Actions));
                await Assert.ThrowsAsync<VoiceLabException>(() => runner.ExecuteAsync(batch, 2, ct: Token));
                Assert.Equal(2, fixture.Remote.Seeds.Count); Assert.True(runs[0].Scratch(first.Best!.Id)!.IsValid);
                Assert.Equal(progress.SentEstimate.Usd, (await fixture.Ledger.TotalAsync("elevenlabs", DateTimeOffset.UnixEpoch, Token))!.Usd);
                return;
            }
            Assert.Equal(VoiceLabTakeRunEnd.EarlyStop, second.End); Assert.Equal(2, second.Rows.Count); progress.Finish(1, second);
            Assert.Equal(2, progress.Window); Assert.Equal(2, progress.Discarded.Count);
            Assert.False(fixture.Client.QuotesAreFresh(batch.Windows[1].Quote.Actions));
            var third = await runner.ExecuteAsync(batch, 2, ct: Token);
            Assert.Equal(VoiceLabTakeRunEnd.EarlyStop, third.End); Assert.Single(third.Rows); progress.Finish(2, third);
            Assert.Null(progress.Window); Assert.Equal(12, progress.Sent.Count); Assert.Equal(6, progress.Discarded.Count);
            Assert.Equal(6, fixture.Remote.Seeds.Count); Assert.Equal(6, fixture.Remote.Qa);
            var total = await fixture.Ledger.TotalAsync("elevenlabs", DateTimeOffset.UnixEpoch, Token);
            Assert.Equal(progress.SentEstimate.Usd, total!.Usd);
            var scratch = runs[1].Scratch(second.Best!.Id)!;
            await runner.DiscardAsync(1); Assert.True(scratch.IsValid);
            _ = await runs[1].PublishForAcceptanceAsync(second.Best.Id, DateTimeOffset.UnixEpoch, Token);
        }
        finally { foreach (var run in runs) await run.CancelAsync(); }
    }
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task BatchApprovalIsAllOrNothingAndFatalAcceptedRepliesAreCounted(bool stale)
    {
        await using var fixture = new Fixture();
        var quote = await fixture.Prepare();
        var runner = new VoiceLabTakeBatchRun([fixture.Run]);
        var batch = new VoiceLabTakeBatch([new(fixture.Input, quote)]);
        if (stale)
        {
            fixture.Clock.Advance(300);
            await Assert.ThrowsAsync<VoiceLabException>(() => runner.ApproveAsync(batch));
            Assert.False(fixture.Client.QuotesAreFresh(quote.Actions)); Assert.Empty(fixture.Remote.Seeds);
            await Assert.ThrowsAsync<VoiceLabException>(() => runner.ExecuteAsync(batch, 0, ct: Token));
            return;
        }
        await runner.ApproveAsync(batch);
        // The take's paid reply has no timing, so its word check is sent to recover it, and the rejected key is fatal there.
        fixture.Remote.MissingAlignment = true;
        fixture.Remote.QaStatus = 401;
        var result = await runner.ExecuteAsync(batch, 0, ct: Token);
        var progress = new VoiceLabTakeBatchProgress(batch); progress.Finish(0, result);
        Assert.Equal(VoiceLabTakeRunEnd.Fatal, result.End); Assert.Null(progress.Window);
        Assert.NotNull(result.Rows[0].Receipt); Assert.Single(progress.Sent); Assert.Equal(5, progress.Discarded.Count);
        var total = await fixture.Ledger.TotalAsync("elevenlabs", DateTimeOffset.UnixEpoch, Token);
        Assert.Equal(progress.SentEstimate.Usd, total!.Usd);
    }
    [Fact]
    public async Task EachDispatchNamesItsRequestForAnExactCapCheck()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var (runner, inputs) = fixture.Batch(2);
        var batch = await runner.PrepareAsync(inputs, ct: Token);
        await runner.ApproveAsync(batch);
        var progress = new VoiceLabTakeBatchProgress(batch);
        var requests = new List<Guid>();
        var spentAtDispatch = new List<decimal>();
        var approved = batch.Estimate.Usd!.Value;
        var dispatch = new VoiceLabRunDispatch(async (request, ct) =>
        {
            var spent = (await fixture.Ledger.TotalAsync("elevenlabs", DateTimeOffset.UnixEpoch, ct))?.Usd ?? 0;
            requests.Add(request); spentAtDispatch.Add(spent);
            // Progress advances between windows; the named request removes this window's already-ledgered prefix.
            Assert.Equal(approved - batch.EstimateOf(progress.Discarded).Usd!.Value,
                spent + progress.RemainingEstimateFrom(request)!.Usd!.Value);
        }, action => action());
        for (var window = 0; window < 2; window++)
        {
            var result = await runner.ExecuteAsync(batch, window, dispatch, ct: Token);
            Assert.Equal(VoiceLabTakeRunEnd.EarlyStop, result.End);
            progress.Finish(window, result);
        }
        var first = batch.Windows[0].Quote.Takes[0];
        var later = batch.Windows[1].Quote.Takes[0];
        // One prelaunch check followed by the real TTS and QA checks, all naming the request they authorize.
        Assert.Equal(new[] { first.Synthesis.Review.RequestId, first.Synthesis.Review.RequestId, first.Qa.Review.RequestId,
            later.Synthesis.Review.RequestId, later.Synthesis.Review.RequestId, later.Qa.Review.RequestId }, requests);
        Assert.True(spentAtDispatch[2] + batch.Estimate.Usd > approved, "The whole union would double-count the first TTS.");
        Assert.Equal(2, fixture.Remote.Seeds.Count); Assert.Equal(2, fixture.Remote.Qa);
        Assert.Equal(progress.SentEstimate.Usd, (await fixture.Ledger.TotalAsync("elevenlabs", DateTimeOffset.UnixEpoch, Token))!.Usd);
    }
    [Fact]
    public async Task BatchApprovalFailureRollsBackEveryPinIncludingAnAlreadyPinnedLaterWindow()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var (runner, inputs) = fixture.Batch(2);
        var batch = await runner.PrepareAsync(inputs, ct: Token);
        await runner.Runs[1].ApproveAsync(batch.Windows[1].Quote);
        await Assert.ThrowsAsync<VoiceLabException>(() => runner.ApproveAsync(batch));
        foreach (var run in runner.Runs) Assert.Null(run.PreparedSetId);
        // Check the later run first: a refusal on the first must not clean up a leaked later pin for us.
        for (var index = 1; index >= 0; index--)
            await Assert.ThrowsAsync<VoiceLabException>(() => runner.Runs[index].ExecuteAsync(batch.Windows[index].Quote, true, ct: Token));
        Assert.Empty(fixture.Remote.Seeds); Assert.Equal(0, fixture.Remote.Qa);
    }
    [Fact]
    public async Task BatchPreparationFailureRollsBackThePreparedPrefixAndLaterPin()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var (runner, inputs) = fixture.Batch(2);
        var batch = await runner.PrepareAsync(inputs, ct: Token);
        await runner.Runs[1].ApproveAsync(batch.Windows[1].Quote);
        await Assert.ThrowsAsync<VoiceLabException>(() => runner.PrepareAsync([inputs[0]], ct: Token));
        await Assert.ThrowsAsync<VoiceLabException>(() => runner.PrepareAsync([inputs[0], inputs[0]], ct: Token));
        Assert.Equal(batch.Windows[0].Quote.Id, runner.Runs[0].PreparedSetId);
        Assert.Equal(batch.Windows[1].Quote.Id, runner.Runs[1].PreparedSetId);
        await Assert.ThrowsAsync<VoiceLabException>(() => runner.PrepareAsync([inputs[0], inputs[1] with { ProviderConsent = false }], ct: Token));
        foreach (var run in runner.Runs) Assert.Null(run.PreparedSetId);
        for (var index = 1; index >= 0; index--)
            await Assert.ThrowsAsync<VoiceLabException>(() => runner.Runs[index].ExecuteAsync(batch.Windows[index].Quote, true, ct: Token));
        Assert.Empty(fixture.Remote.Seeds); Assert.Equal(0, fixture.Remote.Qa);
    }
    [Fact]
    public async Task DiscardingALaterWindowLeavesTheEarlierWindowApproved()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var (runner, inputs) = fixture.Batch(2);
        var batch = await runner.PrepareAsync(inputs, ct: Token);
        await runner.ApproveAsync(batch);
        await runner.DiscardAsync(1);
        fixture.Clock.Advance(301);
        await Assert.ThrowsAsync<VoiceLabException>(() => runner.Runs[1].ExecuteAsync(batch.Windows[1].Quote, true, ct: Token));
        var first = await runner.ExecuteAsync(batch, 0, ct: Token);
        Assert.Equal(VoiceLabTakeRunEnd.EarlyStop, first.End);
        Assert.Single(fixture.Remote.Seeds); Assert.Equal(1, fixture.Remote.Qa);
    }
    [Fact]
    public async Task AThrowingBatchLaunchDiscardsTheCurrentAndLaterPinnedWindows()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var (runner, inputs) = fixture.Batch(2);
        var batch = await runner.PrepareAsync(inputs, ct: Token);
        await runner.ApproveAsync(batch);
        var failure = new InvalidOperationException("Fixture launch refused.");
        var dispatch = new VoiceLabRunDispatch((_, _) => Task.CompletedTask, _ => throw failure);
        Assert.Same(failure, await Assert.ThrowsAsync<InvalidOperationException>(() => runner.ExecuteAsync(batch, 0, dispatch, ct: Token)));
        for (var index = 1; index >= 0; index--)
        {
            Assert.Null(runner.Runs[index].PreparedSetId);
            await Assert.ThrowsAsync<VoiceLabException>(() => runner.Runs[index].ExecuteAsync(batch.Windows[index].Quote, true, ct: Token));
        }
        Assert.Empty(fixture.Remote.Seeds); Assert.Equal(0, fixture.Remote.Qa);
    }
    [Fact]
    public async Task ARunApprovesOnlyItsOwnQuoteAndOnlyOnce()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var (runner, inputs) = fixture.Batch(2);
        var batch = await runner.PrepareAsync(inputs, ct: Token);
        var run = runner.Runs[0]; var quote = batch.Windows[0].Quote;
        await Assert.ThrowsAsync<VoiceLabException>(() => run.ApproveAsync(batch.Windows[1].Quote));
        await run.ApproveAsync(quote);
        await Assert.ThrowsAsync<VoiceLabException>(() => run.ApproveAsync(quote));
        await Assert.ThrowsAsync<VoiceLabException>(() => run.ExecuteAsync(quote, false, ct: Token));
        fixture.Clock.Advance(301);
        Assert.Equal(VoiceLabTakeRunEnd.EarlyStop, (await run.ExecuteAsync(quote, true, ct: Token)).End);
        await Assert.ThrowsAsync<VoiceLabException>(() => run.ApproveAsync(quote));
        await Assert.ThrowsAsync<VoiceLabException>(() => run.ExecuteAsync(quote, true, ct: Token));
        Assert.Single(fixture.Remote.Seeds); Assert.Equal(1, fixture.Remote.Qa);
    }
    [Fact]
    public async Task StopMidWindowRetainsPaidProgressAndAnEarlierPublishableTake()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var (runner, inputs) = fixture.Batch(3);
        var batch = await runner.PrepareAsync(inputs, ct: Token);
        await runner.ApproveAsync(batch);
        var progress = new VoiceLabTakeBatchProgress(batch);
        var first = await runner.ExecuteAsync(batch, 0, ct: Token);
        progress.Finish(0, first);
        var earlier = Assert.Single(first.Rows);
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var resume = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        runner.Runs[1].Suspension = async point =>
        {
            if (point == "synthesis") { entered.TrySetResult(); await resume.Task; }
        };
        var executing = runner.ExecuteAsync(batch, 1, ct: Token);
        try
        {
            await entered.Task.WaitAsync(Token);
            await runner.DiscardAsync(1);
        }
        finally { resume.TrySetResult(); }
        var stopped = await executing;
        Assert.Equal(VoiceLabTakeRunEnd.Cancelled, stopped.End);
        var interrupted = Assert.Single(stopped.Rows);
        Assert.True(interrupted.Stopped); Assert.False(interrupted.Selectable);
        Assert.Equal(new[] { batch.Windows[1].Quote.Takes[0].Synthesis.Review.RequestId }, interrupted.AcceptedRequestIds);
        progress.Finish(1, stopped);
        Assert.Null(progress.Window); Assert.Equal(3, progress.Sent.Count); Assert.Equal(15, progress.Discarded.Count);
        await Assert.ThrowsAsync<VoiceLabException>(() => runner.Runs[2].ExecuteAsync(batch.Windows[2].Quote, true, ct: Token));
        Assert.Equal(2, fixture.Remote.Seeds.Count); Assert.Equal(1, fixture.Remote.Qa);
        Assert.Equal(progress.SentEstimate.Usd, (await fixture.Ledger.TotalAsync("elevenlabs", DateTimeOffset.UnixEpoch, Token))!.Usd);
        Assert.True(runner.Runs[0].Scratch(earlier.Id)!.IsValid);
        _ = await runner.Runs[0].PublishForAcceptanceAsync(earlier.Id, DateTimeOffset.UnixEpoch, Token);
    }
    [Fact]
    public async Task UnreadableSpendAtTransportKeepsReviewAndExposesPreparationRetry()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var session = new VoiceLabGenerationSession(fixture.Run);
        await session.UpdateInputsAsync(fixture.Input, ct: Token); await session.ContinueAsync(Token);
        var previous = session.Rows;
        var scratch = fixture.Run.Scratch(previous[0].Id)!;
        await session.UpdateInputsAsync(fixture.Input, new(0.10m, 0), Token);
        fixture.Keys.Suspension = _ => { fixture.Keys.Suspension = null; File.WriteAllText(fixture.Ledger.FilePath, "not json"); return Task.CompletedTask; };
        await Assert.ThrowsAsync<VoiceLabException>(() => session.ContinueAsync(Token));
        Assert.Same(previous, session.Rows); Assert.True(scratch.IsValid);
        Assert.Single(fixture.Remote.Seeds);
        Assert.Null(session.PendingQuote); Assert.NotNull(session.PreparationFailure);
        File.Delete(fixture.Ledger.FilePath);
        await session.UpdateInputsAsync(fixture.Input, new(0.10m, 0), Token);
        Assert.NotNull(session.PendingQuote); Assert.NotNull(session.Cost); Assert.Null(session.PreparationFailure);
    }
    [Fact]
    public async Task CancellationDuringFirstTransportConfirmationWaitsAndKeepsPlayingReview()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var session = new VoiceLabGenerationSession(fixture.Run);
        await session.UpdateInputsAsync(fixture.Input, ct: Token); await session.ContinueAsync(Token);
        var previous = session.Rows;
        var scratch = fixture.Run.Scratch(previous[0].Id)!;
        var playing = true;
        using var consumer = scratch.AttachConsumer(() => { playing = false; return Task.CompletedTask; });
        session.SelectTake(previous[0].Id); session.AuditionTake(previous[0].Id);
        var confirm = typeof(VoiceLabGenerationSession).GetProperty("ConfirmCostAsync");
        var cancel = typeof(VoiceLabGenerationSession).GetMethod("CancelAsync", Type.EmptyTypes);
        Assert.NotNull(confirm); Assert.NotNull(cancel);
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var resume = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        confirm.SetValue(session, (Func<string, CancellationToken, Task<bool>>)((_, _) => { entered.SetResult(); return resume.Task; }));
        var quote = await session.UpdateInputsAsync(fixture.Input, new(0.10m, 0), Token);
        fixture.Keys.Suspension = async _ =>
        {
            fixture.Keys.Suspension = null;
            var total = await fixture.Ledger.TotalAsync("elevenlabs", DateTimeOffset.UnixEpoch, Token);
            await fixture.Ledger.RecordAsync(new("elevenlabs", "fixture", 1, "call", 0.10m - quote.Estimate.Usd!.Value / 2 - total!.Usd, null, "fixture"), DateTimeOffset.UnixEpoch, Token);
        };
        var execution = session.ContinueAsync(Token);
        await entered.Task.WaitAsync(Token);
        var cleanup = cancel.CreateDelegate<Func<Task>>(session)();
        Assert.False(cleanup.IsCompleted);
        resume.SetResult(true);
        var error = await Record.ExceptionAsync(async () => await execution);
        Assert.True(error is OperationCanceledException or VoiceLabException { Kind: VoiceLabErrorKind.Cancelled });
        await cleanup;
        Assert.Same(previous, session.Rows); Assert.True(scratch.IsValid); Assert.True(playing);
        Assert.Equal(previous[0].Id, session.SelectedTakeId); Assert.Equal(previous[0].Id, session.AuditionedTakeId);
        Assert.Single(fixture.Remote.Seeds);
        Assert.NotNull(session.PendingQuote); Assert.NotNull(session.Cost);
        Assert.Equal(VoiceLabGenerationAction.ConfirmationRequired, await session.ContinueAsync(Token));
    }
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task FirstTransportCapDecisionKeepsReviewedScratchUntilPaidStart(bool approve)
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var session = new VoiceLabGenerationSession(fixture.Run);
        await session.UpdateInputsAsync(fixture.Input, ct: Token);
        await session.ContinueAsync(Token);
        var previous = session.Rows;
        var prior = previous[0];
        session.SelectTake(prior.Id); session.AuditionTake(prior.Id);
        var scratch = fixture.Run.Scratch(prior.Id)!;
        var playing = true;
        using var consumer = scratch.AttachConsumer(() => { playing = false; return Task.CompletedTask; });
        var quote = await session.UpdateInputsAsync(fixture.Input, new(0.10m, 0), Token);
        fixture.Keys.Suspension = async _ =>
        {
            fixture.Keys.Suspension = null;
            var total = await fixture.Ledger.TotalAsync("elevenlabs", DateTimeOffset.UnixEpoch, Token);
            await fixture.Ledger.RecordAsync(new("elevenlabs", "fixture", 1, "call", 0.10m - quote.Estimate.Usd!.Value / 2 - total!.Usd, null, "fixture"), DateTimeOffset.UnixEpoch, Token);
        };
        var confirmations = 0;
        var confirm = typeof(VoiceLabGenerationSession).GetProperty("ConfirmCostAsync");
        Assert.NotNull(confirm);
        confirm.SetValue(session, (Func<string, CancellationToken, Task<bool>>)((_, _) =>
        {
            confirmations++;
            Assert.Same(previous, session.Rows);
            Assert.Equal(prior.Id, session.SelectedTakeId); Assert.Equal(prior.Id, session.AuditionedTakeId);
            Assert.True(scratch.IsValid); Assert.True(playing);
            Assert.Single(fixture.Remote.Seeds);
            return Task.FromResult(approve);
        }));
        var outcome = await session.ContinueAsync(Token);
        Assert.Equal(1, confirmations);
        if (approve)
        {
            Assert.Equal(VoiceLabGenerationAction.Completed, outcome);
            Assert.False(scratch.IsValid); Assert.False(playing);
            Assert.DoesNotContain(session.Rows, row => row.Id == prior.Id);
            Assert.Equal(2, fixture.Remote.Seeds.Count);
        }
        else
        {
            Assert.Equal(VoiceLabGenerationAction.ConfirmationRequired, outcome);
            Assert.Same(previous, session.Rows); Assert.True(scratch.IsValid); Assert.True(playing);
            Assert.Same(quote, session.PendingQuote); Assert.NotNull(session.Cost);
            Assert.Equal(VoiceLabGenerationAction.ConfirmationRequired, await session.ContinueAsync(Token));
            Assert.Single(fixture.Remote.Seeds);
            await fixture.Run.PublishForAcceptanceAsync(prior.Id, DateTimeOffset.UnixEpoch, Token);
        }
    }
    [Theory]
    [InlineData("approval")]
    [InlineData("launch")]
    [InlineData("authorization")]
    public async Task CancelledReplacementRequotesWithoutRetiringReviewedAudition(string point)
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var session = new VoiceLabGenerationSession(fixture.Run);
        await session.UpdateInputsAsync(fixture.Input, ct: Token);
        await session.ContinueAsync(Token);
        var previous = session.Rows;
        var prior = previous[0];
        session.SelectTake(prior.Id); session.AuditionTake(prior.Id);
        var scratch = fixture.Run.Scratch(prior.Id)!;
        var playing = true;
        using var consumer = scratch.AttachConsumer(() => { playing = false; return Task.CompletedTask; });
        var old = session.PendingQuote!;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var resume = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        fixture.Run.Suspension = async stage => { if (stage == point) { fixture.Run.Suspension = null; entered.SetResult(); await resume.Task; } };
        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(Token);
        var execution = session.ContinueAsync(cancellation.Token);
        await entered.Task.WaitAsync(Token);
        cancellation.Cancel(); resume.SetResult();
        _ = await Record.ExceptionAsync(async () => await execution);
        Assert.Same(previous, session.Rows);
        Assert.Equal(prior.Id, session.SelectedTakeId); Assert.Equal(prior.Id, session.AuditionedTakeId);
        Assert.True(scratch.IsValid); Assert.True(playing);
        Assert.NotNull(session.PendingQuote); Assert.NotEqual(old.Id, session.PendingQuote.Id);
        Assert.NotNull(session.Cost); Assert.False(session.IsPreparing);
        Assert.Single(fixture.Remote.Seeds);
        await fixture.Run.PublishForAcceptanceAsync(prior.Id, DateTimeOffset.UnixEpoch, Token);
    }
    [Fact]
    public async Task SessionCancelKeepsPlayingScratchUntilExplicitInvalidation()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var session = new VoiceLabGenerationSession(fixture.Run);
        await session.UpdateInputsAsync(fixture.Input, ct: Token); await session.ContinueAsync(Token);
        var prior = session.Rows[0];
        session.SelectTake(prior.Id); session.AuditionTake(prior.Id);
        var scratch = fixture.Run.Scratch(prior.Id)!;
        var playing = true;
        using var consumer = scratch.AttachConsumer(() => { playing = false; return Task.CompletedTask; });
        var cancel = typeof(VoiceLabGenerationSession).GetMethod("CancelAsync", Type.EmptyTypes);
        var invalidate = typeof(VoiceLabGenerationSession).GetMethod("InvalidateAsync", Type.EmptyTypes);
        Assert.NotNull(cancel); Assert.NotNull(invalidate);
        await cancel.CreateDelegate<Func<Task>>(session)();
        Assert.True(scratch.IsValid); Assert.True(playing);
        Assert.Equal(prior.Id, session.SelectedTakeId); Assert.Equal(prior.Id, session.AuditionedTakeId);
        Assert.NotNull(session.PendingQuote); Assert.NotNull(session.Cost);
        await invalidate.CreateDelegate<Func<Task>>(session)();
        Assert.False(scratch.IsValid); Assert.False(playing); Assert.Empty(session.Rows);
    }
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task CancellationRacingFirstTransportPreservesOnlyUnlaunchedTakes(bool afterTransport)
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var session = new VoiceLabGenerationSession(fixture.Run);
        await session.UpdateInputsAsync(fixture.Input, ct: Token); await session.ContinueAsync(Token);
        var previous = session.Rows;
        var scratch = fixture.Run.Scratch(previous[0].Id)!;
        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(Token);
        var reviewPresentAtTransport = false;
        if (afterTransport) fixture.Remote.OnTts = () => { reviewPresentAtTransport = scratch.IsValid; cancellation.Cancel(); };
        else fixture.Keys.Suspension = _ => { fixture.Keys.Suspension = null; cancellation.Cancel(); return Task.CompletedTask; };
        _ = await Record.ExceptionAsync(async () => await session.ContinueAsync(cancellation.Token));
        Assert.Equal(afterTransport ? 2 : 1, fixture.Remote.Seeds.Count);
        Assert.Equal(!afterTransport, scratch.IsValid);
        if (afterTransport) Assert.True(reviewPresentAtTransport);
        if (!afterTransport) Assert.Same(previous, session.Rows);
        Assert.NotNull(session.PendingQuote); Assert.NotNull(session.Cost);
    }
    [Fact]
    public async Task ExpiredQuoteAtFirstTransportKeepsPriorAuditionAndAutomaticallyRequotes()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var session = new VoiceLabGenerationSession(fixture.Run);
        await session.UpdateInputsAsync(fixture.Input, ct: Token); await session.ContinueAsync(Token);
        var previous = session.Rows;
        var scratch = fixture.Run.Scratch(previous[0].Id)!;
        var old = session.PendingQuote!;
        fixture.Keys.Suspension = _ => { fixture.Keys.Suspension = null; fixture.Clock.Advance(300); return Task.CompletedTask; };
        await Assert.ThrowsAsync<VoiceLabException>(() => session.ContinueAsync(Token));
        Assert.True(scratch.IsValid); Assert.Same(previous, session.Rows);
        Assert.NotNull(session.PendingQuote); Assert.NotEqual(old.Id, session.PendingQuote.Id);
        Assert.Single(fixture.Remote.Seeds);
    }
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task TransportRechecksTheRealLedgerForTtsAndScribe(bool atScribe)
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var session = new VoiceLabGenerationSession(fixture.Run);
        var quote = await session.UpdateInputsAsync(fixture.Input, new(0.10m, 0), Token);
        var additional = 0.10m - quote.Estimate.Usd!.Value / 2;
        async Task CrossCap() => await fixture.Ledger.RecordAsync(new("elevenlabs", "fixture", 1, "call", additional, null, "fixture"), DateTimeOffset.UnixEpoch, Token);
        if (atScribe) fixture.Run.Suspension = async stage => { if (stage == "qaAuthorization") { fixture.Run.Suspension = null; await CrossCap(); } };
        else fixture.Keys.Suspension = async _ => { fixture.Keys.Suspension = null; await CrossCap(); };
        if (atScribe)
            await Assert.ThrowsAsync<VoiceLabConfirmationRequiredException>(() => session.ContinueAsync(Token));
        else
            Assert.Equal(VoiceLabGenerationAction.ConfirmationRequired, await session.ContinueAsync(Token));
        Assert.Equal(atScribe ? 1 : 0, fixture.Remote.Seeds.Count);
        Assert.Empty(fixture.Remote.QaWavs);
    }
    [Fact]
    public async Task SuspendedConfirmationRechecksCurrentCapAndRepeatsOnlyChangedCopy()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var session = new VoiceLabGenerationSession(fixture.Run);
        decimal? limit = 0.10m;
        var read = typeof(VoiceLabGenerationSession).GetProperty("ReadMonthlyCapAsync");
        var confirm = typeof(VoiceLabGenerationSession).GetProperty("ConfirmCostAsync");
        Assert.NotNull(read); Assert.NotNull(confirm);
        read.SetValue(session, (Func<CancellationToken, Task<decimal?>>)(_ => Task.FromResult(limit)));
        var copies = new List<string>();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var resume = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        confirm.SetValue(session, (Func<string, CancellationToken, Task<bool>>)(async (copy, token) =>
        {
            copies.Add(copy);
            if (copies.Count == 1) { entered.SetResult(); return await resume.Task.WaitAsync(token); }
            return false;
        }));
        var quote = await session.UpdateInputsAsync(fixture.Input, new(0.10m, 0), Token);
        var amount = 0.10m - quote.Estimate.Usd!.Value / 2;
        fixture.Keys.Suspension = async _ => { fixture.Keys.Suspension = null; await fixture.Ledger.RecordAsync(new("elevenlabs", "fixture", 1, "call", amount, null, "fixture"), DateTimeOffset.UnixEpoch, Token); };
        var execution = session.ContinueAsync(Token);
        await entered.Task.WaitAsync(Token);
        limit = 0.10m - quote.Estimate.Usd.Value / 4;
        resume.SetResult(true);
        Assert.Equal(VoiceLabGenerationAction.ConfirmationRequired, await execution);
        Assert.Equal(2, copies.Count);
        Assert.NotEqual(copies[0], copies[1]);
        Assert.Empty(fixture.Remote.Seeds); Assert.Empty(fixture.Remote.QaWavs);
        Assert.Same(quote, session.PendingQuote);
    }
    private static CancellationToken Token => TestContext.Current.CancellationToken;
    private sealed class Clock : TimeProvider
    {
        internal long Elapsed;
        public override long TimestampFrequency => TimeSpan.TicksPerSecond;
        public override long GetTimestamp() => Elapsed;
        public override DateTimeOffset GetUtcNow() => DateTimeOffset.UnixEpoch;
        internal void Advance(double seconds) => Elapsed += TimeSpan.FromSeconds(seconds).Ticks;
    }
    private sealed class Keys : IKeyProvider
    {
        internal Func<CancellationToken, Task>? Suspension;
        public async Task<string?> GetKeyAsync(string account, CancellationToken ct)
        {
            if (Suspension is { } pause) await pause(ct);
            return "synthetic-take-key";
        }
    }
    private sealed class Remote : HttpMessageHandler
    {
        internal readonly List<uint> Seeds = [];
        internal readonly List<byte[]> QaWavs = [];
        internal int Qa;
        internal int FirstStatus = 200;
        /// <summary>The synthesis (1-based) that answers <see cref="FirstStatus"/>.</summary>
        internal int StatusAtSeed = 1;
        internal int QaStatus = 200;
        internal bool MalformedQa;
        /// <summary>What every word check hears instead of the typed text; empty means no words.</summary>
        internal string? Heard;
        internal int Mismatches;
        internal double Duration = 4.11;
        internal bool MissingAlignment;
        internal JsonNode? SynthesisResponse;
        internal string SynthesisText = "Hello";
        internal Action? OnTts;
        private static HttpResponseMessage Json(object value, int status = 200) => new((HttpStatusCode)status) { Content = new StringContent(JsonSerializer.Serialize(value), Encoding.UTF8, "application/json") };
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            var path = request.RequestUri!.AbsolutePath;
            if (path == "/v1/models") return Json(new[] { "eleven_v3", "eleven_v4" }.Select(model => new { model_id = model, name = "Fixture", can_do_text_to_speech = true,
                can_do_voice_conversion = false, languages = new[] { new { language_id = "en" } }, model_rates = new { character_cost_multiplier = 1 } }));
            if (path == "/v2/voices") return Json(new { voices = new[] { new { voice_id = "fixtureOwnVoice", name = "Fixture", category = "cloned", is_owner = true } }, has_more = false });
            var bytes = await request.Content!.ReadAsByteArrayAsync(ct);
            if (path.StartsWith("/v1/text-to-speech/", StringComparison.Ordinal) || path == "/v1/text-to-dialogue/with-timestamps")
            {
                var body = JsonNode.Parse(bytes)!;
                var dialogue = body["model_id"]!.GetValue<string>() == "eleven_v4";
                Assert.Equal(dialogue ? "/v1/text-to-dialogue/with-timestamps" : "/v1/text-to-speech/fixtureOwnVoice/with-timestamps", path);
                if (dialogue)
                {
                    Assert.Equal(SynthesisText, body["inputs"]![0]!["text"]!.GetValue<string>());
                    Assert.Equal("fixtureOwnVoice", body["inputs"]![0]!["voice_id"]!.GetValue<string>());
                    Assert.Null(body["future_text"]);
                }
                Seeds.Add(body["seed"]!.GetValue<uint>());
                OnTts?.Invoke();
                Assert.Null(body["previous_text"]);
                Assert.Null(body["next_text"]);
                if (Seeds.Count == StatusAtSeed && FirstStatus != 200) return Json(new { }, FirstStatus);
                if (SynthesisResponse is { } response)
                {
                    var reply = Json(response);
                    reply.Headers.Add("request-id", "paid-speech-request");
                    return reply;
                }
                var pcm = new byte[(int)(Duration * 24000) * 2];
                for (var index = 0; index < pcm.Length / 2; index++) BinaryPrimitives.WriteInt16LittleEndian(pcm.AsSpan(index * 2), (short)Math.Round(Math.Sin(2 * Math.PI * 100 * index / 24000) * 3200));
                var characters = "Hello".Select(character => character.ToString()).ToArray();
                return Json(new { audio_base64 = Convert.ToBase64String(pcm), alignment = MissingAlignment ? null : new
                {
                    characters, character_start_times_seconds = Enumerable.Range(0, 5).Select(index => 0.1 + index * (Duration - 0.2) / 5).ToArray(),
                    character_end_times_seconds = Enumerable.Range(0, 5).Select(index => 0.1 + (index + 1) * (Duration - 0.2) / 5).ToArray()
                }, voice_segments = new[] { new { voice_id = "fixtureOwnVoice", dialogue_input_index = 0,
                    character_start_index = 0, character_end_index = 5, start_time_seconds = 0, end_time_seconds = Duration } } });
            }
            Assert.Equal("/v1/speech-to-text", path);
            Qa++;
            var text = Encoding.Latin1.GetString(bytes);
            foreach (var field in new[] { ("model_id", "scribe_v3"), ("language_code", "en"), ("diarize", "false"), ("tag_audio_events", "false"), ("timestamps_granularity", "word") })
                Assert.Contains("name=\"" + field.Item1 + "\"\r\n\r\n" + field.Item2 + "\r\n", text);
            var offset = bytes.AsSpan().IndexOf("RIFF"u8);
            Assert.True(offset >= 0);
            var size = BinaryPrimitives.ReadInt32LittleEndian(bytes.AsSpan(offset + 4)) + 8;
            QaWavs.Add(bytes.AsSpan(offset, size).ToArray());
            if (QaStatus != 200) return Json(new { }, QaStatus);
            if (MalformedQa) return Json(new { words = "invalid" });
            // Words lie inside the audio sent: the QA mix (0.6 s in), or a take's own PCM when its timing is recovered.
            var seconds = (size - 44) / 2.0 / BinaryPrimitives.ReadInt32LittleEndian(bytes.AsSpan(offset + 24));
            var fits = 0.65 + Duration - 0.3 <= seconds;
            var heard = Heard ?? (Qa <= Mismatches ? "different" : "Hello");
            return Json(new { language_code = "eng", words = heard.Length == 0 ? [] : new[] { new { type = "word", text = heard,
                start = fits ? 0.65 : seconds > 0.3 ? 0.1 : seconds * 0.1, end = fits ? Duration + 0.35 : seconds > 0.3 ? seconds - 0.1 : seconds * 0.9 } } });
        }
    }
    /// <summary>The free screen at Get Price (ADR-R41; Mac <c>screenGuard</c>): one call over every phrase's guard speech, the same speech the
    /// run's own guard reads at dispatch; phrases of different voices or videos, or a run without a screen, are unchecked.</summary>
    [Fact]
    public async Task TheScreenJudgesEveryPhraseOnTheGuardsOwnSpeech()
    {
        List<(string Key, string Record, IReadOnlyList<float[]> Speech)> calls = [];
        await using var fixture = new Fixture(screen: (key, record, speech, _) =>
        {
            calls.Add((key, record, speech));
            return Task.FromResult<IReadOnlyList<VoiceGuardVerdict>>([VoiceGuardVerdict.Blocked(VoiceConsentError.VoiceOwnerMismatch), VoiceGuardVerdict.Unchecked]);
        });
        var verdicts = await fixture.Run.ScreenGuardAsync([fixture.Input, fixture.Input], TestContext.Current.CancellationToken);
        Assert.Equal(VoiceConsentError.VoiceOwnerMismatch, verdicts[0].Blocker);
        var call = Assert.Single(calls);
        Assert.Equal(("synthetic-source", fixture.Record.RecordId), (call.Key, call.Record));
        Assert.Equal(2, call.Speech.Count);
        Assert.Equal(VoiceLabTakeRun.GuardSpeech(fixture.Input), call.Speech[0]);
        var mixed = await fixture.Run.ScreenGuardAsync([fixture.Input, fixture.Input with { ContentKey = "another-video" }], TestContext.Current.CancellationToken);
        Assert.All(mixed, verdict => Assert.Same(VoiceGuardVerdict.Unchecked, verdict));
        Assert.Single(calls);
        await using var plain = new Fixture();
        Assert.All(await plain.Run.ScreenGuardAsync([plain.Input], TestContext.Current.CancellationToken), verdict => Assert.Same(VoiceGuardVerdict.Unchecked, verdict));
        // Nothing was quoted or sent.
        Assert.Empty(fixture.Speech);
    }

    /// <summary>"Did matching help" (voice-lab.md §6.13; Mac <c>VoicePerVideoMatch</c>): the take's own speech against the guard's speech
    /// beside the patch, both at 16 kHz, with the speaker model on this PC; no speaker check (the closed parity gate) or no take speech
    /// gives no score. A scripted embedder; nothing is sent.</summary>
    [Fact]
    public async Task TheTakeMatchScoresTheTakeAgainstTheSpeechBesideThePatch()
    {
        await using var fixture = new Fixture();
        List<int> lengths = [];
        var probe = new VoiceSpeakerProbe("fixture-calibrated", 0.45, "en", (pcm, _) =>
        {
            lengths.Add(pcm.Length);
            return Task.FromResult(pcm.Max() > 0.3f ? new[] { 0.6f, 0.8f } : [1f, 0f]);
        }, (pcm, _) => throw new InvalidOperationException("whole embeddings only"));
        VoiceLabTakeAudio Take(float[] trimmed) => new(48000, trimmed, trimmed, 0, trimmed.Length, [], 0, null, null!);
        var take = Take(Enumerable.Repeat(0.5f, 48000).ToArray());
        var score = await VoicePerVideoMatch.ScoreAsync(take, fixture.Input, probe, TestContext.Current.CancellationToken);
        Assert.Equal(0.6, score!.Value, 6);
        Assert.Equal([16000, VoiceLabTakeRun.GuardSpeech(fixture.Input).Length], lengths);
        Assert.Null(await VoicePerVideoMatch.ScoreAsync(take, fixture.Input, null, TestContext.Current.CancellationToken));
        Assert.Null(await VoicePerVideoMatch.ScoreAsync(Take([]), fixture.Input, probe, TestContext.Current.CancellationToken));
        Assert.Equal(2, lengths.Count);
        Assert.Empty(fixture.Speech);
    }

    private sealed class Fixture : IAsyncDisposable
    {
        internal readonly string Root = Path.Combine(Path.GetTempPath(), "voxclip-takes-" + Guid.NewGuid().ToString("N"));
        internal readonly Remote Remote = new();
        internal readonly Keys Keys = new();
        internal readonly Clock Clock = new();
        internal readonly VoiceLabDispatchGate Gate = new();
        internal readonly VoiceConsentStore Store;
        internal readonly ElevenLabsVoiceLab Client;
        internal readonly VoiceLabSpendLedger Ledger;
        internal readonly VoiceLabTakeRun Run;
        internal readonly VoiceLabTakeRunChecks Checks;
        internal readonly VoiceLabTakeInput Input;
        internal readonly float[] Samples;
        internal readonly VoiceConsentRecord Record;
        /// <summary>The source speech each authorization was asked about.</summary>
        internal readonly List<float[]> Speech = [];
        /// <summary>The voiced lengths each speaker embedding measured: a long take's own, or a pooled group's.</summary>
        internal readonly List<int> Embedded = [];
        internal bool SpeakerFailure;
        /// <summary>The generated voiced speech each take yields (16 kHz frames); under 48,000 the take waits for its run's pool.</summary>
        internal int VoicedFrames = 48000;
        internal bool Current = true;
        internal Fixture(Func<VoiceLabTakeInput, VoiceLabTakeInput>? input = null,
            Func<string, string, IReadOnlyList<float[]>, CancellationToken, Task<IReadOnlyList<VoiceGuardVerdict>>>? screen = null)
        {
            Directory.CreateDirectory(Root);
            var locations = new DataLocations(Root, Path.Combine(Root, "settings.json"), Path.Combine(Root, "Models"), Path.Combine(Root, "Cache"),
                Path.Combine(Root, "Autosave"), Path.Combine(Root, "Secrets"), Path.Combine(Root, "Logs"));
            Store = new(locations);
            var wav = VoiceTrainingAudio.Wav(Enumerable.Range(0, 48000 * 6).Select(index => (float)(0.1 * Math.Sin(2 * Math.PI * 100 * index / 48000))).ToArray());
            Record = JsonSerializer.Deserialize(FixtureLoader.ReadText("fixtures/voice-lab/consent-record.json"), VoiceConsentJson.Default.VoiceConsentRecord)!;
            Record = Record with { RecordId = Guid.NewGuid().ToString("D"), Speaker = Record.Speaker with { Embedding = VoiceConsentRecord.EncodeEmbedding([1f, 0f]), Threshold = 0.45 },
                Statement = Record.Statement! with { AudioSha256 = VoiceConsentStore.Hash(wav) } };
            Store.SaveStatement(wav, Record.RecordId); Store.Save(Record);
            Ledger = new(locations);
            Client = ElevenLabsVoiceLab.ForTesting(Keys, Remote, ElevenLabsRegion.Default, clock: Clock, spend: Ledger);
            var checks = Checks = new VoiceLabTakeRunChecks(_ => { }, (record, speech, quote, binding, model, ct) =>
            {
                ct.ThrowIfCancellationRequested(); Store.ValidateUse(record);
                lock (Speech) Speech.Add(speech);
                return Task.FromResult(new OwnVoicePolicy(record.RecordId, record.VoiceId, true, true, true, true, true)
                {
                    DispatchPermit = new(Store, record.RecordId, quote.Review.RequestId, () => Store.ValidateUse(record), binding),
                    ValidateDispatch = _ => Task.CompletedTask, ModelRevision = model
                });
            }, (samples, rate, ct) =>
            {
                ct.ThrowIfCancellationRequested();
                return Task.FromResult(new float[Math.Min(VoicedFrames, (int)((long)samples.Length * 16000 / rate))]);
            }, (voiced, ct) =>
            {
                ct.ThrowIfCancellationRequested();
                if (voiced.Length < SpeakerAudio.WindowSize) throw new VoiceInsufficientGeneratedSpeechException();
                lock (Embedded) Embedded.Add(voiced.Length);
                return Task.FromResult(SpeakerFailure ? new float[] { 0, 1 } : [1f, 0f]);
            }, screen);
            Run = new(Client, Store, new(Guid.NewGuid().ToString("D"), Path.Combine(Root, "Paid"), Path.Combine(Root, "scratch")), Gate,
                _ => Task.FromResult(Current), checks);
            var source = Samples = Enumerable.Range(0, 24000 * 8).Select(index =>
            {
                var seconds = index / 24000.0;
                return seconds is >= 1.9 and < 2.1 or >= 5.9 and < 6.1 or >= 6.5 and < 7.1 ? 0.001f : (float)(0.1 * Math.Sin(2 * Math.PI * 100 * seconds));
            }).ToArray();
            TimedWord Word(string id, double start, double end) => new(id, id, WordKind.Word, start, end, null, null, 1, "one", TimingSource.Native);
            var window = new VoiceLabWindow("old", "old", [], [], 2, 6, 48000, 144000, new(VoiceLabSeamKind.Hard, 2, 48000, 288), new(VoiceLabSeamKind.Hard, 6, 144000, 288));
            Input = new("Hello", "eleven_v3", Record.RecordId, "en", uint.MaxValue, "synthetic-source", source, 24000,
                [Word("before", 0, 1.9), Word("old", 2.1, 5.9), Word("after", 6.1, 6.5), Word("last", 7.1, 7.9)], new HashSet<string>(), window, null, null, false, true, HardJoinSmoothing: false);
            if (input is not null) Input = input(Input);
        }
        private readonly List<VoiceLabTakeRun> batchRuns = [];
        internal (VoiceLabTakeBatchRun Runner, VoiceLabTakeInput[] Inputs) Batch(int count)
        {
            var runs = Enumerable.Range(0, count).Select(index => new VoiceLabTakeRun(Client, Store,
                new(Guid.NewGuid().ToString("D"), Path.Combine(Root, "Paid"), Path.Combine(Root, "batch" + index)),
                new VoiceLabDispatchGate(), _ => Task.FromResult(Current), Checks)).ToArray();
            var samples = Enumerable.Range(0, count).SelectMany(_ => Samples).ToArray();
            var items = Enumerable.Range(0, count).SelectMany(index => Input.Items.Select(item => item with
                { Id = item.Id + index, Start = item.Start + index * 8, End = item.End + index * 8 })).ToArray();
            var inputs = Enumerable.Range(0, count).Select(index =>
            {
                var old = Input.Window; long offset = index * 8 * 24000;
                var window = old with { FirstWordId = "old" + index, LastWordId = "old" + index,
                    Start = old.Start + index * 8, End = old.End + index * 8, StartSample = old.StartSample + offset, EndSample = old.EndSample + offset,
                    LeftSeam = old.LeftSeam with { Time = old.LeftSeam.Time + index * 8, Sample = old.LeftSeam.Sample + offset },
                    RightSeam = old.RightSeam with { Time = old.RightSeam.Time + index * 8, Sample = old.RightSeam.Sample + offset } };
                return new VoiceLabTakeInput("Hello", Input.ModelId, Input.RecordId, "en", 7, Input.ContentKey,
                    samples, 24000, items, new HashSet<string>(), window, null, null, false, true, HardJoinSmoothing: Input.HardJoinSmoothing);
            }).ToArray();
            batchRuns.AddRange(runs);
            return (new(runs), inputs);
        }
        internal async Task<VoiceLabTakeRunQuote> Prepare()
        {
            await Client.DiscoverModelsAsync(Token); await Client.DiscoverVoicesAsync(Token);
            return await Run.PrepareAsync(Input, Token);
        }
        public async ValueTask DisposeAsync() { foreach (var run in batchRuns) await run.CancelAsync(); await Run.CancelAsync(); Client.Dispose(); Remote.Dispose(); Directory.Delete(Root, true); }
    }
    [Fact]
    public async Task OneApprovalStopsAtFirstPassingExactFitAndLedgersOnlySentQuotes()
    {
        await using var fixture = new Fixture();
        var quote = await fixture.Prepare();
        var result = await fixture.Run.ExecuteAsync(quote, true, ct: Token);
        Assert.Equal(VoiceLabTakeRunEnd.EarlyStop, result.End);
        var row = Assert.Single(result.Rows);
        Assert.True(row.Selectable, row.Failure?.ToString());
        Assert.True(row.Fits);
        Assert.Equal(new uint[] { uint.MaxValue }, fixture.Remote.Seeds);
        Assert.Equal(1, fixture.Remote.Qa);
        Assert.Equal(96000, row.Audio!.Trimmed.Length);
        Assert.Equal(96000, row.Audio.Fit.Plan.OutputFrames);
        var total = await fixture.Ledger.TotalAsync("elevenlabs", DateTimeOffset.UnixEpoch, Token);
        Assert.Equal(quote.Takes[0].Synthesis.Estimate.Usd + quote.Takes[0].Qa.Estimate.Usd, total!.Usd);
        Assert.False(fixture.Client.QuotesAreFresh(quote.Actions));
        await Assert.ThrowsAsync<VoiceLabException>(() => fixture.Run.ExecuteAsync(quote, true, ct: Token));
        var paid = fixture.Run.PaidAsset(row.Id)!;
        var scratch = fixture.Run.Scratch(row.Id)!;
        await fixture.Run.RejectAsync(row.Id);
        Assert.False(scratch.IsValid);
        Assert.NotNull(paid);
        Assert.NotEmpty(Directory.GetFiles(Path.Combine(fixture.Root, "Paid"), "*.wav", SearchOption.AllDirectories));
    }
    [Theory]
    [InlineData("clock")]
    [InlineData("inputs")]
    [InlineData("model")]
    [InlineData("speaker")]
    [InlineData("consent")]
    [InlineData("record")]
    [InlineData("validation")]
    [InlineData("approval")]
    [InlineData("launch")]
    [InlineData("authorization")]
    public async Task CancelAtEverySuspensionNeverStartsAnUnsentRequest(string point)
    {
        await using var fixture = new Fixture();
        var quote = await fixture.Prepare();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var resume = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        fixture.Run.Suspension = async name => { if (name == point) { entered.TrySetResult(); await resume.Task; } };
        var sending = fixture.Run.ExecuteAsync(quote, true, ct: Token);
        await entered.Task.WaitAsync(Token);
        await fixture.Run.CancelAsync();
        resume.SetResult();
        _ = await Record.ExceptionAsync(async () => await sending);
        Assert.Empty(fixture.Remote.Seeds);
        Assert.Equal(0, fixture.Remote.Qa);
        Assert.False(fixture.Client.QuotesAreFresh(quote.Actions));
    }
    [Theory]
    [InlineData("clock")]
    [InlineData("approval")]
    public async Task ConcurrentExecutionCannotDiscardOwnerQuotes(string point)
    {
        await using var fixture = new Fixture();
        var quote = await fixture.Prepare();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var resume = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var visited = 0;
        fixture.Run.Suspension = async name => { if (name == point && Interlocked.Increment(ref visited) == 1) { entered.SetResult(); await resume.Task; } };
        var first = fixture.Run.ExecuteAsync(quote, true, ct: Token);
        await entered.Task.WaitAsync(Token);
        await Assert.ThrowsAsync<VoiceLabException>(() => fixture.Run.ExecuteAsync(quote, true, ct: Token));
        Assert.True(fixture.Client.QuotesAreFresh(quote.Actions));
        resume.SetResult();
        Assert.Equal(VoiceLabTakeRunEnd.EarlyStop, (await first).End);
    }
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task InputRevisionAndWithdrawalWinAtActualTransportBoundary(bool withdraw)
    {
        await using var fixture = new Fixture();
        var quote = await fixture.Prepare();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var resume = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        fixture.Keys.Suspension = async _ => { entered.TrySetResult(); await resume.Task; };
        var sending = fixture.Run.ExecuteAsync(quote, true, ct: Token);
        await entered.Task.WaitAsync(Token);
        if (withdraw) fixture.Store.BeginDeletion(fixture.Record.RecordId, ElevenLabsRegion.Default, DateTimeOffset.UtcNow);
        else fixture.Gate.Invalidate();
        resume.SetResult();
        var result = await sending;
        Assert.Empty(fixture.Remote.Seeds);
        Assert.NotEqual(VoiceLabTakeRunEnd.EarlyStop, result.End);
        Assert.Empty((await fixture.Ledger.ReadAsync(Token))!.Months);
    }
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task CompletedPaidResponseSurvivesInterruptionBeforeQa(bool invalidated)
    {
        await using var fixture = new Fixture();
        fixture.Run.Suspension = name => name == "synthesis" ? (invalidated ? fixture.Run.InvalidateAsync() : fixture.Run.CancelAsync()) : Task.CompletedTask;
        var quote = await fixture.Prepare();
        var result = await fixture.Run.ExecuteAsync(quote, true, ct: Token);
        Assert.Equal(invalidated ? VoiceLabTakeRunEnd.Invalidated : VoiceLabTakeRunEnd.Cancelled, result.End);
        var interrupted = Assert.Single(result.Rows);
        Assert.True(interrupted.Stopped); Assert.False(interrupted.Selectable);
        Assert.Contains(quote.Takes[0].Synthesis.Review.RequestId, interrupted.AcceptedRequestIds);
        Assert.Single(fixture.Remote.Seeds);
        Assert.Equal(0, fixture.Remote.Qa);
        Assert.Single(Directory.GetFiles(Path.Combine(fixture.Root, "Paid"), "*.wav", SearchOption.AllDirectories));
    }
    [Fact]
    public async Task WithdrawalAfterScratchPreventsScribeDispatch()
    {
        await using var fixture = new Fixture();
        fixture.Run.Suspension = name =>
        {
            if (name == "qaAuthorization") fixture.Store.BeginDeletion(fixture.Record.RecordId, ElevenLabsRegion.Default, DateTimeOffset.UtcNow);
            return Task.CompletedTask;
        };
        var result = await fixture.Run.ExecuteAsync(await fixture.Prepare(), true, ct: Token);
        Assert.Single(fixture.Remote.Seeds);
        Assert.Equal(0, fixture.Remote.Qa);
        Assert.False(Assert.Single(result.Rows).Selectable);
    }
    [Fact]
    public async Task ModelDiscoveryChangeWinsWhileTransportIsSuspended()
    {
        await using var fixture = new Fixture();
        var quote = await fixture.Prepare();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var resume = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        fixture.Keys.Suspension = async _ => { entered.TrySetResult(); await resume.Task; };
        var sending = fixture.Run.ExecuteAsync(quote, true, ct: Token);
        await entered.Task.WaitAsync(Token);
        fixture.Keys.Suspension = null;
        await fixture.Client.DiscoverModelsAsync(Token);
        resume.SetResult();
        Assert.Equal(VoiceLabTakeRunEnd.Invalidated, (await sending).End);
        Assert.Empty(fixture.Remote.Seeds);
    }
    [Fact]
    public async Task PreparedInputOwnsItsAudioSnapshot()
    {
        await using var fixture = new Fixture();
        var quote = await fixture.Prepare();
        // The input copied the samples it was built from, so changing them cannot reach the prepared run.
        Array.Fill(fixture.Samples, float.NaN);
        Assert.Equal(VoiceLabTakeRunEnd.EarlyStop, (await fixture.Run.ExecuteAsync(quote, true, ct: Token)).End);
    }
    /// <summary>A take run on a track past the old 30,000,000-frame cap (11 min 20 s at 44.1 kHz) from the regions
    /// VoiceLabSourceAudio.RewriteSourceAsync decodes stages, uploads for QA and ranks exactly what the same run does from the
    /// whole decoded track: the same level, room tone, speaker-check span and 24 kHz frames around the window.</summary>
    [Fact]
    public async Task TakesFromALongSourcesRegionsEqualTakesFromTheWholeSource()
    {
        const int rate = 44_100;
        const long frames = 30_000_001;
        // A 100 Hz tone with quiet gaps: the room-tone pause at 100.0–100.6 s and the window's seams at 402 s and 406 s, as in the
        // fixture's 8 s source.
        static short Pcm(long frame)
        {
            var seconds = frame / (double)rate;
            return seconds is >= 100 and < 100.6 or >= 401.9 and < 402.1 or >= 405.9 and < 406.1 ? (short)33
                : (short)Math.Round(3_277 * Math.Sin(2 * Math.PI * 100 * seconds), MidpointRounding.AwayFromZero);
        }
        static TimedWord Word(string id, double start, double end) => new(id, id, WordKind.Word, start, end, null, null, 1, "one", TimingSource.Native);
        TimedWord[] items = [Word("intro", 0, 100), Word("before", 100.6, 401.9), Word("old", 402.1, 405.9), Word("after", 406.1, 680)];
        const long first = 402L * rate, last = 406L * rate;
        var window = new VoiceLabWindow("old", "old", [], [], 402, 406, first, last,
            new(VoiceLabSeamKind.Hard, 402, first, 529), new(VoiceLabSeamKind.Hard, 406, last, 529));
        var spans = new List<(long Start, long End)>();
        var read = await VoiceLabSourceAudio.RewriteSourceAsync("long-source", frames, rate, window, null, null, items,
            SourceConversion.Fake(frames, Pcm, spans), Token);
        // Three envelope chunks, then two regions: the room-tone run at 100 s, joined with the guard's last 2 s of "intro" (98–100 s,
        // ADR-R40), and 16 s around the window.
        Assert.Equal(5, spans.Count);
        Assert.Equal(new long[] { 4_321_800, 396L * rate }, read.Excerpt.Regions.Select(region => region.Start));
        Assert.Equal(new long[] { 4_476_150, 412L * rate }, read.Excerpt.Regions.Select(region => region.End));
        var whole = new float[frames];
        for (var frame = 0; frame < whole.Length; frame++) whole[frame] = Pcm(frame) / 32768f;
        VoiceLabTakeInput Bind(VoiceLabTakeInput input, VoiceLabSourceExcerpt source, AudioEnvelope envelope) =>
            input with { Source = source, SourceEnvelope = envelope, SourceSampleRate = rate, Items = items, Window = window };
        await using var wholeRun = new Fixture(input => Bind(input, VoiceLabSourceExcerpt.Whole(whole), VoiceLabTakeProcessing.Envelope(whole, rate)));
        await using var regionRun = new Fixture(input => Bind(input, read.Excerpt, read.Envelope));
        Assert.Equal(VoiceLabTakeProcessing.Preflight(wholeRun.Input), VoiceLabTakeProcessing.Preflight(regionRun.Input));
        var expected = await wholeRun.Run.ExecuteAsync(await wholeRun.Prepare(), true, ct: Token);
        var actual = await regionRun.Run.ExecuteAsync(await regionRun.Prepare(), true, ct: Token);
        Assert.Equal(expected.End, actual.End);
        Assert.Equal(expected.Rows.Count, actual.Rows.Count);
        Assert.Contains(actual.Rows, row => row.Audio is { RoomTone: not null } && row.Qa is not null);
        foreach (var (before, after) in expected.Rows.Zip(actual.Rows))
        {
            Assert.Equal(before.Failure?.GetType(), after.Failure?.GetType());
            Assert.Equal(before.Audio is null, after.Audio is null);
            if (before.Audio is { } audio && after.Audio is { } staged)
            {
                Assert.Equal(audio.RoomTone, staged.RoomTone);
                Assert.Equal(audio.GainDb, staged.GainDb);
                Assert.Equal(audio.Trimmed, staged.Trimmed);
                Assert.Equal(audio.Mixed, staged.Mixed);
                Assert.Equal(audio.Seams, staged.Seams);
                Assert.Equal((audio.PatchStart, audio.PatchEnd), (staged.PatchStart, staged.PatchEnd));
            }
            Assert.Equal(before.Qa is null, after.Qa is null);
            if (before.Qa is { } qa && after.Qa is { } measured)
            {
                Assert.Equal(qa.Failures, measured.Failures);
                Assert.Equal((qa.TranscriptMatch, qa.LufsJumpLu, qa.PeakDbfs, qa.SpeakerScore),
                    (measured.TranscriptMatch, measured.LufsJumpLu, measured.PeakDbfs, measured.SpeakerScore));
            }
            Assert.Equal(before.Score, after.Score);
        }
        // The QA uploads and the speaker-check speech are the same bytes and samples.
        Assert.NotEmpty(regionRun.Remote.QaWavs);
        Assert.Equal(wholeRun.Remote.QaWavs, regionRun.Remote.QaWavs);
        Assert.NotEmpty(regionRun.Speech);
        Assert.Equal(wholeRun.Speech, regionRun.Speech);
    }
    [Fact]
    public async Task InvalidPreflightNeverPreparesAPaidRun()
    {
        await using var fixture = new Fixture();
        await fixture.Client.DiscoverModelsAsync(Token); await fixture.Client.DiscoverVoicesAsync(Token);
        await Assert.ThrowsAsync<VoiceLabException>(() => fixture.Run.PrepareAsync(fixture.Input with { ProviderConsent = false }, Token));
        Assert.Empty(fixture.Remote.Seeds);
        Assert.Equal(0, fixture.Remote.Qa);
    }
    [Fact]
    public async Task UnapprovedRunExpiresWithoutSendingOrSpending()
    {
        await using var fixture = new Fixture();
        var quote = await fixture.Prepare();
        fixture.Clock.Advance(300);
        await Assert.ThrowsAsync<VoiceLabException>(() => fixture.Run.ExecuteAsync(quote, true, ct: Token));
        Assert.Empty(fixture.Remote.Seeds);
        Assert.Empty((await fixture.Ledger.ReadAsync(Token))!.Months);
    }
    [Theory]
    [InlineData(401, 1)]
    [InlineData(500, 2)]
    public async Task FatalVersusNonfatalProviderFailureRemainsARow(int status, int sent)
    {
        await using var fixture = new Fixture();
        fixture.Remote.FirstStatus = status;
        var result = await fixture.Run.ExecuteAsync(await fixture.Prepare(), true, ct: Token);
        Assert.Equal(sent, fixture.Remote.Seeds.Count);
        Assert.NotNull(result.Rows[0].Failure);
        Assert.False(result.Rows[0].Selectable);
        Assert.Equal(status == 401 ? VoiceLabTakeRunEnd.Fatal : VoiceLabTakeRunEnd.EarlyStop, result.End);
    }
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task SpeakerAndScribeFailuresCannotBeSelected(bool speaker)
    {
        await using var fixture = new Fixture();
        fixture.SpeakerFailure = speaker; fixture.Remote.Mismatches = 3;
        var result = await fixture.Run.ExecuteAsync(await fixture.Prepare(), true, ct: Token);
        Assert.Equal(3, result.Rows.Count);
        Assert.All(result.Rows, row => Assert.False(row.Selectable));
        Assert.Null(result.Best);
    }
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task SelectedVoiceReusesSpeakerRejectedTakeAndBuysOnlyItsWordCheck(bool wrongWords)
    {
        await using var fixture = new Fixture();
        fixture.SpeakerFailure = true;
        var legacyQuote = await fixture.Prepare();
        var legacy = await fixture.Run.ExecuteAsync(legacyQuote, true, ct: Token);
        Assert.Equal(3, legacy.Rows.Count);
        Assert.All(legacy.Rows, row => Assert.Equal(new[] { VoiceLabTakeQaFailure.Speaker }, row.Qa!.Failures));
        var previousWordChecks = fixture.Remote.Qa;
        var previousSyntheses = fixture.Remote.Seeds.Count;
        var previousEmbeddings = fixture.Embedded.Count;
        await fixture.Run.InvalidateAsync();

        var input = fixture.Input with { ChecksGeneratedSpeaker = false };
        var quote = await fixture.Run.PrepareAsync(input, Token);
        var take = Assert.Single(quote.Takes);
        Assert.NotNull(take.AdoptedAsset);
        Assert.Equal(take.Qa, Assert.Single(quote.PricedActions));
        Assert.Equal(take.Qa.Estimate.Usd, quote.Estimate.Usd);
        fixture.Remote.Mismatches = wrongWords ? previousWordChecks + 1 : 0;
        var row = Assert.Single((await fixture.Run.ExecuteAsync(quote, true, ct: Token)).Rows);
        Assert.Equal(!wrongWords, row.Selectable);
        Assert.Null(row.Qa!.SpeakerScore);
        Assert.Equal(previousEmbeddings, fixture.Embedded.Count);
        Assert.Equal(previousSyntheses, fixture.Remote.Seeds.Count);
        Assert.Equal(previousWordChecks + 1, fixture.Remote.Qa);
        if (wrongWords)
        {
            Assert.Equal(new[] { VoiceLabTakeQaFailure.Transcript }, row.Qa.Failures);
            return;
        }
        var (publication, consent) = await fixture.Run.PublishForAcceptanceAsync(row.Id, DateTimeOffset.UtcNow, Token);
        var published = new VoiceLabPublishedTake(publication.Assets, publication.Audio, publication.OutDuration, publication.Words, publication.Chunks);
        var recipe = VoiceLabRecipeBuilder.Candidate(row, input, published, consent, DateTimeOffset.UtcNow).Recipe!;
        Assert.True(recipe.Qa.OutputSpeakerCheckSkipped);
        Assert.Null(recipe.Qa.SpeakerScore);
        Assert.Null(recipe.Qa.SpeakerThreshold);
        Assert.Null(recipe.Qa.SpeakerModel);
        Assert.Null(recipe.Qa.SpeakerPassed);
        Assert.Null(recipe.Qa.ShortSpeech);
    }

    [Fact]
    public async Task SelectedVoiceShortTakeIsReadyWhenItsWordAndAcousticChecksPass()
    {
        await using var fixture = new Fixture(input => input with { ChecksGeneratedSpeaker = false }) { VoicedFrames = 0 };
        var quote = await fixture.Prepare();
        VoiceLabTakeRow? first = null;
        var result = await fixture.Run.ExecuteAsync(quote, true, rows =>
        {
            first ??= rows.FirstOrDefault();
            return Task.CompletedTask;
        }, Token);
        Assert.Same(Assert.Single(result.Rows), first);
        Assert.True(first!.AutomaticallySelectable);
        Assert.Null(first.ShortPhraseCopy);
        Assert.Empty(fixture.Embedded);
        Assert.NotEmpty(fixture.Speech);
        Assert.Single(fixture.Remote.Seeds);
        Assert.Equal(1, fixture.Remote.Qa);
    }

    [Fact]
    public async Task SelectedVoiceTakeForAnEditedClipDoesNotBuyASpeakerRetry()
    {
        await using var fixture = new Fixture(input => input with
        {
            EditedLayout = new([], 0.5),
            ChecksGeneratedSpeaker = false,
        }) { SpeakerFailure = true };
        var quote = await fixture.Prepare();
        var result = await fixture.Run.ExecuteAsync(quote, true, ct: Token);
        var row = Assert.IsType<VoiceLabTakeRow>(result.BestAutomatic);
        Assert.True(row.Qa!.OutputSpeakerCheckSkipped);
        Assert.Null(row.Qa.SpeakerScore);
        Assert.NotEmpty(fixture.Speech);
        Assert.Empty(fixture.Embedded);
        Assert.Single(fixture.Remote.Seeds);
        Assert.Equal(1, fixture.Remote.Qa);
    }

    [Fact]
    public async Task ApprovedRemainderSurvivesExpiryButChangedInputsStopAndDiscardIt()
    {
        await using var fixture = new Fixture();
        fixture.Remote.Mismatches = 1;
        var quote = await fixture.Prepare();
        var result = await fixture.Run.ExecuteAsync(quote, true, rows => { fixture.Clock.Advance(3600); return Task.CompletedTask; }, Token);
        Assert.Equal(VoiceLabTakeRunEnd.EarlyStop, result.End);
        Assert.Equal(new uint[] { uint.MaxValue, 0 }, fixture.Remote.Seeds);
        Assert.Equal(2, fixture.Remote.Qa);
        var second = await fixture.Run.PrepareAsync(fixture.Input, Token);
        fixture.Remote.Mismatches = 100;
        var stopped = await fixture.Run.ExecuteAsync(second, true, rows =>
        {
            if (rows.Count > 0) { fixture.Current = false; fixture.Gate.Invalidate(); }
            return Task.CompletedTask;
        }, Token);
        Assert.Equal(VoiceLabTakeRunEnd.Invalidated, stopped.End);
        Assert.Equal(3, fixture.Remote.Seeds.Count);
        Assert.False(fixture.Client.QuotesAreFresh(second.Actions));
    }
    [Fact]
    public async Task SessionAutomaticRequoteReadsActualAcceptedSpendForTheMonthlyCap()
    {
        await using var fixture = new Fixture();
        var initial = await fixture.Prepare();
        var total = Assert.IsType<decimal>(initial.Estimate.Usd);
        var first = initial.Takes[0].Synthesis.Estimate.Usd!.Value + initial.Takes[0].Qa.Estimate.Usd!.Value;
        Assert.True(first > 0);
        var session = new VoiceLabGenerationSession(fixture.Run);
        await session.UpdateInputsAsync(fixture.Input, new(total + first / 2, 99), Token);
        Assert.Equal(VoiceLabCostPresentationKind.Inline, session.Cost!.Kind);
        await session.ApproveAsync(session.PendingQuote!, true, Token);
        Assert.Single(session.Rows);
        Assert.Equal(first, (await fixture.Ledger.TotalAsync("elevenlabs", DateTimeOffset.UnixEpoch, Token))!.Usd);
        Assert.Equal(VoiceLabCostPresentationKind.Confirm, session.Cost!.Kind);
        Assert.Equal(VoiceLabGenerationAction.ConfirmationRequired, await session.TryAnotherAsync(Token));
        Assert.Single(fixture.Remote.Seeds);
    }

    [Fact]
    public async Task SessionAutomaticRequoteKeepsPriorScratchAuditionAndAcceptance()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var session = new VoiceLabGenerationSession(fixture.Run);
        await session.UpdateInputsAsync(fixture.Input, ct: Token);
        await session.ApproveAsync(session.PendingQuote!, true, Token);
        var row = Assert.Single(session.Rows);
        var scratch = Assert.IsType<VoiceLabTakeScratch>(fixture.Run.Scratch(row.Id));
        Assert.NotNull(session.PendingQuote); Assert.NotNull(session.Cost);
        Assert.True(scratch.IsValid);
        await fixture.Run.PublishForAcceptanceAsync(row.Id, DateTimeOffset.UnixEpoch, Token);
        session.SelectTake(row.Id); session.AuditionTake(row.Id);
        var old = session.PendingQuote!;
        await session.UpdateInputsAsync(fixture.Input with { Seed = 100 }, ct: Token);
        Assert.False(fixture.Run.IsQuoteFresh(old));
        Assert.Equal(row.Id, session.SelectedTakeId); Assert.Equal(row.Id, session.AuditionedTakeId);
        await session.ApproveAsync(session.PendingQuote!, false, Token);
        Assert.True(scratch.IsValid);
        await fixture.Run.PublishForAcceptanceAsync(row.Id, DateTimeOffset.UnixEpoch, Token);
        Assert.Single(fixture.Remote.Seeds);
    }

    [Fact]
    public async Task SessionInputChangeAfterApprovalBeforeLaunchSendsNothingAndKeepsPriorScratch()
    {
        await using var fixture = new Fixture();
        await fixture.Prepare();
        var session = new VoiceLabGenerationSession(fixture.Run);
        await session.UpdateInputsAsync(fixture.Input, ct: Token);
        await session.ApproveAsync(session.PendingQuote!, true, Token);
        var prior = Assert.Single(session.Rows);
        var scratch = fixture.Run.Scratch(prior.Id)!;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var resume = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        fixture.Run.Suspension = async point => { if (point == "launch") { entered.TrySetResult(); await resume.Task.WaitAsync(Token); } };
        var run = session.ApproveAsync(session.PendingQuote!, true, Token);
        await entered.Task.WaitAsync(Token);
        var changed = session.UpdateInputsAsync(fixture.Input with { Text = "Changed" }, ct: Token);
        resume.SetResult();
        Assert.NotNull(await Record.ExceptionAsync(() => run));
        await changed;
        Assert.Single(fixture.Remote.Seeds);
        Assert.True(scratch.IsValid);
        Assert.Equal(prior.Id, Assert.Single(session.Rows).Id);
        Assert.NotNull(session.PendingQuote);
    }

    [Fact]
    public async Task RegenerationQuoteAndCancelledApprovalKeepPriorScratchAndAcceptance()
    {
        await using var fixture = new Fixture();
        var first = await fixture.Run.ExecuteAsync(await fixture.Prepare(), true, ct: Token);
        var row = Assert.Single(first.Rows);
        Assert.True(row.Selectable);
        var scratch = Assert.IsType<VoiceLabTakeScratch>(fixture.Run.Scratch(row.Id));
        var second = await fixture.Run.PrepareAsync(fixture.Input, Token);
        Assert.True(scratch.IsValid);
        Assert.Same(scratch, fixture.Run.Scratch(row.Id));
        await fixture.Run.PublishForAcceptanceAsync(row.Id, DateTimeOffset.UnixEpoch, Token);
        await fixture.Run.DiscardPendingAsync();
        Assert.True(scratch.IsValid);
        await fixture.Run.PublishForAcceptanceAsync(row.Id, DateTimeOffset.UnixEpoch, Token);
        Assert.False(fixture.Client.QuotesAreFresh(second.Actions));
        Assert.Single(fixture.Remote.Seeds);
    }
    [Fact]
    public async Task WholeRunLaunchRetiresPriorRowsAndRestartsAtTakeOne()
    {
        await using var fixture = new Fixture();
        var first = await fixture.Run.ExecuteAsync(await fixture.Prepare(), true, ct: Token);
        var prior = Assert.Single(first.Rows);
        var scratch = Assert.IsType<VoiceLabTakeScratch>(fixture.Run.Scratch(prior.Id));
        var second = await fixture.Run.PrepareAsync(fixture.Input with { Seed = 100 }, Token);
        Assert.True(scratch.IsValid);
        Assert.Equal(3, second.Takes.Count);
        fixture.Remote.Mismatches = 100;
        var started = false;
        var result = await fixture.Run.ExecuteAsync(second, true, rows =>
        {
            if (rows.Count == 0) { started = true; Assert.False(scratch.IsValid); Assert.Null(fixture.Run.Scratch(prior.Id)); }
            return Task.CompletedTask;
        }, Token);
        Assert.True(started);
        Assert.Equal(new[] { "Take 1", "Take 2", "Take 3" }, result.Rows.Select(row => row.DisplayName));
        Assert.Equal(new uint[] { uint.MaxValue, 100, 101, 102 }, fixture.Remote.Seeds);
        await Assert.ThrowsAsync<VoiceLabException>(() => fixture.Run.PublishForAcceptanceAsync(prior.Id, DateTimeOffset.UnixEpoch, Token));
    }
    [Fact]
    public async Task ExpiredRegenerationQuoteDoesNotDestroyPreviousTake()
    {
        await using var fixture = new Fixture();
        var first = await fixture.Run.ExecuteAsync(await fixture.Prepare(), true, ct: Token);
        var prior = Assert.Single(first.Rows);
        var second = await fixture.Run.PrepareAsync(fixture.Input, Token);
        fixture.Clock.Advance(300);
        await Assert.ThrowsAsync<VoiceLabException>(() => fixture.Run.ExecuteAsync(second, true, ct: Token));
        Assert.True(fixture.Run.Scratch(prior.Id)!.IsValid);
        await fixture.Run.PublishForAcceptanceAsync(prior.Id, DateTimeOffset.UnixEpoch, Token);
        Assert.Single(fixture.Remote.Seeds);
    }
    [Theory]
    [InlineData(2.0, false)]
    [InlineData(4.5, false)]
    [InlineData(4.0, true)]
    public async Task ShortChangedDurationAndMissingAlignmentNeverPretendToFit(double seconds, bool missing)
    {
        await using var fixture = new Fixture();
        fixture.Remote.Duration = seconds; fixture.Remote.MissingAlignment = missing;
        var result = await fixture.Run.ExecuteAsync(await fixture.Prepare(), true, ct: Token);
        Assert.Equal(3, result.Rows.Count);
        Assert.Equal(VoiceLabTakeRunEnd.Completed, result.End);
        // ADR-R37: a 2 s take is no longer refused; its words are checked and its run's three short takes are pooled.
        // A take with no provider timing is timed from its word check (voice-lab §8.5) and still never pretends to fit.
        Assert.All(result.Rows, row => { Assert.True(row.Selectable, row.Failure?.ToString()); Assert.False(row.Fits); });
        if (missing) Assert.All(result.Rows, row => Assert.NotNull(row.Generated!.Alignment));
        if (seconds == 2)
        {
            Assert.Equal(3, fixture.Remote.Qa);
            Assert.All(result.Rows, row => Assert.Equal(VoiceLabShortSpeechMode.Pooled, row.VoiceCheck.Evidence?.Mode));
        }
        if (missing) Assert.Equal(3, fixture.Remote.Qa);
    }
}
