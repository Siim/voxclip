#if WIN_UI_TESTS
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.VoiceLab;
using VoxClip.Core.Tests.Tracks.WinUi;
using Xunit;
#if DEBUG || VOXCLIP_REWRITE_FIXTURE_RUNNER
using System.Buffers.Binary;
using System.Net.Http.Json;
using VoxClip.Core.Services.Speech;
using VoxClip.Media.Audio;
using VoxClip.Media.VoiceLab;
#endif

namespace VoxClip.Ui.Tests;

public sealed class IntegratedRewriteTests
{
    [Fact]
    public async Task FullTakeProposalStitchesRealScopedHunksPastThePassageTokenLimit()
    {
        var fixture = HomeViewModelTests.Fixture("clip-from-long-take.voxclip");
        var words = Enumerable.Range(0, 2200).Select(index => new TimedWord("w" + index, "word" + index + (index % 20 == 19 ? "." : ""), WordKind.Word,
            index + 1, index + 1.4, null, null, 1, null, TimingSource.Native)).ToArray();
        var editor = new EditorViewModel(fixture with { SchemaVersion = 1, VoiceLab = new([]), Transcript = fixture.Transcript! with { Words = words },
            Media = fixture.Media with { Source = fixture.Media.Source with { DurationSeconds = 2205, Audio = new(48_000, 1) } },
            Edits = fixture.Edits with { Clips = [], ActiveClipId = null, CutWordIds = [], CutPauseIds = [], Corrections = new Dictionary<string, string>() } });
        var plan = ScopeRewritePlan.Make(editor.Project, RewriteScope.FullTake, "Fix clarity", "en", null);
        var changedLines = new[] { plan.Lines[1], plan.Lines[^2] };
        var connector = new ScopedConnector(new JsonArray(changedLines.Select((line, index) => (JsonNode)new JsonObject
        {
            ["line"] = line.Label, ["text"] = string.Join(" ", line.Items.Select((word, position) => position == 2 ? "clearer900" + index : word.Text)),
            ["reason"] = "Clear wording"
        }).ToArray()));
        using var session = new RewriteSession(editor, 0, words.Length - 1, null, new(connector, "chosen", "Test", "local", ""), scope: RewriteScope.FullTake);
        var before = ProjectSerialization.Serialize(editor.Project);
        await session.SetInstructionAsync("Fix clarity");
        var quote = Assert.IsType<VoiceLabPreparedAction>(session.Prepared); session.MarkEstimateShown(quote);
        Assert.True(await session.ProposeAsync(quote, true), session.Problem);
        Assert.Equal(1, connector.Sends);
        Assert.Equal(2, session.ScopeHunks!.Count);
        Assert.Equal(2, session.Review!.Diff.Hunks.Count);
        Assert.All(session.ScopeHunks, hunk => { Assert.Equal(["Clear wording"], hunk.Reasons); Assert.True(hunk.CheckThis); });
        Assert.True(session.Review.Diff.Ops.Count > VoiceLabWordDiff.MaximumTokens);
        Assert.Equal(before, ProjectSerialization.Serialize(editor.Project)); Assert.False(editor.CanUndo);
        Assert.True(session.SetChangeIncluded(2, false));
        Assert.True(session.EditChange(1, "plainly"));
        Assert.Equal(TranscriptChangeState.Excluded, session.ChangeStates[2]);
        Assert.Equal(changedLines[1].Label, Assert.Single(session.ScopeHunks[1].Lines));
        Assert.Equal("plainly", Assert.Single(session.Review!.Diff.Hunks[0].NewTokens));
        Assert.Equal(before, ProjectSerialization.Serialize(editor.Project)); Assert.False(editor.CanUndo);
    }

    private sealed class ScopedConnector(JsonArray edits) : ILlmConnector
    {
        internal int Sends { get; private set; }
        public ConnectorId Id => ConnectorId.OpenAI;
        public Task<ConnectorStatus> GetStatusAsync(CancellationToken ct) => Task.FromResult<ConnectorStatus>(new ConnectorStatus.Ready());
        public Task<IReadOnlyList<LlmModel>> GetModelsAsync(bool refresh, CancellationToken ct) =>
            Task.FromResult<IReadOnlyList<LlmModel>>([new("chosen", "Chosen", null, 32768, ModelSource.Discovered)]);
        public Task<int?> GetContextTokensAsync(string model, CancellationToken ct) => Task.FromResult<int?>(32768);
        public Task<RawCompletion> SendAsync(LlmRequest request, string model, CancellationToken ct)
        {
            ct.ThrowIfCancellationRequested(); Sends++;
            return Task.FromResult(new RawCompletion(null, new JsonObject { ["edits"] = edits.DeepClone() }, model, new StopKind.Complete(), null, "scoped-request"));
        }
    }

    [Fact]
    public void DurableTranscriptionLedgerSurvivesRestartAndDeduplicatesLateRequestEvidence()
    {
        var root = Path.Combine(Path.GetTempPath(), "voxclip-spend-" + Guid.NewGuid().ToString("N"));
        try
        {
            var path = Path.Combine(root, "ledger.json");
            var day = DateOnly.FromDateTime(DateTime.Now);
            var first = Guid.NewGuid(); var duplicate = Guid.NewGuid(); var unfinished = Guid.NewGuid();
            var ledger = new TranscriptionSpendState(); ledger.ConfigurePersistence(path);
            ledger.Begin(first, .14m); ledger.Accepted(first, "actual-request", day, .14m);
            ledger.Begin(duplicate, .14m); ledger.Accepted(duplicate, "", day, .14m);
            ledger.Accepted(duplicate, "actual-request", day, .14m);
            ledger.Begin(unfinished, .21m);
            ledger.Observe(unfinished, day, .21m, new(TranscriptionEvidenceKind.UploadStarted));
            var reopened = new TranscriptionSpendState(); reopened.ConfigurePersistence(path);
            Assert.Equal(1, reopened.UnconfirmedCount);
            Assert.Contains("$0.14 estimated today (local ledger)", reopened.Copy(day));
            Assert.Contains("up to $0.21 billing unconfirmed", reopened.Copy(day));
            Assert.Equal(2, JsonSerializer.Deserialize<TranscriptionSpendState.Entry[]>(File.ReadAllText(path))!.Length);
            reopened.Completed(unfinished, day, .21m, true);
            Assert.Equal(0, reopened.UnconfirmedCount);
            Assert.DoesNotContain("$0.35", reopened.Copy(day));
        }
        finally { if (Directory.Exists(root)) Directory.Delete(root, true); }
    }

    [Fact]
    public void CorruptLedgerFailsClosedWithoutReplacingItsEvidence()
    {
        var root = Path.Combine(Path.GetTempPath(), "voxclip-spend-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);
        try
        {
            var path = Path.Combine(root, "ledger.json");
            File.WriteAllText(path, "invalid ledger");
            var ledger = new TranscriptionSpendState(); ledger.ConfigurePersistence(path);
            Assert.Throws<IOException>(() => ledger.Begin(Guid.NewGuid(), .14m));
            Assert.Equal("invalid ledger", File.ReadAllText(path));
            Assert.Contains("accounting unavailable", ledger.Copy(DateOnly.FromDateTime(DateTime.Now)));
        }
        finally { Directory.Delete(root, true); }
    }

#if DEBUG || VOXCLIP_REWRITE_FIXTURE_RUNNER
    [Theory]
    [InlineData("full")]
    [InlineData("clip")]
    public async Task ScopedMultiWindowAcceptanceUsesOneNamedUndoAndExactProjectRestore(string scope)
    {
        await using var test = new Harness(scope, takeState: "length-changed"); await test.PrepareAsync();
        Assert.Equal(scope == "clip" ? "Rewrite clip 1" : "Rewrite full take", test.Session.RewriteActionName);
        var before = ProjectSerialization.Serialize(test.Editor.Project);
        await test.Session.GenerateWindowsAsync((_, _, current, _) => Task.FromResult(current()), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        var reviewed = test.Session.GenerationWindows.Select(window =>
            (Rows: string.Join(",", window.Rows.Select(row => row.Id)), Selected: window.Selected?.Id, window.VideoChoice)).ToArray();
        Assert.All(reviewed, window => Assert.NotNull(window.VideoChoice));
        var paidRequests = test.Runners.Sum(runner => runner.PaidRequests);
        RewriteSession? reopened = null;
        test.Editor.RewriteRestoredByUndo += restored => reopened = restored;
        Assert.True(await test.Session.ApplyTakeAsync(), test.Editor.Notice);
        Assert.Equal(2, test.Editor.Project.VoiceLab.Segments.Count);
        Assert.All(test.Editor.Project.VoiceLab.Segments, segment => Assert.Equal(VoiceLabSegmentScope.Passage, segment.Scope));
        Assert.Equal(test.Session.Scope.ClipId, test.Editor.Project.Edits.ActiveClipId);
        var after = ProjectSerialization.Serialize(test.Editor.Project);
        test.Editor.Undo(); Assert.Equal(before, ProjectSerialization.Serialize(test.Editor.Project)); Assert.False(test.Editor.CanUndo);
        using var restored = Assert.IsType<RewriteSession>(reopened);
        Assert.True(restored.CanAcceptAll, restored.AcceptanceBlocker);
        Assert.Equal(reviewed, restored.GenerationWindows.Select(window =>
            (Rows: string.Join(",", window.Rows.Select(row => row.Id)), Selected: window.Selected?.Id, window.VideoChoice)).ToArray());
        Assert.Equal(paidRequests, test.Runners.Sum(runner => runner.PaidRequests));
        test.Editor.Redo(); Assert.Equal(after, ProjectSerialization.Serialize(test.Editor.Project));
        Assert.False(restored.IsOpen);
        test.Editor.Undo();
        Assert.Same(restored, reopened);
        Assert.True(restored.CanAcceptAll, restored.AcceptanceBlocker);
        Assert.Equal(paidRequests, test.Runners.Sum(runner => runner.PaidRequests));
    }

    [Fact]
    public async Task AllWindowsUseOneUnionApprovalAndCommitWithLocalEditsInOneUndo()
    {
        await using var test = new Harness();
        await test.PrepareAsync();
        Assert.Equal(2, test.Session.GenerationWindows.Count);
        var batch = Assert.IsType<VoiceLabTakeRunParts>(test.Session.PreparedBatch);
        Assert.Equal(6, batch.TakeCount);
        var before = ProjectSerialization.Serialize(test.Editor.Project);
        var approvals = 0;
        await test.Session.GenerateWindowsAsync((snapshot, text, current, token) =>
        {
            token.ThrowIfCancellationRequested(); Assert.True(current());
            Assert.Equal(6, Assert.IsType<VoiceLabTakeRunParts>(snapshot).TakeCount);
            Assert.Contains("2 passages", text); Assert.Equal(before, ProjectSerialization.Serialize(test.Editor.Project));
            approvals++; return Task.FromResult(true);
        }, _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        Assert.Equal(1, approvals);
        Assert.All(test.Runners, runner => Assert.True(runner.PaidRequests > 0));
        Assert.True(test.Session.CanAcceptAll);
        Assert.True(await test.Session.ApplyTakeAsync(), string.Join(" / ", test.Session.GenerationWindows.Select(window => window.Problem)) + test.Editor.Notice);
        Assert.Equal(2, test.Editor.Project.VoiceLab.Segments.Count);
        Assert.Contains("w18", test.Editor.Project.Edits.CutWordIds);
        Assert.Equal("WORD15", test.Editor.Project.Edits.Corrections["w15"]);
        var after = ProjectSerialization.Serialize(test.Editor.Project);
        test.Editor.Undo(); Assert.Equal(before, ProjectSerialization.Serialize(test.Editor.Project)); Assert.False(test.Editor.CanUndo);
        test.Editor.Redo(); Assert.Equal(after, ProjectSerialization.Serialize(test.Editor.Project)); Assert.False(test.Editor.CanRedo);
    }

    /// <summary>Mac <c>whenNoTakeCanRenderTheFooterEndsTheRewrite</c> and smoke S-render-recipe: when no take can go into the video, Use keeps
    /// every phrase as recorded, announces each once and still applies the text fixes; it never repeats the failure.</summary>
    [Fact]
    public async Task WhenNoTakeCanGoIntoTheVideoUseKeepsEveryPhraseAndAppliesTheTextFixes()
    {
        await using var test = new Harness(unusable: _ => true, scriptedProposal: true);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(test.Session), test.Session.Problem);
        await test.PrepareAsync();
        await test.Session.GenerateWindowsAsync((_, _, current, _) => Task.FromResult(current()), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        List<string> announced = [];
        test.Session.Changed += (_, _) => { if (test.Session.AutoFix.Announcement is { Length: > 0 } line && !announced.Contains(line)) announced.Add(line); };
        var log = new LinesLog();
        test.Session.Log = log;
        Assert.True(test.Session.CanAcceptAll);
        Assert.True(await test.Session.ApplyTakeAsync());
        Assert.Empty(test.Editor.Project.VoiceLab.Segments);
        Assert.Equal("WORD15", test.Editor.Project.Edits.Corrections["w15"]);
        Assert.Equal([RewriteSession.UnusableNote(1), RewriteSession.UnusableNote(2)], announced);
        // Mac logFailure(stage: "use"): each refusal is in the log by type and case, with no provider text.
        Assert.Equal(["rewrite failure stage=use type=VoiceLabProjectException case=QaRejected", "rewrite failure stage=use type=VoiceLabProjectException case=QaRejected"],
            log.Lines);
        using var reopened = test.OpenSavedProposal();
        Assert.Equal(["clearer", "better"], reopened.IncludedHunks.Where(hunk => hunk.Kind == VoiceLabDiffHunkKind.Voice).Select(hunk => string.Join(" ", hunk.NewTokens)));
    }

    [Fact]
    public async Task UseKeepsOnlyTheAutomaticallySkippedPhraseInTheDraft()
    {
        await using var test = new Harness(unusable: _ => true, scriptedProposal: true);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(test.Session), test.Session.Problem);
        await test.PrepareAsync();
        await test.Session.GenerateWindowsAsync((_, _, current, _) => Task.FromResult(current()), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        Assert.True(test.Session.KeepOriginal(0));
        Assert.True(await test.Session.ApplyTakeAsync());

        using var reopened = test.OpenSavedProposal();
        var phrase = Assert.Single(reopened.IncludedHunks, hunk => hunk.Kind == VoiceLabDiffHunkKind.Voice);
        Assert.Equal("better", string.Join(" ", phrase.NewTokens));
    }

    [Fact]
    public async Task UndoReopensTheReviewAfterKeepingAllOriginalAudioAndApplyingTextFixes()
    {
        await using var test = new Harness(scriptedProposal: true);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(test.Session), test.Session.Problem);
        await test.PrepareAsync();
        for (var index = 0; index < test.Session.GenerationWindows.Count; index++) Assert.True(test.Session.KeepOriginal(index));
        Assert.False(test.Session.FooterStep.KeepsPendingVoice);
        var before = Assert.IsType<SavedRewriteProposal>(test.ReadSavedDraft());
        RewriteSession? reopened = null;
        test.Editor.RewriteRestoredByUndo += restored => reopened = restored;
        Assert.True(test.Session.ApplyTextFixesOnly());
        Assert.False(test.Session.IsOpen);
        var remainder = Assert.IsType<SavedRewriteProposal>(test.ReadSavedDraft());
        Assert.NotEqual(before.DraftId, remainder.DraftId);

        test.Editor.Undo();

        using var restored = Assert.IsType<RewriteSession>(reopened);
        Assert.Equal(before.NewWords, restored.NewWords);
        Assert.Equal("word15", test.Editor.DisplayText(test.Editor.Words[15]));
        test.Editor.Redo();
        Assert.Equal(remainder.DraftId, test.ReadSavedDraft()?.DraftId);
        test.Editor.Undo();
        using var restoredAgain = Assert.IsType<RewriteSession>(reopened);
        Assert.NotSame(restored, restoredAgain);
        Assert.Equal(before.NewWords, restoredAgain.NewWords);
    }

    [Fact]
    public async Task RetryAfterCancelOnlyBuysTheUnfinishedPhraseAndEnablesUseAll()
    {
        await using var test = new Harness(scope: "clip", scriptedProposal: true, extraPhrase: true);
        var session = test.Session;
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        await test.PrepareAsync();
        Assert.Equal(3, Assert.IsType<VoiceLabTakeRunParts>(session.PreparedBatch).Windows.Count);
        var runners = test.Runners.TakeLast(3).ToArray();
        var thirdStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        runners[2].BeforeTransport = async token =>
        {
            thirdStarted.SetResult();
            await Task.Delay(Timeout.InfiniteTimeSpan, token);
        };

        Task Generate() => session.GenerateWindowsAsync((_, _, current, _) => Task.FromResult(current()), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));

        var batch = Generate();
        await thirdStarted.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        var completed = session.GenerationWindows.Take(2).ToArray();
        var keptSelections = completed.Select(window => window.SelectedTakeId).ToArray();
        var paidBeforeCancel = runners.Select(runner => runner.PaidRequests).ToArray();
        var readyBeforeCancel = completed.All(window => window.ReadyToAccept);
        await session.CancelWindowsAsync();
        await batch.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.Equal(new[] { 1, 1, 0 }, paidBeforeCancel);
        Assert.True(readyBeforeCancel);
        var readyAfterCancel = completed.All(window => window.ReadyToAccept);

        runners[2].BeforeTransport = null;
        await test.PrepareAsync();
        Assert.Single(Assert.IsType<VoiceLabTakeRunParts>(session.PreparedBatch).Windows);
        await Generate();

        Assert.Equal(new[] { 1, 1, 1 }, runners.Select(runner => runner.PaidRequests));
        Assert.Equal(keptSelections, completed.Select(window => window.SelectedTakeId));
        Assert.Multiple(
            () => Assert.True(readyAfterCancel),
            () => Assert.True(session.CanAcceptAll, session.AcceptanceBlocker));
    }

    [Fact]
    public async Task PartialUseClosesAndBringsBackOnlyTheRemainingPaidPhrase()
    {
        await using var test = new Harness(scriptedProposal: true);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(test.Session), test.Session.Problem);
        await test.PrepareAsync();
        await test.Session.GenerateWindowsAsync((_, _, current, _) => Task.FromResult(current()), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        var requests = test.Session.GenerationWindows[1].Rows.Select(row => row.Receipt?.ActionId).OfType<Guid>().Distinct().Order().ToArray();
        Assert.NotEmpty(requests);
        Assert.True(test.Session.KeepOriginal(1));
        var paidCalls = test.Runners.Sum(runner => runner.PaidRequests);
        Assert.True(await test.Session.ApplyTakeAsync());

        Assert.False(test.Session.IsOpen);
        Assert.Single(test.Editor.Project.VoiceLab!.Segments);
        var notice = Assert.Single(test.Editor.UnappliedRewrites);
        Assert.Equal("1 phrase of Claude's rewrite of these words wasn't applied.", notice.Text);
        Assert.True(test.Editor.BringBackRewrite(notice));
        using var reopened = test.OpenSavedProposal();
        test.ConfigureGeneration(reopened);
        Assert.Null(test.ReadSavedPaidProposal());
        Assert.Equal("better", string.Join(" ", Assert.Single(reopened.IncludedHunks).NewTokens));
        Assert.Equal(requests, test.ReadSavedDraft()!.PatchRequests);
        Assert.Equal(paidCalls, test.Runners.Sum(runner => runner.PaidRequests));
        Assert.Equal(1, test.ProposalCalls);
    }

    [Theory]
    [InlineData(1, "1 phrase of Claude's rewrite of clip 1 wasn't applied.", "Used 1. Bring back the other phrase from the transcript.")]
    [InlineData(2, "2 phrases of Claude's rewrite of clip 1 weren't applied.", "Used 1. Bring back the other 2 from the transcript.")]
    public async Task PartialUseNamesTheUnappliedClipPhrasesAndAnnouncesBringBack(int remaining, string notice, string narration)
    {
        await using var test = new Harness(scope: "clip", scriptedProposal: true, extraPhrase: remaining == 2);
        var announcements = new List<string>();
        test.Editor.Announcement += (_, text) => announcements.Add(text);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(test.Session), test.Session.Problem);
        await test.PrepareAsync();
        await test.Session.GenerateWindowsAsync((_, _, current, _) => Task.FromResult(current()), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        Assert.Equal(remaining + 1, test.Session.GenerationWindows.Count);
        for (var index = 1; index <= remaining; index++) Assert.True(test.Session.KeepOriginal(index));
        Assert.True(await test.Session.ApplyTakeAsync());

        Assert.Equal((notice, true), (Assert.Single(test.Editor.UnappliedRewrites).Text, announcements.Contains(narration)));
    }

    [Fact]
    public async Task UndoingAWordEditRestoresPaidTakeProtectionForTheSetAsideRemainder()
    {
        await using var test = new Harness(scriptedProposal: true, paidRecovery: true);
        await test.LeavePaidRemainderAsync();
        Assert.True(test.Editor.Apply(new EditOperation.Correct("w20", "changed")));
        using var reopened = test.OpenSavedProposal();

        test.Editor.Undo();

        Assert.Equal((VoiceProtected: true, WordChecksOnly: true),
            (VoiceProtected: reopened.PendingTakeVoices.Contains(test.PaidFixture!.RecordId),
             WordChecksOnly: reopened.SavedProposalNote?.Contains("pays only for the word checks", StringComparison.Ordinal) == true));
    }

    [Fact]
    public async Task BringBackQuotesOnlyWordChecksForThePaidTakeStillInUndoHistory()
    {
        await using var test = new Harness(scriptedProposal: true, paidRecovery: true);
        await test.LeavePaidRemainderAsync();
        Assert.True(test.Editor.CanUndo);
        Assert.True(test.Editor.BringBackRewrite(Assert.Single(test.Editor.UnappliedRewrites)));
        using var reopened = test.OpenSavedProposal();
        test.ConfigureGeneration(reopened);

        await reopened.DiscoverWindowsAsync();

        var window = Assert.Single(reopened.GenerationWindows);
        Assert.True(window.Quote is not null, window.Problem);
        var quote = window.Quote;
        Assert.Contains(quote.Takes, take => take.AdoptedAsset is not null &&
            take.PricedActions.SequenceEqual([take.Qa]));
    }

    [Fact]
    public async Task UndoPartialUseReplacesAnUnchangedRemainderWithTheOriginalTakeReview()
    {
        await using var test = new Harness(scriptedProposal: true, takeState: "length-changed");
        Assert.True(await RewriteAutoFixTests.ProposeAsync(test.Session), test.Session.Problem);
        await test.PrepareAsync();
        await test.Session.GenerateWindowsAsync((_, _, current, _) => Task.FromResult(current()), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        Assert.NotNull(test.Session.GenerationWindows[0].VideoChoice);
        Assert.True(test.Session.KeepOriginal(1));
        var reviewed = test.Session.GenerationWindows.Select(window =>
            (Rows: string.Join(",", window.Rows.Select(row => row.Id)), Selected: window.Selected?.Id, window.LeftOut, window.VideoChoice)).ToArray();
        var paidCalls = test.Runners.Sum(runner => runner.PaidRequests);
        Assert.True(await test.Session.ApplyTakeAsync());
        Assert.True(test.Editor.BringBackRewrite(Assert.Single(test.Editor.UnappliedRewrites)));
        using var remainder = test.OpenSavedProposal();
        test.ConfigureGeneration(remainder);
        Assert.Single(remainder.IncludedHunks);
        RewriteSession? restored = null;
        test.Editor.RewriteRestoredByUndo += session => restored = session;

        test.Editor.Undo();

        Assert.False(remainder.IsOpen);
        Assert.Same(test.Session, restored);
        Assert.Equal(reviewed, restored!.GenerationWindows.Select(window =>
            (Rows: string.Join(",", window.Rows.Select(row => row.Id)), Selected: window.Selected?.Id, window.LeftOut, window.VideoChoice)).ToArray());
        Assert.Equal(paidCalls, test.Runners.Sum(runner => runner.PaidRequests));
        Assert.Equal(1, test.ProposalCalls);
    }

    [Fact]
    public async Task RedoPartialUseKeepsTheReopenedReviewWhenOnlyTheTakeChanges()
    {
        await using var test = new Harness(scriptedProposal: true);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(test.Session), test.Session.Problem);
        await test.PrepareAsync();
        await test.Session.GenerateWindowsAsync((_, _, current, _) => Task.FromResult(current()), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        Assert.True(test.Session.KeepOriginal(1));
        var paidCalls = test.Runners.Sum(runner => runner.PaidRequests);
        Assert.True(await test.Session.ApplyTakeAsync());
        var applied = ProjectSerialization.Serialize(test.Editor.Project);
        test.Editor.Undo();
        Assert.True(test.Session.IsOpen);
        var window = test.Session.GenerationWindows[0];
        var other = window.Rows.First(row => row.Selectable && row.Id != window.Selected?.Id);
        Assert.True(await window.SelectTakeAsync(other.Id));

        test.Editor.Redo();

        Assert.True(test.Session.IsOpen);
        Assert.Equal(other.Id, window.Selected?.Id);
        Assert.Equal(applied, ProjectSerialization.Serialize(test.Editor.Project));
        Assert.Equal(paidCalls, test.Runners.Sum(runner => runner.PaidRequests));
        Assert.Equal(1, test.ProposalCalls);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task PartialFinishKeepsMyWordsForTheRemainingPhrases(bool useTake)
    {
        await using var test = new Harness(blocked: index => useTake && index == 1, scriptedProposal: true);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(test.Session), test.Session.Problem);
        await test.PrepareAsync();
        if (useTake)
            await test.Session.GenerateWindowsAsync((_, _, current, _) => Task.FromResult(current()), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        await test.Session.ChooseWordingAsync(PhraseWording.OwnWords, 1);
        test.Session.EditOwnWords("my choice", 1);
        Assert.True(useTake ? await test.Session.ApplyTakeAsync() : test.Session.ApplyTextFixesOnly());

        using var reopened = test.OpenSavedProposal();
        var phrase = useTake ? 0 : 1;
        Assert.Equal((PhraseWording.OwnWords, "my choice"), (reopened.Wording(phrase), reopened.OwnWords(phrase)));
    }

    [Fact]
    public async Task ApplyingAMergedCorrectionKeepsMyWords()
    {
        await using var test = new Harness(scriptedProposal: true, mergedCorrection: true);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(test.Session), test.Session.Problem);
        var merged = Assert.Single(test.Session.Review!.VoiceHunks, hunk => hunk.Ordinals.Count == 3);
        if (test.Session.BlockedVoiceHunks.Contains(merged)) Assert.True(test.Session.PriceItAnyway(merged.Ordinals[0]));
        await test.PrepareAsync();
        var index = test.Session.PricedVoiceHunks.ToList().FindIndex(hunk => hunk.Ordinals.Count == 3);
        Assert.True(index >= 0);
        await test.Session.ChooseWordingAsync(PhraseWording.OwnWords, index);
        const string typed = "My wording keeps WORD11 in place";
        test.Session.EditOwnWords(typed, index);
        Assert.Equal(typed, test.Session.OwnWords(index));

        Assert.True(test.Session.ApplyTextFixesOnly());

        Assert.Equal("WORD11", test.Editor.Project.Edits.Corrections["w11"]);
        using var reopened = test.OpenSavedProposal();
        Assert.Equal((PhraseWording.OwnWords, typed), (reopened.Wording(index), reopened.OwnWords(index)));
    }

    /// <summary>Mac <c>blockedUseLine</c> (ADR-R40): a phrase the guard blocked doesn't hold up Use. One click on Use keeps its original
    /// audio, with no Keep Original Audio first, applies the other phrase's take and the text fixes, and says so beside Use.</summary>
    [Fact]
    public async Task UseKeepsABlockedPhrasesOriginalAudioWithOneClick()
    {
        await using var test = new Harness(blocked: index => index == 0, scriptedProposal: true);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(test.Session), test.Session.Problem);
        await test.PrepareAsync();
        await test.Session.GenerateWindowsAsync((_, _, current, _) => Task.FromResult(current()), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        var windows = test.Session.GenerationWindows;
        Assert.True(windows[0].WaitsOnBlock);
        Assert.Equal(0, test.Runners[0].PaidRequests);
        Assert.True(test.Session.CanAcceptAll);
        var footer = test.Session.FooterStep;
        Assert.Equal(RewriteFooterAction.UseTakes, footer.Action);
        Assert.Equal("Use the reviewed takes.\nUse keeps phrase 1's original audio.", footer.Line);
        Assert.Equal("Use keeps phrase 1's original audio.", test.Session.BlockedUseLine);
        Assert.True(await test.Session.ApplyTakeAsync(), test.Editor.Notice);
        var segment = Assert.Single(test.Editor.Project.VoiceLab.Segments);
        Assert.Contains("better", segment.Text!.New);
        Assert.Equal("WORD15", test.Editor.Project.Edits.Corrections["w15"]);
        Assert.Contains("w18", test.Editor.Project.Edits.CutWordIds);
        using var reopened = test.OpenSavedProposal();
        Assert.Contains("clearer", reopened.NewWords);
        Assert.DoesNotContain("better", reopened.NewWords);
        Assert.Equal(0, reopened.TextFixCount);
    }

    [Fact]
    public async Task RevisionDuringUnionApprovalSendsNothingAndCannotApply()
    {
        await using var test = new Harness(); await test.PrepareAsync();
        await test.Session.GenerateWindowsAsync((_, _, current, _) =>
        {
            test.Session.Edit("Changed while approving");
            Assert.False(current());
            return Task.FromResult(true);
        }, _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        Assert.All(test.Runners, runner => Assert.Equal(0, runner.PaidRequests));
        Assert.False(await test.Session.ApplyTakeAsync()); Assert.False(test.Editor.CanUndo);
    }

    /// <summary>#114 S3: Generate to hear opens Rewrite tagged with its version; Use Takes binds the take to that version through
    /// Core and makes no separate edit, so the timeline still plays the applied version and preview of B plays the take.</summary>
    [Fact]
    public async Task TaggedUseTakesBindsTheVersionAndMakesNoSeparateEdit()
    {
        await using var test = new Harness();
        var words = test.Editor.Project.Transcript!.Words.Skip(8).Take(3).Select(word => word.Id).ToArray();
        var offers = new[] { "A", "B" }.Select(letter => new AgentOffer($"t1-o{letter}", AgentOfferKind.Revoice, $"Spoken {letter}", "1.00",
            AgentOfferState.Offered, Brief: $"Spoken {letter}", Words: words)).ToArray();
        var change = new AgentChange("t1-c1", "Hook voice", "Agent edit", AgentChangeState.Applied, [], Review: AgentReviewState.NeedsYou,
            Version: 1, Alternates: offers.Select(offer => new AgentChangeAlternate(offer.Id[^1..], offer.Label, [], OfferId: offer.Id)).ToArray(),
            ChosenAlternate: "A");
        var turn = new AgentTurn("t1", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Two spoken hooks", []),
            "fixture", "fixture", "Two spoken hooks", [], AgentTurnState.Pending, [change], offers, []);
        Assert.True(test.Editor.ReplaceChatProject(AgentTurns.Record(turn, test.Editor.Project, "fixture"), "Chat proposal"));
        var segmentsBefore = test.Editor.Project.VoiceLab.Segments.Select(segment => segment.Id).ToArray();
        await test.PrepareAsync();
        await test.Session.GenerateWindowsAsync((_, _, current, _) => Task.FromResult(current()), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        // This harness can't price a chat purchase, so the takes are made first and B's receipt recorded as Rewrite's would be.
        var chat = new AgentChatViewModel(() => test.Editor.Project, test.Editor.ReplaceChatProject);
        test.Session.ConfigureChatOffer(offers[1], chat);
        var tag = Assert.IsType<RewriteVersionTake>(test.Session.VersionTake);
        Assert.Equal(("t1", "t1-c1", "B"), (tag.TurnId, tag.ChangeId, tag.AlternateId));
        Assert.True(test.Editor.ReplaceChatProject(AgentOffers.RecordPurchase(test.Editor.Project, offers[1], new("take-b", 0.05m),
            DateTimeOffset.UnixEpoch, continuingRewrite: true), "Record chat purchase"));
        Assert.True(await test.Session.ApplyTakeAsync(), test.Session.Problem);
        // No separate edit: A still plays and nothing else was logged; B holds the placed take.
        Assert.Equal(segmentsBefore, test.Editor.Project.VoiceLab.Segments.Select(segment => segment.Id));
        var after = Assert.Single(test.Editor.Project.AgentThread!.Turns);
        Assert.DoesNotContain(after.Events, item => item.Kind != AgentEventKind.Bought);
        Assert.Equal("A", after.Changes[0].ChosenAlternate);
        Assert.Contains(after.Changes[0].Alternates!.Single(alt => alt.Id == "B").Patch, patch => patch.Path.StartsWith("/voiceLab/segments[id=", StringComparison.Ordinal));
        Assert.Equal(AgentOfferState.Bought, after.Offers.Single(offer => offer.Id == offers[1].Id).State);
        var preview = AgentTurns.PreviewAlternate(test.Editor.Project, "t1", "t1-c1", "B");
        Assert.True(preview.VoiceLab.Segments.Count > segmentsBefore.Length);
    }

    [Fact]
    public async Task ExcludedChangeIsNotInTheQuotedWindowsOrAcceptedProject()
    {
        await using var test = new Harness();
        var diff = test.Session.Review!.Diff;
        var excluded = diff.Hunks.Select((hunk, index) => (hunk, ordinal: index + 1))
            .Last(pair => pair.hunk.Kind == VoiceLabDiffHunkKind.Voice);
        Assert.True(test.Session.SetChangeIncluded(excluded.ordinal, false));
        var edited = diff.Hunks.Select((hunk, index) => (hunk, ordinal: index + 1))
            .First(pair => pair.hunk.Kind == VoiceLabDiffHunkKind.Voice);
        Assert.True(test.Session.EditChange(edited.ordinal, "plainly"));
        Assert.Equal(TranscriptChangeState.Excluded, test.Session.ChangeStates[excluded.ordinal]);
        await test.PrepareAsync();
        Assert.Single(test.Session.GenerationWindows);
        Assert.Equal(3, test.Session.PreparedBatch!.TakeCount);
        await test.Session.GenerateWindowsAsync((_, _, current, _) => Task.FromResult(current()), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        Assert.True(await test.Session.ApplyTakeAsync());
        var segment = Assert.Single(test.Editor.Project.VoiceLab.Segments);
        Assert.DoesNotContain("better", segment.Text!.New);
        Assert.Contains("plainly", segment.Text.New);
    }

    [Fact]
    public async Task RemovingAnEarlierPassageHunkRemapsUnchangedExclusionsWithoutMutatingTheProject()
    {
        await using var test = new Harness();
        var before = ProjectSerialization.Serialize(test.Editor.Project);
        var changes = test.Session.Review!.Diff.Hunks.Select((hunk, index) => (hunk, ordinal: index + 1))
            .Where(pair => pair.hunk.Kind == VoiceLabDiffHunkKind.Voice).ToArray();
        var first = changes[0]; var last = changes[^1];
        Assert.True(test.Session.SetChangeIncluded(last.ordinal, false));
        var original = string.Join(" ", first.hunk.SourceWordIds.Select(id => test.Editor.DisplayText(test.Editor.Words[test.Editor.Index(id)])));
        Assert.True(test.Session.EditChange(first.ordinal, original));
        Assert.Equal(TranscriptChangeState.Excluded, test.Session.ChangeStates[last.ordinal - 1]);
        Assert.DoesNotContain(test.Session.IncludedHunks, hunk => hunk.Kind == VoiceLabDiffHunkKind.Voice);
        Assert.Equal(before, ProjectSerialization.Serialize(test.Editor.Project));
        Assert.False(test.Editor.CanUndo);
    }

    private sealed class Harness : IAsyncDisposable
    {
        private readonly string root = Path.Combine(Path.GetTempPath(), "voxclip-rewrite-batch-" + Guid.NewGuid().ToString("N"));
        private readonly RewriteConnector? connector;
        internal EditorViewModel Editor { get; }
        internal RewriteSession Session { get; }
        internal PaidTakeFixture? PaidFixture { get; }
        internal List<DebugRewriteTakeRunner> Runners { get; } = [];
        internal int ProposalCalls => ((RewritePanelTests.RecordingConnector)connector!.Connector).Requests.Count;
        /// <param name="unusable">Phrases whose take the recipe refuses at Use (Mac S-render-recipe): publishing it throws.</param>
        /// <param name="blocked">Phrases the use-time guard refuses before anything is sent (ADR-R40).</param>
        internal Harness(string scope = "passage", Func<int, bool>? unusable = null, Func<int, bool>? blocked = null, bool scriptedProposal = false,
            string takeState = "three-ready", bool paidRecovery = false, bool extraPhrase = false, bool mergedCorrection = false)
        {
            var fixture = HomeViewModelTests.Fixture("clip-from-long-take.voxclip");
            var words = Enumerable.Range(0, 100).Select(index =>
            {
                var start = mergedCorrection && index is >= 9 and <= 13
                    ? 10 + (index - 9) * .401 + (index == 13 ? .2 : 0) : index + 1;
                return new TimedWord("w" + index, "word" + index, WordKind.Word, start, start + .4, null, null, 1, null, TimingSource.Native);
            }).ToArray();
            // The fixture's clips are removed, so their share text goes too: the editor drops text for a clip that doesn't exist.
            Editor = new(fixture with { SchemaVersion = 1, VoiceLab = new([]), Transcript = fixture.Transcript! with { Words = words },
                Media = fixture.Media with { Source = fixture.Media.Source with { DurationSeconds = 105, Audio = new(48_000, 1) } },
                Edits = fixture.Edits with { ActiveClipId = null, Clips = [], CutWordIds = [], CutPauseIds = [], Corrections = new Dictionary<string, string>() },
                Share = new(new Dictionary<string, string>()) });
            var first = scope == "full" ? 0 : 8;
            var last = scope == "full" ? 99 : extraPhrase ? 42 : 26;
            if (scope == "clip")
            {
                Editor.Select(first); Editor.Select(last, true); Assert.NotNull(Editor.MakeClip());
                Editor = new(Editor.Project);
            }
            string RewriteWords(IEnumerable<TimedWord> source) => string.Join(" ", source.Where(word => word.Id != "w18").Select(word => word.Id switch
                { "w9" => "clearer", "w11" when mergedCorrection => "WORD11", "w13" when mergedCorrection => "better",
                    "w15" when !mergedCorrection => "WORD15", "w23" when !mergedCorrection => "better",
                    "w37" when extraPhrase => "different", _ => word.Text }));
            var wording = RewriteWords(words.Skip(first).Take(last - first + 1));
            var envelope = new AudioEnvelope(48_000, .01, Enumerable.Repeat(.01f, 10_500).ToArray());
            var rewriteScope = scope == "full" ? RewriteScope.FullTake : scope == "clip" ? RewriteScope.Clip(Editor.Project.Edits.ActiveClipId!) : null;
            if (scriptedProposal)
            {
                var fake = new RewritePanelTests.RecordingConnector { Rewrite = wording };
                if (scope == "clip")
                {
                    var lines = ScopeRewritePlan.Make(Editor.Project, rewriteScope!, "Fix mistakes", "en", envelope).Lines;
                    fake.Edits = new(lines.Select(line => new JsonObject
                        { ["line"] = line.Label, ["text"] = RewriteWords(line.Items), ["reason"] = "Clearer" }).ToArray());
                }
                connector = new(fake, "chosen", "Claude", "local", "");
            }
            Session = new(Editor, first, last, envelope, connector, scope: rewriteScope);
            if (scriptedProposal)
            {
                Editor.SetCutEdgePaidRoot(root);
                Session.ConfigureSavedProposal(root);
            }
            else Session.Edit(wording);
            if (paidRecovery) PaidFixture = new(root, Editor.Project.Id);
            ConfigureGeneration(Session, takeState, blocked, unusable);
        }

        internal void ConfigureGeneration(RewriteSession session, string takeState = "three-ready", Func<int, bool>? blocked = null,
            Func<int, bool>? unusable = null)
        {
            session.ConfigureGenerationFactory(index =>
            {
                if (PaidFixture is { } paid && (ReferenceEquals(Session, session) ? index == 1 : index == 0))
                    return paid.CreateGeneration(session);
                var runner = new DebugRewriteTakeRunner(Path.Combine(SharedResources.ResolveRoot(), "fixtures/voice-lab/take-run-cases.json"),
                    storage: new(Editor.Project.Id, Path.Combine(root, "paid"), Path.Combine(root, "scratch"))) { State = blocked?.Invoke(index) == true ? "blocked" : takeState };
                Runners.Add(runner);
                var generation = new RewriteGeneration(runner, runner.DiscoverAsync,
                    (voice, model, seed, token) => session.GenerationInputAsync(voice, model, seed, true,
                        (request, _) => Task.FromResult(RewriteSourceFixture.Silent(request)), token, index),
                    _ => Task.FromResult(true), _ => Task.FromResult<decimal?>(null), () => session.GenerationIsCurrent);
                var audition = new VoiceLabAudition(() => new SilentEndpoint(), _ => Task.CompletedTask);
                _ = generation.ConfigureTakesAsync(new(audition, runner.Scratch, runner.RejectAsync, unusable?.Invoke(index) == true
                    ? (_, _, _) => throw new VoiceLabProjectException(VoiceLabProjectErrorCode.QaRejected) : runner.PublishAsync));
                return generation;
            });
        }
        internal SavedRewriteProposal? ReadSavedDraft() =>
            new SavedRewriteProposalStore(root, Editor.Project.Id, Session.IdentityScope, Session.IdentityClipId, draft: true)
                .Load(Editor.Project, DateTimeOffset.UtcNow);

        internal SavedRewriteProposal? ReadSavedPaidProposal() =>
            new SavedRewriteProposalStore(root, Editor.Project.Id, Session.IdentityScope, Session.IdentityClipId)
                .Load(Editor.Project, DateTimeOffset.UtcNow);

        internal RewriteSession OpenSavedProposal()
        {
            var reopened = new RewriteSession(Editor, 8, 26, new(48_000, .01, Enumerable.Repeat(.01f, 10_500).ToArray()), connector);
            reopened.ConfigureSavedProposal(root);
            return reopened;
        }
        internal async Task PrepareAsync()
        {
            await Session.DiscoverWindowsAsync();
            var batch = Assert.IsType<VoiceLabTakeRunParts>(Session.PreparedBatch);
            Session.MarkBatchEstimateShown(batch);
            Assert.True(Session.CanGenerateAll);
        }
        internal async Task LeavePaidRemainderAsync()
        {
            Assert.True(await RewriteAutoFixTests.ProposeAsync(Session), Session.Problem);
            await Session.DiscoverWindowsAsync();
            foreach (var window in Session.GenerationWindows)
            {
                var quote = Assert.IsType<VoiceLabTakeRunQuote>(window.Quote);
                window.MarkEstimateShown(quote);
                await window.GenerateAsync((_, _) => Task.FromResult(true), quote, autoplay: false);
                Assert.True(window.Rows.Any(row => row.Selectable), window.Problem);
            }
            Assert.True(Session.KeepOriginal(1));
            Assert.True(await Session.ApplyTakeAsync());
        }
        public async ValueTask DisposeAsync()
        {
            Session.Dispose(); await Session.GenerationCleanup;
            foreach (var runner in Runners) runner.Dispose();
            PaidFixture?.Dispose();
            if (Directory.Exists(root)) Directory.Delete(root, true);
        }
    }

    private sealed class PaidTakeFixture : IDisposable
    {
        private readonly VoiceConsentStore store;
        private readonly VoiceConsentRecord consent;
        private readonly ElevenLabsVoiceLab client;
        private readonly VoiceLabTakeStorage storage;
        private readonly VoiceLabTakeInput input;
        internal string RecordId => consent.RecordId;

        internal PaidTakeFixture(string root, string projectId)
        {
            var data = new DataLocations(root, Path.Combine(root, "settings.json"), Path.Combine(root, "Models"),
                Path.Combine(root, "Cache"), Path.Combine(root, "Autosave"), Path.Combine(root, "Secrets"), Path.Combine(root, "Logs"));
            store = new(data);
            var fixture = Path.Combine(SharedResources.ResolveRoot(), "fixtures/voice-lab/consent-record.json");
            var record = JsonSerializer.Deserialize(File.ReadAllText(fixture), VoiceConsentJson.Default.VoiceConsentRecord)!;
            var samples = Samples(24000, 8);
            var statement = VoiceTrainingAudio.Wav(Samples(48000, 6));
            consent = record with { RecordId = Guid.NewGuid().ToString("D"),
                Speaker = record.Speaker with { Embedding = VoiceConsentRecord.EncodeEmbedding([1f, 0f]) },
                Statement = record.Statement! with { AudioSha256 = VoiceConsentStore.Hash(statement) } };
            store.SaveStatement(statement, RecordId);
            store.Save(consent);
            client = ElevenLabsVoiceLab.ForTesting(new FixtureKeys(), new TakeRemote(consent.VoiceId), ElevenLabsRegion.Default);
            storage = new(projectId, root, Path.Combine(root, "recovery-scratch"));
            var window = new VoiceLabWindow("old", "old", [], [], 2, 6, 48000, 144000,
                new(VoiceLabSeamKind.Hard, 2, 48000, 288), new(VoiceLabSeamKind.Hard, 6, 144000, 288));
            input = new("better", VoiceLabWordingFit.ModelId, RecordId, "en", 7, "synthetic-source", samples, 24000,
                [Word("before", 0, 1.9), Word("old", 2.1, 5.9), Word("after", 6.1, 6.5)], new HashSet<string>(), window,
                null, null, false, true, HardJoinSmoothing: false);
        }

        internal RewriteGeneration CreateGeneration(RewriteSession session)
        {
            var checks = new VoiceLabTakeRunChecks(_ => { }, (record, _, quote, binding, model, _) =>
                Task.FromResult(new OwnVoicePolicy(record.RecordId, record.VoiceId, true, true, true, true, true)
                {
                    DispatchPermit = new(store, record.RecordId, quote.Review.RequestId, () => store.ValidateUse(record), binding),
                    ValidateDispatch = _ => Task.CompletedTask, ModelRevision = model
                }), (_, _, _) => Task.FromResult(new float[48000]), (_, _) => Task.FromResult(new[] { 1f, 0f }));
            var runner = new VoiceLabTakeRun(client, store, storage, new(), _ => Task.FromResult(true), checks);
            runner.PaidAudioSaved = (request, record, usd) => { session.PaidTakeSaved(request, record, usd); return Task.CompletedTask; };
            var generation = new RewriteGeneration(runner, async token =>
                {
                    var models = await client.DiscoverModelsAsync(token);
                    await client.DiscoverVoicesAsync(token);
                    return new([new(RecordId, "Fixture voice")], models);
                }, (_, _, _, _) => Task.FromResult<VoiceLabTakeInput?>(input), _ => Task.FromResult(true),
                _ => Task.FromResult<decimal?>(null), () => session.GenerationIsCurrent);
            var audition = new VoiceLabAudition(() => new SilentEndpoint(), _ => Task.CompletedTask);
            _ = generation.ConfigureTakesAsync(new(audition, runner.Scratch, runner.RejectAsync,
                (_, _, _) => throw new InvalidOperationException("The remainder must not be published.")));
            return generation;
        }

        private static TimedWord Word(string text, double start, double end) =>
            new(text, text, WordKind.Word, start, end, null, null, 1, "one", TimingSource.Native);

        private static float[] Samples(int rate, int seconds) => Enumerable.Range(0, rate * seconds)
            .Select(index => (float)(0.1 * Math.Sin(2 * Math.PI * 100 * index / rate))).ToArray();

        public void Dispose() => client.Dispose();

        private sealed class FixtureKeys : IKeyProvider
        {
            public Task<string?> GetKeyAsync(string account, CancellationToken ct) => Task.FromResult<string?>("fixture-key");
        }

        private sealed class TakeRemote(string voice) : HttpMessageHandler
        {
            protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
            {
                const double duration = 4;
                var path = request.RequestUri!.AbsolutePath;
                object body = path switch
                {
                    "/v1/models" => new[] { new { model_id = VoiceLabWordingFit.ModelId, name = "Fixture", can_do_text_to_speech = true,
                        languages = new[] { new { language_id = "en" } }, model_rates = new { character_cost_multiplier = 1 } } },
                    "/v2/voices" => new { voices = new[] { new { voice_id = voice, name = "Fixture", category = "cloned", is_owner = true } }, has_more = false },
                    "/v1/speech-to-text" => new { language_code = "eng", words = new[] { new { type = "word", text = "better", start = 0.65, end = 3.8 } } },
                    "/v1/text-to-dialogue/with-timestamps" => Speech(),
                    _ => throw new InvalidOperationException($"Unexpected request: {path}")
                };
                return Task.FromResult(new HttpResponseMessage(System.Net.HttpStatusCode.OK) { Content = JsonContent.Create(body) });

                object Speech()
                {
                    var samples = Samples(24000, (int)duration);
                    var pcm = new byte[samples.Length * 2];
                    for (var index = 0; index < samples.Length; index++)
                        BinaryPrimitives.WriteInt16LittleEndian(pcm.AsSpan(index * 2), (short)(samples[index] * short.MaxValue));
                    var text = "better";
                    return new { audio_base64 = Convert.ToBase64String(pcm), alignment = new
                    {
                        characters = text.Select(character => character.ToString()).ToArray(),
                        character_start_times_seconds = Enumerable.Range(0, text.Length).Select(index => 0.1 + index * 0.6).ToArray(),
                        character_end_times_seconds = Enumerable.Range(0, text.Length).Select(index => 0.7 + index * 0.6).ToArray()
                    }, voice_segments = new[] { new { voice_id = voice, dialogue_input_index = 0, character_start_index = 0,
                        character_end_index = text.Length, start_time_seconds = 0, end_time_seconds = duration } } };
                }
            }
        }
    }

    /// <summary>The session's log, kept in memory.</summary>
    private sealed class LinesLog : VoxClip.Core.Services.Logging.ILog
    {
        internal List<string> Lines { get; } = [];
        public void RegisterSecret(string secret) { }
        public void Write(VoxClip.Core.Services.Logging.LogLevel level, string category, string message) { if (category == "rewrite") Lines.Add(message); }
        public Task<IReadOnlyList<string>> ReadRecentAsync(int count, CancellationToken ct) => Task.FromResult<IReadOnlyList<string>>(Lines);
        public Task FlushAsync(CancellationToken ct) => Task.CompletedTask;
        public ValueTask DisposeAsync() => ValueTask.CompletedTask;
    }

    private sealed class SilentEndpoint : IVoiceLabRenderEndpoint
    {
        public Task<string?> CheckAvailabilityAsync(CancellationToken ct) { ct.ThrowIfCancellationRequested(); return Task.FromResult<string?>(null); }
        public Task OpenAsync(string path, CancellationToken ct) { ct.ThrowIfCancellationRequested(); return Task.CompletedTask; }
        public Task PlayAsync(CancellationToken ct) { ct.ThrowIfCancellationRequested(); return Task.CompletedTask; }
        public Task Completion => Task.CompletedTask;
        public TimeSpan Position => TimeSpan.Zero;
        public ValueTask DisposeAsync() => ValueTask.CompletedTask;
    }
#endif
}
#endif
