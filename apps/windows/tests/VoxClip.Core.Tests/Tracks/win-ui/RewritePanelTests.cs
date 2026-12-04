#if WIN_UI_TESTS
using System.Text.Json.Nodes;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.VoiceLab;
using VoxClip.Media.VoiceLab;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinUi;

public sealed class RewritePanelTests
{
    [Theory]
    [InlineData("Close")]
    [InlineData("Escape")]
    [InlineData("Menu")]
    public async Task BringingBackAnUnappliedRewriteRestoresItWithoutSending(string action)
    {
        using var draft = new DraftFixture();
        var scope = draft.MakeClip();
        draft.Editor.SetCutEdgePaidRoot(draft.Root);
        using (var session = draft.Open(scope))
        {
            Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
            Assert.Empty(draft.Editor.UnappliedRewrites);
            Assert.True(session.RequestClose());
        }
        var notice = Assert.Single(draft.Editor.UnappliedRewrites);
        Assert.Equal("Claude's rewrite of clip 1 wasn't applied.", notice.Text);
        if (action == "Menu")
        {
            Assert.Equal("Bring back Claude's last rewrite (not applied)", EditorViewModel.BringBackClipRewriteLabel);
            Assert.Equal(notice, draft.Editor.UnappliedClipRewrite(scope.ClipId!));
        }
        Assert.True(draft.Editor.BringBackRewrite(notice));
        using var reopened = draft.Open(notice.Scope);
        Assert.Contains("clearer words", reopened.NewWords);
        Assert.Equal(1, reopened.TextFixCount);
        Assert.Empty(draft.Editor.UnappliedRewrites);
        Assert.Single(draft.Connector.Requests);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task DiscardingAnUnappliedRewriteSendsAgainButKeepsPaidAudio(bool paid)
    {
        using var draft = new DraftFixture();
        draft.Editor.SetCutEdgePaidRoot(draft.Root);
        string? path = null;
        using (var session = draft.Open())
        {
            Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
            if (paid)
            {
                var request = Guid.NewGuid();
                var asset = VoiceLabAssetStore.Write(new byte[48000], 24000, draft.Editor.Project.Id, request.ToString("D"),
                    draft.Root, DateTimeOffset.UtcNow, CancellationToken.None);
                path = Path.Combine(draft.Root, asset.File);
                session.PaidTakeSaved(request, "voice", 0.04m);
            }
        }
        var audio = path is null ? null : File.ReadAllBytes(path);
        var recovery = new SavedRewriteProposalStore(draft.Root, draft.Editor.Project.Id, RewriteScope.Selection(10, 14), null);
        var paidBefore = recovery.Load(draft.Editor.Project, DateTimeOffset.UtcNow);
        Assert.True(draft.Editor.DiscardRewrite(Assert.Single(draft.Editor.UnappliedRewrites)));
        Assert.Empty(draft.Editor.UnappliedRewrites);
        if (paid)
        {
            var retained = Assert.IsType<SavedRewriteProposal>(recovery.Load(draft.Editor.Project, DateTimeOffset.UtcNow));
            Assert.Equal(Assert.IsType<SavedRewriteProposal>(paidBefore).PatchRequests, retained.PatchRequests);
            Assert.Empty(retained.Changes);
            Assert.Null(retained.NewWords);
        }
        using var reopened = draft.Open();
        Assert.False(reopened.HasRestoredProposal);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(reopened), reopened.Problem);
        Assert.Equal(2, draft.Connector.Requests.Count);
        if (path is not null) Assert.Equal(audio, File.ReadAllBytes(path));
    }

    [Theory]
    [InlineData("clip", "clip 1")]
    [InlineData("full", "the full take")]
    [InlineData("selection", "these words")]
    public async Task ReopeningTheProjectShowsTheUnappliedRewrite(string kind, string label)
    {
        using var draft = new DraftFixture();
        var scope = kind switch { "clip" => draft.MakeClip(), "full" => RewriteScope.FullTake, _ => null };
        var first = kind == "full" ? 0 : 10;
        var last = kind == "full" ? draft.Editor.Words.Count - 1 : 14;
        if (kind == "full")
        {
            var line = ScopeRewritePlan.Make(draft.Editor.Project, RewriteScope.FullTake, "Fix mistakes", "en", Envelope()).Lines[0];
            var replacement = string.Join(" ", line.Items.Select((word, index) => index == 2 ? "clearer words" : word.Text));
            draft.Connector.Edits = new(new JsonObject { ["line"] = line.Label, ["text"] = replacement, ["reason"] = "Clearer" });
        }
        using (var session = draft.Open(scope))
            Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        var reopened = new EditorViewModel(draft.Editor.Project);
        reopened.SetCutEdgePaidRoot(draft.Root);
        var notice = Assert.Single(reopened.UnappliedRewrites);
        Assert.Equal($"Claude's rewrite of {label} wasn't applied.", notice.Text);
        Assert.True(reopened.BringBackRewrite(notice));
        Assert.Equal(kind == "selection", reopened.HasSelection);
        if (reopened.HasSelection) Assert.Equal((10, 14), (reopened.SelectionStart, reopened.SelectionEnd));
        using var restored = new RewriteSession(reopened, first, last, Envelope(), null, scope: scope);
        Assert.True(restored.ConfigureSavedProposal(draft.Root));
        Assert.Contains("clearer words", restored.NewWords);
        Assert.Single(draft.Connector.Requests);
    }

    [Theory]
    [InlineData("close", false)]
    [InlineData("AI change", false)]
    [InlineData("text fixes", false)]
    [InlineData("text fixes", true)]
    public async Task ReopeningRestoresUnpaidClaudeProposalWithoutSending(string finish, bool clip)
    {
        using var draft = new DraftFixture();
        RewriteScope? scope = null;
        if (clip)
        {
            draft.Editor.Select(10);
            draft.Editor.Select(14, extend: true);
            scope = RewriteScope.Clip(draft.Editor.MakeClip()!);
            var line = ScopeRewritePlan.Make(draft.Editor.Project, scope, "Fix mistakes", "en", Envelope()).Lines[0];
            draft.Connector.Edits = new(new JsonObject { ["line"] = line.Label, ["text"] = "WORD10 word11 clearer words word14", ["reason"] = "Clearer" });
        }
        using (var session = draft.Open(scope))
        {
            Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
            Assert.Equal(1, session.TextFixCount);
            Assert.Contains("clearer words", session.NewWords);
            switch (finish)
            {
                case "AI change": draft.ConnectorCurrent = false; session.SettingsChanged(true); break;
                case "text fixes": Assert.True(session.ApplyTextFixesOnly()); break;
                default: Assert.True(session.RequestClose()); session.Dispose(); break;
            }
            Assert.False(session.IsOpen);
        }
        draft.ConnectorCurrent = true;
        using var reopened = draft.Open(scope);
        Assert.Contains("clearer words", reopened.NewWords);
        Assert.Equal(finish == "text fixes" ? 0 : 1, reopened.TextFixCount);
        Assert.Single(draft.Connector.Requests);
    }

    [Fact]
    public async Task PaidOnlySweepDoesNotSeeAnUnpaidDraft()
    {
        using var draft = new DraftFixture();
        using (var session = draft.Open()) Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        var folder = Path.Combine(draft.Root, draft.Editor.Project.Id, "rewrite");
        foreach (var path in Directory.EnumerateFiles(folder, "*.json")) File.Delete(path);
        using var reopened = draft.Open();
        Assert.True(reopened.HasRestoredProposal);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task DiscardOrFullApplyOfAPaidCheckpointDoesNotReviveItsDraft(bool apply)
    {
        using var draft = new DraftFixture("WORD10 word11 word12 word13 word14");
        using (var session = draft.Open())
        {
            Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
            session.PaidTakeSaved(Guid.NewGuid(), "voice", 0.1m);
        }
        using (var paid = draft.Open())
        {
            Assert.NotNull(paid.SavedProposalNote);
            if (apply) Assert.True(paid.ApplyLocalChanges());
            else paid.ForgetSavedProposal();
        }
        if (apply)
        {
            draft.Editor.Undo();
            draft.Editor.Redo();
        }
        using var reopened = draft.Open();
        Assert.False(reopened.HasRestoredProposal);
    }

    [Fact]
    public async Task CancellingRewriteAgainApprovalLeavesTheSetAsideReviewRecoverable()
    {
        using var draft = new DraftFixture();
        using (var session = draft.Open()) Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        Assert.True(draft.Editor.Apply(new EditOperation.Correct("w10", "changed")));
        using var reopened = draft.Open();
        Assert.True(await reopened.PrepareRewriteAgainAsync());
        var action = Assert.IsType<VoiceLabPreparedAction>(reopened.Prepared);
        reopened.MarkEstimateShown(action);
        Assert.False(await reopened.ConfirmCostAsync(action, _ => Task.FromResult(false)));
        draft.Editor.Undo();
        Assert.Contains("clearer words", reopened.NewWords);
        Assert.Single(draft.Connector.Requests);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task SentRewriteAgainReplySurvivesALaterProjectEdit(bool editWithinScope)
    {
        using var draft = new DraftFixture();
        using (var original = draft.Open()) Assert.True(await RewriteAutoFixTests.ProposeAsync(original), original.Problem);
        Assert.True(draft.Editor.Apply(new EditOperation.Correct("w10", "changed")));
        using var session = draft.Open();
        Assert.True(await session.PrepareRewriteAgainAsync());
        var action = Assert.IsType<VoiceLabPreparedAction>(session.Prepared);
        session.MarkEstimateShown(action);
        Assert.True(await session.ConfirmCostAsync(action, _ => Task.FromResult(true)));

        var pending = draft.Connector.Pending = new(TaskCreationOptions.RunContinuationsAsynchronously);
        var send = session.ProposeAsync(action, true);
        Assert.Equal(2, draft.Connector.Requests.Count);
        Assert.True(draft.Editor.Apply(new EditOperation.Correct(editWithinScope ? "w11" : "w20", "edited")));
        pending.SetResult(new(null, new JsonObject { ["rewrite"] = "changed word11 newer draft word14" }, "chosen", new StopKind.Complete(), null, "fake"));
        var proposed = await send;
        session.Dispose();

        using var reopened = draft.Open();
        var setAside = reopened.ScopeChangedHeadline is not null;
        if (editWithinScope) draft.Editor.Undo();
        Assert.Equal((!editWithinScope, editWithinScope, true), (proposed, setAside, reopened.NewWords.Contains("newer draft", StringComparison.Ordinal)));
    }

    [Fact]
    public async Task FailedRewriteAgainAfterUndoImmediatelyRestoresTheDraft()
    {
        using var draft = new DraftFixture();
        string original;
        using (var first = draft.Open())
        {
            Assert.True(await RewriteAutoFixTests.ProposeAsync(first), first.Problem);
            original = first.NewWords;
        }
        Assert.True(draft.Editor.Apply(new EditOperation.Correct("w10", "changed")));
        using var session = draft.Open();
        Assert.True(await session.PrepareRewriteAgainAsync());
        var action = Assert.IsType<VoiceLabPreparedAction>(session.Prepared);
        session.MarkEstimateShown(action);
        Assert.True(await session.ConfirmCostAsync(action, _ => Task.FromResult(true)));
        var pending = draft.Connector.Pending = new(TaskCreationOptions.RunContinuationsAsynchronously);
        var send = session.ProposeAsync(action, true);
        Assert.Equal(2, draft.Connector.Requests.Count);
        draft.Editor.Undo();
        pending.SetException(new InvalidOperationException("Synthetic send failure"));
        Assert.False(await send);
        Assert.Equal((null, original), (session.ScopeChangedHeadline, session.NewWords));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task RewriteAgainAsksBeforeReplacingAnEditedSetAsideReview(bool reopen)
    {
        using var draft = new DraftFixture();
        using var session = draft.Open();
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        Assert.True(session.EditChange(2, "my wording"));
        Assert.True(draft.Editor.Apply(new EditOperation.Correct("w10", "changed")));
        if (reopen) session.Dispose();
        using var review = reopen ? draft.Open() : session;
        Assert.False(await review.PrepareRewriteAgainAsync());
        draft.Editor.Undo();
        Assert.Contains("my wording", review.NewWords);
    }

    [Fact]
    public async Task ReopeningOnEditedWordsSetsTheDraftAsideUntilUndo()
    {
        using var draft = new DraftFixture();
        using (var session = draft.Open()) Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        Assert.True(draft.Editor.Apply(new EditOperation.Correct("w10", "changed")));
        using var reopened = draft.Open();
        Assert.Contains("Nothing was applied, and no takes were paid for.", reopened.FooterStep.Line);
        Assert.DoesNotContain("clearer words", reopened.NewWords);
        draft.Editor.Undo();
        Assert.Contains("clearer words", reopened.NewWords);
        Assert.Single(draft.Connector.Requests);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task EditedClipStaysOpenAndUndoRestoresTheReply(bool late)
    {
        var pending = late ? new TaskCompletionSource<RawCompletion>() : null;
        using var draft = new DraftFixture(pending: pending);
        draft.Editor.Select(10);
        draft.Editor.Select(14, extend: true);
        var scope = RewriteScope.Clip(draft.Editor.MakeClip()!);
        var line = ScopeRewritePlan.Make(draft.Editor.Project, scope, "Fix mistakes", "en", Envelope()).Lines[0];
        var response = new JsonArray(new JsonObject { ["line"] = line.Label, ["text"] = "WORD10 word11 clearer words word14", ["reason"] = "Clearer" });
        draft.Connector.Edits = response;
        using var session = draft.Open(scope);
        var send = RewriteAutoFixTests.ProposeAsync(session);
        if (!late) Assert.True(await send, session.Problem);
        else Assert.Single(draft.Connector.Requests);
        Assert.True(draft.Editor.Apply(new EditOperation.Correct("w10", "changed")));
        if (pending is not null)
        {
            pending.SetResult(new RawCompletion(null, new JsonObject { ["edits"] = response.DeepClone() }, "chosen", new StopKind.Complete(), null, "fake"));
            Assert.False(await send);
        }
        Assert.True(session.IsOpen);
        Assert.Contains("Nothing was applied, and no takes were paid for.", session.FooterStep.Line);
        if (late) session.Dispose();
        using var resumed = late ? draft.Open(scope) : null;
        draft.Editor.Undo();
        Assert.Contains("clearer words", (resumed ?? session).NewWords);
        Assert.Single(draft.Connector.Requests);
    }

    [Theory]
    [InlineData("word10 word11 word12 word13 word14", false)]
    [InlineData("WORD10 word11 word12 word13 word14", true)]
    public async Task EmptyOrFullyAppliedProposalLeavesNoDraft(string reply, bool apply)
    {
        using var draft = new DraftFixture(reply);
        using (var session = draft.Open())
        {
            Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
            if (apply)
                Assert.True(session.ApplyLocalChanges());
            else
                Assert.Empty(session.Review!.Diff.Hunks);
        }
        using var reopened = draft.Open();
        Assert.False(reopened.HasRestoredProposal);
        Assert.Single(draft.Connector.Requests);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task UndoOfClosedTextFinishBringsBackItsReview(bool anotherScopeOpen)
    {
        using var draft = new DraftFixture("WORD10 word11 word12 word13 word14");
        draft.Editor.SetCutEdgePaidRoot(draft.Root);
        var scope = draft.MakeClip();
        using var finished = draft.Open(scope);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(finished), finished.Problem);
        Assert.True(finished.ApplyLocalChanges());
        using var other = anotherScopeOpen ? draft.Open(RewriteScope.FullTake) : null;
        var announcements = new List<string>();
        draft.Editor.Announcement += (_, text) => announcements.Add(text);

        draft.Editor.Undo();

        Assert.Equal("word10", draft.Editor.DisplayText(draft.Editor.Words[10]));
        if (anotherScopeOpen)
        {
            Assert.True(other!.IsOpen);
            Assert.Single(draft.Editor.UnappliedRewrites);
        }
        else Assert.Contains("Rewrite is back on clip 1. Nothing was sent.", announcements);

        draft.Editor.Redo();

        Assert.Equal("WORD10", draft.Editor.DisplayText(draft.Editor.Words[10]));
        Assert.Empty(draft.Editor.UnappliedRewrites);
        Assert.Equal(anotherScopeOpen, other?.IsOpen == true);
    }

    [Fact]
    public async Task RedoClosesTheUnchangedReviewOpenedWithBringBack()
    {
        using var draft = new DraftFixture("WORD10 word11 word12 word13 word14");
        draft.Editor.SetCutEdgePaidRoot(draft.Root);
        var scope = draft.MakeClip();
        using var finished = draft.Open(scope);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(finished), finished.Problem);
        Assert.True(finished.ApplyLocalChanges());
        using (var other = draft.Open(RewriteScope.FullTake))
        {
            draft.Editor.Undo();
            Assert.True(other.IsOpen);
        }
        Assert.True(draft.Editor.BringBackRewrite(Assert.Single(draft.Editor.UnappliedRewrites)));
        using var reopened = draft.Open(scope);
        Assert.True(reopened.HasRestoredProposal);

        draft.Editor.Redo();

        Assert.False(reopened.IsOpen);
        Assert.Equal("WORD10", draft.Editor.DisplayText(draft.Editor.Words[10]));
        Assert.Empty(draft.Editor.UnappliedRewrites);
        Assert.Single(draft.Connector.Requests);
    }

    [Fact]
    public async Task UndoOfLeaveThemOutReopensReviewButOrdinaryUndoDoesNot()
    {
        const string reply = "WORD10 word11 hit word13 word14";
        using var draft = new DraftFixture(reply);
        draft.Editor.SetCutEdgePaidRoot(draft.Root);
        var scope = draft.MakeClip();
        var announcements = new List<string>();
        draft.Editor.Announcement += (_, text) => announcements.Add(text);
        draft.Editor.Select(10);
        Assert.True(draft.Editor.ApplyBatch([new EditOperation.Correct("w10", "manual")]));
        draft.Editor.Undo();
        Assert.DoesNotContain(announcements, text => text.StartsWith("Rewrite is back"));
        using var session = draft.Open(scope);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        session.StopWordingFit();
        session.AskToLeaveNewWords();
        Assert.True(session.ConfirmLeaveNewWords());

        draft.Editor.Undo();

        Assert.Equal("word10", draft.Editor.DisplayText(draft.Editor.Words[10]));
        Assert.Contains("Rewrite is back on clip 1. Nothing was sent.", announcements);
    }

    [Fact]
    public async Task RedoOfLeaveThemOutRestoresThePostFinishDraft()
    {
        using var draft = new DraftFixture("WORD10 word11 hit word13 word14");
        draft.Editor.SetCutEdgePaidRoot(draft.Root);
        var scope = draft.MakeClip();
        using var session = draft.Open(scope);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        session.StopWordingFit();
        session.AskToLeaveNewWords();
        Assert.True(session.ConfirmLeaveNewWords());
        var store = new SavedRewriteProposalStore(draft.Root, draft.Editor.Project.Id, scope, null, draft: true);
        var postFinish = Assert.IsType<SavedRewriteProposal>(store.Load(draft.Editor.Project, DateTimeOffset.UtcNow));

        draft.Editor.Undo();
        draft.Editor.Redo();

        Assert.Single(draft.Editor.UnappliedRewrites);
        var replay = Assert.IsType<SavedRewriteProposal>(store.Load(draft.Editor.Project, DateTimeOffset.UtcNow));
        Assert.Equal(postFinish.Changes.Select(change => change.Hunk.Kind), replay.Changes.Select(change => change.Hunk.Kind));
        Assert.Equal(postFinish.NewWords, replay.NewWords);
    }

    [Fact]
    public async Task RedoRestoresThePostFinishDraftWithItsClaudeReplies()
    {
        using var draft = new DraftFixture("WORD10 word11 hit word13 word14");
        draft.Editor.SetCutEdgePaidRoot(draft.Root);
        var scope = draft.MakeClip();
        using var session = draft.Open(scope);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        session.StopWordingFit();
        var ordinal = Array.FindIndex(session.Review!.Diff.Hunks.ToArray(), hunk => hunk.Kind == VoiceLabDiffHunkKind.Voice) + 1;
        session.ThreadBackend = (_, _) => Task.FromResult(new RewriteFollowupReply(["scored"], "A clearer verb.", ["Name the team"]));
        session.FocusChange(ordinal);
        await session.SendThreadAsync("Choose a clearer verb");
        session.AskToLeaveNewWords();
        Assert.True(session.ConfirmLeaveNewWords());
        var store = new SavedRewriteProposalStore(draft.Root, draft.Editor.Project.Id, scope, null, draft: true);
        var postFinish = Assert.IsType<SavedRewriteProposal>(store.Load(draft.Editor.Project, DateTimeOffset.UtcNow));
        Assert.Single(postFinish.PhraseThreads!);
        draft.Editor.Undo();
        var undoSnapshot = Assert.IsType<SavedRewriteProposal>(store.Load(draft.Editor.Project, DateTimeOffset.UtcNow));
        var nextSecond = undoSnapshot.SavedAt.AddSeconds(1) - DateTimeOffset.UtcNow;
        if (nextSecond > TimeSpan.Zero) await Task.Delay(nextSecond + TimeSpan.FromMilliseconds(20), TestContext.Current.CancellationToken);

        draft.Editor.Redo();

        var replay = Assert.IsType<SavedRewriteProposal>(store.Load(draft.Editor.Project, DateTimeOffset.UtcNow));
        Assert.Equal(postFinish.NewWords, replay.NewWords);
        Assert.Equal("A clearer verb.", Assert.Single(replay.PhraseThreads!).Versions[1].Note);
        Assert.Single(draft.Connector.Requests);
    }

    [Fact]
    public async Task UndoOfOlderFinishKeepsANewerDraftClosed()
    {
        using var draft = new DraftFixture("WORD10 word11 word12 word13 word14");
        draft.Editor.SetCutEdgePaidRoot(draft.Root);
        var scope = draft.MakeClip();
        using (var finished = draft.Open(scope))
        {
            Assert.True(await RewriteAutoFixTests.ProposeAsync(finished), finished.Problem);
            Assert.True(finished.ApplyLocalChanges());
        }
        var line = ScopeRewritePlan.Make(draft.Editor.Project, scope, "Fix mistakes", "en", Envelope()).Lines[0];
        draft.Connector.Edits = new(new JsonObject { ["line"] = line.Label, ["text"] = "WORD10 WORD11 word12 word13 word14", ["reason"] = "Clearer" });
        using (var newer = draft.Open(scope)) Assert.True(await RewriteAutoFixTests.ProposeAsync(newer), newer.Problem);
        var store = new SavedRewriteProposalStore(draft.Root, draft.Editor.Project.Id, scope, null, draft: true);
        var newest = Assert.IsType<SavedRewriteProposal>(store.Load(draft.Editor.Project, DateTimeOffset.UtcNow));
        var opened = false;
        draft.Editor.RewriteRestoredByUndo += _ => opened = true;

        draft.Editor.Undo();

        Assert.Equal("word10", draft.Editor.DisplayText(draft.Editor.Words[10]));
        Assert.False(opened);
        Assert.Single(draft.Editor.UnappliedRewrites);
        Assert.Equal(newest.DraftId, store.Load(draft.Editor.Project, DateTimeOffset.UtcNow, includeSetAside: true)?.DraftId);
    }

    [Fact]
    public async Task UndoOfTextFixesReopensTheEarlierReviewAfterLeavingNewWordsOut()
    {
        using var draft = new DraftFixture("WORD10 word11 hit word13 word14");
        draft.Editor.SetCutEdgePaidRoot(draft.Root);
        using var session = draft.Open(draft.MakeClip());
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        session.StopWordingFit();
        Assert.True(session.ApplyTextFixesOnly());
        Assert.True(session.IsOpen);
        Assert.Equal(0, session.TextFixCount);
        session.AskToLeaveNewWords();
        Assert.True(session.ConfirmLeaveNewWords());
        RewriteSession? reopened = null;
        draft.Editor.RewriteRestoredByUndo += restored => reopened = restored;

        draft.Editor.Undo();

        using var restored = Assert.IsType<RewriteSession>(reopened);
        Assert.Equal("word10", draft.Editor.DisplayText(draft.Editor.Words[10]));
        Assert.Equal(1, restored.TextFixCount);
        Assert.Contains("hit", restored.NewWords);
        Assert.Null(restored.LeaveNewWordsChoice);
        draft.Editor.Redo();
        Assert.False(restored.IsOpen);
        Assert.Single(draft.Editor.UnappliedRewrites);
    }

    [Fact]
    public async Task RedoKeepsTheReopenedReviewAfterANewDecision()
    {
        using var draft = new DraftFixture("WORD10 word11 word12 word13 word14");
        using var session = draft.Open(draft.MakeClip());
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        Assert.True(session.ApplyLocalChanges());
        RewriteSession? reopened = null;
        draft.Editor.RewriteRestoredByUndo += restored => reopened = restored;
        draft.Editor.Undo();
        using var restored = Assert.IsType<RewriteSession>(reopened);
        Assert.True(restored.KeepChange(1));

        draft.Editor.Redo();

        Assert.Equal("WORD10", draft.Editor.DisplayText(draft.Editor.Words[10]));
        Assert.True(restored.IsOpen);
        Assert.Equal(TranscriptChangeState.Kept, restored.ChangeStates[1]);
        Assert.Single(draft.Connector.Requests);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task UndoRestoresAIRepliesAndTheChosenAlternate(bool anotherScopeOpen)
    {
        using var draft = new DraftFixture("WORD10 word11 hit word13 word14");
        var scope = draft.MakeClip();
        using var session = draft.Open(scope);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        session.StopWordingFit();
        var ordinal = 1 + Assert.Single(session.Review!.Diff.Hunks.Select((hunk, index) => (hunk, index)),
            item => item.hunk.Kind == VoiceLabDiffHunkKind.Voice).index;
        var calls = 0;
        session.ThreadBackend = (_, _) =>
        {
            calls++;
            return Task.FromResult(new RewriteFollowupReply(["scored"], "A clearer verb.", ["Name the team"]));
        };
        session.FocusChange(ordinal);
        await session.SendThreadAsync("Choose a clearer verb");
        Assert.True(session.SwitchThreadVersion(-1));
        var before = Assert.IsType<RewriteThread>(session.ThreadFor(ordinal));
        Assert.Equal(0, before.Current);
        Assert.Equal(2, before.Versions.Count);
        session.AskToLeaveNewWords();
        Assert.True(session.ConfirmLeaveNewWords());
        using var other = anotherScopeOpen ? draft.Open(RewriteScope.FullTake) : null;
        RewriteSession? reopened = null;
        draft.Editor.RewriteRestoredByUndo += restored => reopened = restored;

        draft.Editor.Undo();

        using var restored = anotherScopeOpen ? draft.Open(scope) : Assert.IsType<RewriteSession>(reopened);
        var after = Assert.IsType<RewriteThread>(restored.ThreadFor(ordinal));
        Assert.Equal(before.Versions.ToArray(), after.Versions.ToArray());
        Assert.Equal(before.Current, after.Current);
        Assert.Equal(before.Turns.ToArray(), after.Turns.ToArray());
        Assert.Equal(before.NextSteps.ToArray(), after.NextSteps.ToArray());
        Assert.Equal(1, calls);
        Assert.Single(draft.Connector.Requests);
    }

    [Fact]
    public async Task UndoWithAnotherScopeOpenKeepsThePaidFinishSnapshotAvailable()
    {
        using var draft = new DraftFixture("WORD10 word11 word12 word13 word14");
        draft.Editor.SetCutEdgePaidRoot(draft.Root);
        var scope = draft.MakeClip();
        using var session = draft.Open(scope);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        var request = Guid.NewGuid();
        session.PaidTakeSaved(request, "voice", 0.04m);
        Assert.True(session.ApplyLocalChanges());
        using var other = draft.Open(RewriteScope.FullTake);

        draft.Editor.Undo();

        Assert.True(other.IsOpen);
        Assert.Single(draft.Editor.UnappliedRewrites);
        var store = new SavedRewriteProposalStore(draft.Root, draft.Editor.Project.Id, scope, null);
        Assert.Equal(request, Assert.Single(Assert.IsType<SavedRewriteProposal>(store.Load(draft.Editor.Project, DateTimeOffset.UtcNow)).PatchRequests));
        draft.Editor.Redo();
        Assert.Empty(draft.Editor.UnappliedRewrites);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    [InlineData(true, false, null, "today instead we ship uh the recorder.")]
    [InlineData(false, false, "Redo")]
    [InlineData(false, false, "Apply again")]
    public async Task WholeClipUseKeepsOnlyTheAutomaticallyUnavailableDraft(bool recovered, bool differentDraft,
        string? afterUndo = null, string? newerWording = null)
    {
        using var root = new DraftFixture();
        var fixture = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(Shared, "fixtures", "voice-lab", "whole-clip-revoice-project.voxclip")));
        var kept = Assert.Single(fixture.VoiceLab.WholeClipRevoices!);
        var voice = Assert.Single(fixture.VoiceLab.Voices!) with { Status = VoiceLabVoiceStatus.Active, ConsentRecordId = Guid.NewGuid().ToString("D") };
        var project = fixture with { Edits = fixture.Edits with { ActiveClipId = kept.ClipId },
            Media = fixture.Media with { Source = fixture.Media.Source with { Audio = new(48000, 1) } },
            VoiceLab = fixture.VoiceLab with { Segments = [], WholeClipRevoices = null, Voices = [voice] } };
        var editor = new EditorViewModel(project);
        var envelope = new AudioEnvelope(48000, .01, Enumerable.Repeat(.01f, 700).ToArray());
        var fake = new RecordingConnector { Rewrite = "today extra we ship uh the recorder." };
        var connector = new RewriteConnector(fake, "chosen", "Claude", "local", "");
        using var session = new RewriteSession(editor, 2, 7, envelope, connector);
        session.ConfigureSavedProposal(root.Root);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        Assert.Single(session.ChangeStates, pair => pair.Value == TranscriptChangeState.Excluded);
        session.StopWordingFit();
        Assert.True(session.GenerationIsCurrent, $"current voice inputs: {session.VoiceSpendCurrent}; timing fit locked: {session.WordingIsLocked}");
        using var runner = new DebugRewriteTakeRunner(Path.Combine(Shared, "fixtures/voice-lab/take-run-cases.json"));
        async Task PickVoice(RewriteSession review)
        {
            var generation = new RewriteGeneration(runner, async token => new([new(voice.ConsentRecordId, "Fixture voice")],
                (await runner.DiscoverAsync(token)).Models), (_, _, _, _) => Task.FromResult<VoiceLabTakeInput?>(null),
                _ => Task.FromResult(true), _ => Task.FromResult<decimal?>(null), () => review.GenerationIsCurrent);
            review.ConfigureGeneration(generation);
            await generation.DiscoverAsync();
            await generation.ChooseVoiceAsync(voice.ConsentRecordId);
            Assert.True(generation.VoiceId == voice.ConsentRecordId, generation.Problem);
        }
        await PickVoice(session);
        var paidPhrase = afterUndo == "Apply again" ? Guid.NewGuid() : (Guid?)null;
        if (paidPhrase is { } request) session.PaidTakeSaved(request, voice.ConsentRecordId, 0.01m);
        var selection = Assert.IsType<WholeClipSelection>(session.BuildWholeClipSelection(WholeClipIntent.Revoice));
        Assert.DoesNotContain("extra", selection.Recovery.Script);
        Assert.Contains("recorder", selection.Recovery.Script);
        var segment = fixture.VoiceLab.Segments[0];
        var candidate = segment.Candidates[segment.SelectedCandidateIndex];
        var recipe = candidate.Recipe!;
        const int rateScale = 48;
        static VoiceLabSeam ScaleSeam(VoiceLabSeam seam) => seam with {
            FadeSamples = seam.FadeSamples * rateScale, SourceHandleSamples = seam.SourceHandleSamples * rateScale };
        var video = VoiceLabLipsync.Base(recipe.Video) with {
            SourceStartSample = recipe.Video.SourceStartSample * rateScale, SourceEndSample = recipe.Video.SourceEndSample * rateScale,
            OutputSamples = recipe.Video.OutputSamples * rateScale };
        var scaledRecipe = recipe with { Video = video, Seams = new(ScaleSeam(recipe.Seams.In), ScaleSeam(recipe.Seams.Out)),
            Provenance = recipe.Provenance! with { ConsentRecordId = voice.ConsentRecordId },
            RoomTone = recipe.RoomTone! with { SourceStartSample = recipe.RoomTone.SourceStartSample * rateScale,
                SourceEndSample = recipe.RoomTone.SourceEndSample * rateScale },
            Chunks = recipe.Chunks.Select(chunk => chunk with { SourceStartSample = chunk.SourceStartSample * rateScale,
                SourceEndSample = chunk.SourceEndSample * rateScale }).ToArray() };
        var source = segment with { Id = Guid.NewGuid().ToString("D"), Provenance = scaledRecipe.Provenance,
            Candidates = [candidate with { Recipe = scaledRecipe }], SelectedCandidateIndex = 0 };
        var paid = WholeClipRevoiceDraft.Voice(selection.Edited, kept.ClipId, new([source], [], voice));
        var saved = new SavedWholeClipVoice(paid, [source.Id], 0m) { Recovery = selection.Recovery };
        var store = new SavedRewriteProposalStore(root.Root, project.Id, session.IdentityScope, session.IdentityClipId, draft: true);
        SavedRewriteProposal? replacement = null;
        if (recovered)
        {
            WholeClipVoiceCheckpoint.Keep(root.Root, saved);
            session.Dispose();
            if (differentDraft)
            {
                var previous = Assert.IsType<SavedRewriteProposal>(store.Load(editor.Project, DateTimeOffset.UtcNow));
                store.Save(previous with { DraftId = Guid.NewGuid() }, DateTimeOffset.UtcNow);
                replacement = store.Load(editor.Project, DateTimeOffset.UtcNow);
            }
            using var restored = new RewriteSession(editor, 2, 7, envelope, connector);
            Assert.True(restored.ConfigureSavedProposal(root.Root));
            if (newerWording is not null)
            {
                var previous = Assert.IsType<SavedRewriteProposal>(store.Load(editor.Project, DateTimeOffset.UtcNow));
                restored.Edit(newerWording);
                replacement = Assert.IsType<SavedRewriteProposal>(store.Load(editor.Project, DateTimeOffset.UtcNow));
                Assert.Equal(previous.DraftId, replacement.DraftId);
                Assert.Equal(newerWording, replacement.NewWords);
            }
            restored.ConfigureWholeClip((_, _, _) => throw new InvalidOperationException(),
                (id, key) => WholeClipVoiceCheckpoint.ReadNewestFirst(root.Root, id, key), _ => { }, (_, _, _, _) => Task.CompletedTask);
            await restored.RestoreWholeClipAsync();
            Assert.True(restored.WholeClipReviewCurrent, restored.WholeClipStatus);
            restored.ApplyWholeClip(voiceOnly: true);
            Assert.False(restored.IsOpen, editor.Notice);
        }
        else
        {
            session.KeepWholeClipVoice(selection, saved);
            Assert.True(session.WholeClipReviewCurrent);
            session.ApplyWholeClip(voiceOnly: true);
            Assert.False(session.IsOpen, editor.Notice);
        }

        if (replacement is not null)
        {
            Assert.Single(editor.Project.VoiceLab.Segments);
            Assert.True(SavedRewriteProposalStore.IsSameSnapshot(replacement,
                store.Load(editor.Project, DateTimeOffset.UtcNow, includeSetAside: true)));
            return;
        }
        if (afterUndo is not null)
        {
            RewriteSession? undone = null;
            editor.RewriteRestoredByUndo += restored => undone = restored;
            editor.Undo();
            using var restored = Assert.IsType<RewriteSession>(undone);
            Assert.NotNull(restored.WholeClipVoice);
            Assert.Contains("extra", restored.NewWords);
            Assert.Contains("recorder", restored.NewWords);
            if (afterUndo == "Redo") editor.Redo();
            else
            {
                store.Remove();
                await PickVoice(restored);
                Assert.True(restored.WholeClipReviewCurrent, restored.WholeClipStatus);
                restored.ApplyWholeClip(voiceOnly: true);
            }
            Assert.False(restored.IsOpen, editor.Notice);
        }
        if (paidPhrase is { } phrase)
        {
            var paidStore = new SavedRewriteProposalStore(root.Root, project.Id, session.IdentityScope, session.IdentityClipId);
            var paidReview = Assert.IsType<SavedRewriteProposal>(paidStore.Load(editor.Project, DateTimeOffset.UtcNow, includeSetAside: true));
            Assert.Contains(phrase, paidReview.PatchRequests);
        }
        using var reopened = new RewriteSession(editor, 2, 7, envelope, connector);
        reopened.ConfigureSavedProposal(root.Root);
        Assert.True(reopened.HasRestoredProposal);
        Assert.Contains("extra", reopened.NewWords);
        Assert.DoesNotContain("recorder", reopened.NewWords);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void UndoOfWholeClipUseRestoresThePaidReview(bool anotherScopeOpen)
    {
        var fixture = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(Shared, "fixtures", "voice-lab", "whole-clip-revoice-project.voxclip")));
        var kept = Assert.Single(fixture.VoiceLab.WholeClipRevoices!);
        var voice = Assert.Single(fixture.VoiceLab.Voices!) with { Status = VoiceLabVoiceStatus.Active };
        var project = fixture with { Edits = fixture.Edits with { ActiveClipId = kept.ClipId }, VoiceLab = fixture.VoiceLab with { Voices = [voice] } };
        var editor = new EditorViewModel(project);
        var scope = RewriteScope.Clip(kept.ClipId);
        using var session = new RewriteSession(editor, 0, editor.Words.Count - 1, null, null, scope: scope);
        var key = ProjectVoiceTakeIdentity.IdentityKey(editor.Project, scope, kept.ClipId);
        var recovery = new WholeClipVoiceRecovery(RewriteSession.WholeClipHash($"whole-clip-base/2\n{key}"), "paid", kept.ClipId, kept.ConsentRecordId, kept.Script);
        var segment = project.VoiceLab.Segments[0];
        var candidate = segment.Candidates[segment.SelectedCandidateIndex];
        var recipe = candidate.Recipe!;
        var source = segment with { Candidates = [candidate with { Recipe = recipe with { Video = VoiceLabLipsync.Base(recipe.Video) } }], SelectedCandidateIndex = 0 };
        var paid = WholeClipRevoiceDraft.Voice(project, kept.ClipId, new([source], [], voice));
        var saved = new SavedWholeClipVoice(paid, [source.Id], 0m) { Recovery = recovery };
        session.SelectWholeClipIntent(WholeClipIntent.Revoice);
        session.KeepWholeClipVoice(new(editor.Project, null, recovery, 0, []), saved);
        RewriteSession? reopened = null;
        editor.RewriteRestoredByUndo += restored => reopened = restored;
        Assert.True(session.WholeClipReviewCurrent);
        session.ApplyWholeClip(voiceOnly: true);
        Assert.False(session.IsOpen, editor.Notice);
        Assert.Single(editor.Project.VoiceLab.Segments);
        using var other = anotherScopeOpen ? new RewriteSession(editor, 0, editor.Words.Count - 1, null, null, scope: RewriteScope.FullTake) : null;

        editor.Undo();

        if (anotherScopeOpen)
        {
            Assert.True(other!.IsOpen);
            Assert.Null(reopened);
            var notice = Assert.Single(editor.UnappliedRewrites);
            other.Dispose();
            Assert.True(editor.TryReopenDeferredWholeClip(notice));
            Assert.Empty(editor.UnappliedRewrites);
        }
        using var restored = Assert.IsType<RewriteSession>(reopened);
        Assert.Equal(2, editor.Project.VoiceLab.Segments.Count);
        Assert.Same(saved, restored.WholeClipVoice);
        Assert.True(restored.WholeClipReviewCurrent);
        editor.Redo();
        Assert.False(restored.IsOpen);
        Assert.Single(editor.Project.VoiceLab.Segments);
    }

    [Theory]
    [InlineData("WORD10 word11 hit word13 word14", 14, "Apply 1 text fix", "\"hit\"")]
    [InlineData("WORD10 word11 hit word13 word14 word15 packed word17 WORD18", 18, "Apply 2 text fixes", "\"hit\", \"packed\"")]
    [InlineData("WORD10 word11 abcdefghijklmnopqrstuvwxyzabcdefghijklmnop word13 word14", 14, "Apply 1 text fix", "\"abcdefghijklmnopqrstuvwxyzabcdefghijklm…\"")]
    public async Task MixedProposalNamesTheTextFixesAndTheNewWords(string reply, int last, string title, string words)
    {
        using var draft = new DraftFixture(reply);
        using var session = draft.Open(last: last);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        session.StopWordingFit();
        Assert.Equal($"Claude's new words ({words}) need your voice and aren't applied yet.", session.FooterStep.Line);
        Assert.Equal(title, session.FooterStep.Title);
    }

    [Fact]
    public async Task MixedProposalWithVoiceAvailableKeepsTheVoiceStepFirst()
    {
        using var draft = new DraftFixture("WORD10 word11 hit word13 word14");
        using var session = draft.Open();
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        session.StopWordingFit();
        foreach (var blocked in session.BlockedVoiceHunks.ToArray()) Assert.True(session.PriceItAnyway(blocked.Ordinals[0]));
        RewriteAutoFixTests.Configure(session, new((_, _) => throw new InvalidOperationException("No take should be made")));

        Assert.True(session.HasPhrasesToPrice);
        Assert.Equal(RewriteFooterAction.None, session.FooterStep.Action);
        Assert.Equal("Get Price to hear the new words in your voice.", session.FooterStep.Line);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ApplyingMixedTextFixesKeepsTheProposalOpenAndUndoRestoresIt(bool usePanelUndo)
    {
        using var draft = new DraftFixture("WORD10 word11 hit word13 word14 word15 packed word17 WORD18");
        using var session = draft.Open(last: 18);
        var announcements = new List<string>();
        draft.Editor.Announcement += (_, text) => announcements.Add(text);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        session.StopWordingFit();

        Assert.True(session.ApplyTextFixesOnly());
        Assert.Equal("WORD10", draft.Editor.DisplayText(draft.Editor.Words[10]));
        Assert.Equal("WORD18", draft.Editor.DisplayText(draft.Editor.Words[18]));
        Assert.True(session.IsOpen);
        Assert.Equal(0, session.TextFixCount);
        Assert.Contains("hit", session.NewWords);
        Assert.Contains("packed", session.NewWords);
        Assert.Equal("2 text fixes applied. 2 phrases left: they need your voice.", session.TextFixesHeadline);
        Assert.Contains("2 text fixes applied. 2 phrases left: they need your voice.", announcements);

        Assert.True(session.CanUndoTextFixes);
        if (usePanelUndo) session.UndoTextFixes();
        else draft.Editor.Undo();
        Assert.Equal("word10", draft.Editor.DisplayText(draft.Editor.Words[10]));
        Assert.Equal("word18", draft.Editor.DisplayText(draft.Editor.Words[18]));
        Assert.True(session.IsOpen);
        Assert.Equal("Apply 2 text fixes", session.FooterStep.Title);
        Assert.Null(session.TextFixesHeadline);
        draft.Editor.Redo();
        Assert.Equal("WORD10", draft.Editor.DisplayText(draft.Editor.Words[10]));
        Assert.Equal("WORD18", draft.Editor.DisplayText(draft.Editor.Words[18]));
        Assert.True(session.IsOpen);
        Assert.NotNull(session.TextFixesHeadline);
        Assert.Single(draft.Connector.Requests);
    }

    [Fact]
    public async Task ApplyingTextFixesKeepsEveryTimingBlockedPhraseOpenWithItsReason()
    {
        const string longWording = "collaboratively reconsidering extraordinary circumstances internationally and comprehensively";
        using var draft = new DraftFixture($"WORD10 word11 {longWording} word13 word14 word15 {longWording} word17 WORD18");
        using var session = draft.Open(last: 18);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        session.StopWordingFit();
        RewriteAutoFixTests.Configure(session, new((_, _) => throw new InvalidOperationException("No take should be made")));
        Assert.Equal(2, session.BlockedVoiceHunks.Count);
        Assert.Empty(session.PricedVoiceHunks);
        Assert.Equal("Apply 2 text fixes", session.FooterStep.Title);
        Assert.Equal("Changes 2 and 3 need a shorter wording before takes.", session.FooterStep.Line);

        Assert.True(session.ApplyTextFixesOnly());
        Assert.True(session.IsOpen);
        Assert.Equal("2 text fixes applied. 2 phrases left: they need wording that fits.", session.TextFixesHeadline);
        Assert.Equal("Changes 1 and 2 need a shorter wording before takes.", session.FooterStep.Line);
        Assert.Equal("Ask for shorter", session.FooterStep.Title);
        Assert.Equal(new[] { 1, 2 }, session.BlockedVoiceHunks.SelectMany(hunk => hunk.Ordinals));
        Assert.All(session.BlockedVoiceHunks, hunk => Assert.True(hunk.Fit is { Fits: false, TooLong: true }));
        Assert.True(session.CanLeaveNewWords);
    }

    [Fact]
    public async Task RedoOfMixedTextFixesKeepsThePhraseLeftOutAfterUndo()
    {
        using var draft = new DraftFixture("WORD10 word11 hit word13 word14 word15 packed word17 WORD18");
        using var session = draft.Open(last: 18);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        session.StopWordingFit();
        Assert.True(session.ApplyTextFixesOnly());
        draft.Editor.Undo();
        var ordinal = Array.FindIndex(session.Review!.Diff.Hunks.ToArray(), hunk => hunk.NewTokens.Contains("packed")) + 1;
        Assert.True(session.SetChangeIncluded(ordinal, false));

        draft.Editor.Redo();

        Assert.True(session.IsOpen);
        Assert.Equal("WORD10", draft.Editor.DisplayText(draft.Editor.Words[10]));
        Assert.Equal("WORD18", draft.Editor.DisplayText(draft.Editor.Words[18]));
        var rebased = Array.FindIndex(session.Review!.Diff.Hunks.ToArray(), hunk => hunk.NewTokens.Contains("packed")) + 1;
        Assert.Equal(TranscriptChangeState.Excluded, session.ChangeStates[rebased]);
        Assert.Contains(session.IncludedHunks, hunk => hunk.NewTokens.Contains("hit"));
        Assert.Single(draft.Connector.Requests);
    }

    [Fact]
    public async Task ApplyingOneTextFixNamesTheOneRemainingPhrase()
    {
        using var draft = new DraftFixture("WORD10 word11 hit word13 word14");
        using var session = draft.Open();
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        session.StopWordingFit();

        Assert.True(session.ApplyTextFixesOnly());
        Assert.Equal("1 text fix applied. 1 phrase left: it needs your voice.", session.TextFixesHeadline);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task LeavingNewWordsOutSavesTheClipDraftWithoutAnotherRequest(bool applyTextFixesFirst)
    {
        const string reply = "WORD10 word11 hit word13 word14 word15 packed word17 WORD18";
        using var draft = new DraftFixture(reply);
        draft.Editor.Select(10);
        draft.Editor.Select(18, extend: true);
        var scope = RewriteScope.Clip(draft.Editor.MakeClip()!);
        var line = ScopeRewritePlan.Make(draft.Editor.Project, scope, "Fix mistakes", "en", Envelope()).Lines[0];
        draft.Connector.Edits = new(new JsonObject { ["line"] = line.Label, ["text"] = reply, ["reason"] = "Clearer" });
        var announcements = new List<string>();
        draft.Editor.Announcement += (_, text) => announcements.Add(text);

        using (var session = draft.Open(scope))
        {
            Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
            session.StopWordingFit();
            if (applyTextFixesFirst) Assert.True(session.ApplyTextFixesOnly());

            Assert.True(session.CanLeaveNewWords);
            session.AskToLeaveNewWords();
            var choice = Assert.IsType<RewriteLeaveNewWordsChoice>(session.LeaveNewWordsChoice);
            Assert.Equal("Leave “hit” and “packed” out?", choice.Title);
            Assert.Equal("You can bring them back from Rewrite on clip 1.", choice.Detail);
            session.DismissLeaveNewWords();
            Assert.Null(session.LeaveNewWordsChoice);
            Assert.True(session.IsOpen);
            Assert.Equal(applyTextFixesFirst ? 0 : 2, session.TextFixCount);
            Assert.Equal(applyTextFixesFirst ? "WORD10" : "word10", draft.Editor.DisplayText(draft.Editor.Words[10]));

            session.AskToLeaveNewWords();
            Assert.True(session.ConfirmLeaveNewWords());
            Assert.False(session.IsOpen);
        }

        Assert.Equal("WORD10", draft.Editor.DisplayText(draft.Editor.Words[10]));
        Assert.Equal("WORD18", draft.Editor.DisplayText(draft.Editor.Words[18]));
        Assert.Equal("Left Claude's new words out. Bring them back from Rewrite on clip 1.", announcements.Last());
        using var reopened = draft.Open(scope);
        Assert.True(reopened.HasRestoredProposal);
        Assert.Equal(0, reopened.TextFixCount);
        Assert.Contains("hit", reopened.NewWords);
        Assert.Contains("packed", reopened.NewWords);
        Assert.Single(draft.Connector.Requests);
        draft.Editor.Undo();
        Assert.Equal("word10", draft.Editor.DisplayText(draft.Editor.Words[10]));
        Assert.Equal("word18", draft.Editor.DisplayText(draft.Editor.Words[18]));
    }

    [Fact]
    public async Task LeavingThreePhrasesOutNamesEachOneAndTheSelectionScope()
    {
        using var draft = new DraftFixture("WORD10 word11 hit word13 word14 word15 packed word17 word18 word19 lifted word21 word22");
        using var session = draft.Open(last: 22);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        session.StopWordingFit();

        session.AskToLeaveNewWords();
        var choice = Assert.IsType<RewriteLeaveNewWordsChoice>(session.LeaveNewWordsChoice);
        Assert.Equal("Leave “hit”, “packed” and “lifted” out?", choice.Title);
        Assert.Equal("You can bring them back from Rewrite on these words.", choice.Detail);
    }

    [Fact]
    public async Task EditingTheClipShowsTheMacChangedCopyAndUndoRestoresTheProposal()
    {
        const string reply = "WORD10 word11 hit word13 word14";
        using var draft = new DraftFixture(reply);
        draft.Editor.Select(10);
        draft.Editor.Select(14, extend: true);
        var scope = RewriteScope.Clip(draft.Editor.MakeClip()!);
        var line = ScopeRewritePlan.Make(draft.Editor.Project, scope, "Fix mistakes", "en", Envelope()).Lines[0];
        draft.Connector.Edits = new(new JsonObject { ["line"] = line.Label, ["text"] = reply, ["reason"] = "Clearer" });
        using var session = draft.Open(scope);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        session.StopWordingFit();
        var footer = session.FooterStep;
        var words = session.NewWords;
        Assert.Equal("Apply 1 text fix", footer.Title);

        Assert.True(draft.Editor.Apply(new EditOperation.Correct("w13", "changed")));
        Assert.True(session.IsOpen);
        Assert.Equal("Clip 1 changed", session.ScopeChangedHeadline);
        Assert.Equal("You edited clip 1, so these changes may no longer fit. Nothing was applied, and no takes were paid for.", session.ScopeChangedBody);

        draft.Editor.Undo();
        Assert.True(session.IsOpen);
        Assert.Null(session.ScopeChangedHeadline);
        Assert.Equal(footer, session.FooterStep);
        Assert.Equal(words, session.NewWords);
        Assert.Single(draft.Connector.Requests);
    }

    private sealed class DraftFixture(string reply = "WORD10 word11 clearer words word14", TaskCompletionSource<RawCompletion>? pending = null) : IDisposable
    {
        private readonly DirectoryInfo root = Directory.CreateTempSubdirectory("voxclip-rewrite-");
        internal string Root => root.FullName;
        internal EditorViewModel Editor { get; } = RewritePanelTests.Editor();
        internal RecordingConnector Connector { get; } = new() { Rewrite = reply, Pending = pending, IgnoreCancellation = true };
        internal bool ConnectorCurrent { get; set; } = true;

        internal RewriteScope MakeClip()
        {
            Editor.Select(10);
            Editor.Select(14, extend: true);
            var scope = RewriteScope.Clip(Editor.MakeClip()!);
            var line = ScopeRewritePlan.Make(Editor.Project, scope, "Fix mistakes", "en", Envelope()).Lines[0];
            Connector.Edits = new(new JsonObject { ["line"] = line.Label, ["text"] = Connector.Rewrite, ["reason"] = "Clearer" });
            return scope;
        }

        internal RewriteSession Open(RewriteScope? scope = null, int last = 14)
        {
            var full = scope == RewriteScope.FullTake;
            var session = new RewriteSession(Editor, full ? 0 : 10, full ? Editor.Words.Count - 1 : last, Envelope(), new(Connector, "chosen", "Claude", "local", ""),
                connectorIsCurrent: () => ConnectorCurrent, scope: scope);
            session.ConfigureSavedProposal(root.FullName);
            return session;
        }

        public void Dispose() => root.Delete(true);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    [InlineData(null, true)]
    public async Task PaidTakesAndWordingProposalsFollowTheirOwnInputs(bool? activeEdge, bool paid)
    {
        var caseId = activeEdge == true ? "cut-edge-inside-clip" : "cut-edge-at-clip-edge";
        var row = VoiceTakeIdentityVectors.Rows("cases").Single(item => item["id"]!.GetValue<string>() == caseId);
        var changed = VoiceTakeIdentityVectors.Project(VoiceTakeIdentityVectors.Rows("base").Concat(row["set"]!.AsArray().Select(set => set!)));
        var original = changed with
        {
            Edits = changed.Edits with { CutEdges = changed.Edits.CutEdges!.Where(edge => edge.Key != (activeEdge == true ? "w5" : "w3")).ToDictionary() },
        };
        var (scope, _) = VoiceTakeIdentityVectors.Scope(row["scope"]!);
        var editor = new EditorViewModel(original);
        var line = ScopeRewritePlan.Make(original, scope, "Plainly", "en", Envelope()).Lines.Single(line => line.ItemIds.Contains("w5"));
        var wording = activeEdge == true ? "made uh the" : "today we made uh the";
        var connector = new RecordingConnector { Edits = new(new JsonObject { ["line"] = line.Label, ["text"] = wording, ["reason"] = "Plainly" }) };
        using var session = new RewriteSession(editor, 0, editor.Words.Count - 1, Envelope(), new(connector, "chosen", "Stub", "local", ""), scope: scope);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session), session.Problem);
        Assert.Contains(wording, session.NewWords);
        if (paid)
        {
            foreach (var blocked in session.BlockedVoiceHunks.ToArray()) Assert.True(session.PriceItAnyway(blocked.Ordinals[0]));
            Assert.True(session.PricedVoiceHunks.Count > 0, string.Join("; ", session.Review!.VoiceHunks.Select(hunk => hunk.Refusal ?? hunk.Fit?.ToString())));
            RewriteAutoFixTests.Configure(session, new RewriteAutoFixTests.Runner((_, _) => (RewriteAutoFixTests.Fit, RewriteAutoFixTests.Passed)));
            await session.DiscoverWindowsAsync();
            Assert.NotNull(session.PreparedBatch);
            session.MarkBatchEstimateShown(session.PreparedBatch);
            await session.GenerateWindowsAsync((_, _, _, _) => Task.FromResult(true), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
            Assert.True(session.HasPaidTakes && session.GenerationIsCurrent);
        }
        var windows = session.GenerationWindows.ToArray();
        var pricedHunks = session.PricedVoiceHunks.ToArray();
        var review = session.Review;
        Assert.NotNull(session.Prepared);
        session.MarkEstimateShown(session.Prepared);
        Assert.True(session.CanPropose);

        Assert.True(activeEdge.HasValue
            ? editor.ReplaceProject(changed, "Move cut edge")
            : editor.ReplaceProject(original with { Title = "New project title" }, "Rename project"));

        Assert.True(session.IsOpen);
        Assert.Equal(!activeEdge.HasValue, session.CanPropose);
        if (!paid)
        {
            Assert.Equal("Clip 1 changed", session.ScopeChangedHeadline);
            Assert.Empty(session.GenerationWindows);
            return;
        }
        Assert.True(session.HasPaidTakes);
        Assert.Equal(windows, session.GenerationWindows);
        Assert.Equal(pricedHunks, session.PricedVoiceHunks);
        Assert.Equal(activeEdge != true, session.VoiceSpendCurrent);
        Assert.Equal(activeEdge != true, session.GenerationIsCurrent);
        Assert.Same(editor.Project, session.Project);
        if (activeEdge.HasValue)
        {
            Assert.Empty(session.NewWords);
            Assert.Null(session.Review);
            editor.Undo();
            Assert.True(session.GenerationIsCurrent);
            Assert.Equal(windows, session.GenerationWindows);
        }
        Assert.Contains(wording, session.NewWords);
        Assert.Same(review, session.Review);
    }

    [Fact]
    public void FullTakeVoiceLetsYouSelectWholeTakeWithoutSendingAndExplainsUnavailableActions()
    {
        using var session = new RewriteSession(Editor(), 0, 1, Envelope(), null, scope: RewriteScope.FullTake);
        Assert.True(session.OffersWholeClip);
        Assert.Null(session.SelectedWholeClipIntent);
        session.SelectWholeClipIntent(WholeClipIntent.Revoice);
        Assert.Equal(WholeClipIntent.Revoice, session.SelectedWholeClipIntent);
        Assert.Null(session.WholeClipPrice);
        Assert.NotEmpty(session.WholeClipUseBlocked!);
        Assert.NotEmpty(session.WholeClipCompareBlocked!);
        Assert.Equal(new[] { WholeClipIntent.Revoice, WholeClipIntent.RedoVoice, WholeClipIntent.RedoLipSync }, Enum.GetValues<WholeClipIntent>());
    }

    [Fact]
    public void FalCleanupNoticeOnlyAppliesToTheKeyDeniedAndNotifiesOnce()
    {
        var notice = new FalCleanupNotice();
        var notifications = 0;
        notice.Changed += () => notifications++;
        const string fixtureKey = "fixture-fal-key";
        var fingerprint = VoxClip.Core.Services.VoiceLab.FalLipsyncProvider.KeyFingerprint(fixtureKey);
        Assert.False(notice.AppliesTo(fixtureKey));
        notice.MarkDenied(fingerprint);
        notice.MarkDenied(fingerprint);
        Assert.Equal(1, notifications);
        Assert.True(notice.AppliesTo(fixtureKey));
        Assert.False(notice.AppliesTo("fixture-replacement-key"));
        Assert.False(notice.AppliesTo(null));
    }

    [Theory]
    [InlineData(300)]
    [InlineData(320)]
    [InlineData(560)]
    public void InlineExpressionRowsWrapAndExposeKeyboardAndNarratorNames(int width)
    {
        var source = AppSource("Controls", "RewritePanel.Expressions.cs");
        Assert.Contains("new RichTextBlock { TextWrapping = TextWrapping.Wrap", source);
        Assert.Contains("IsTabStop = true", source);
        Assert.Contains("Remove {piece} from phrase {phraseNumber}", source);
        Assert.Contains("Add {definition.Tag} to phrase {phraseNumber}", source);
        Assert.Contains("AutomationProperties.SetName(button, name)", source);
        Assert.Contains("+ Expression", source);
        Assert.DoesNotContain("Multilingual v2 leaves tags out.", source);
        Assert.Contains("MaxWidth = 180", source);
        Assert.True(180 <= width - 32);
        Assert.DoesNotContain("ContentDialog", source);
        Assert.DoesNotContain("Flyout", source);
        var models = AppSource("Controls", "RewritePanel.cs");
        Assert.Contains("SpeechModelLabel = \"Eleven v4 · audio tags\"", models);
        Assert.Contains("\"Speech model: \" + SpeechModelLabel", models);
        Assert.DoesNotContain("ComboBox speechModel", models);
        Assert.DoesNotContain("Eleven v3 · audio tags", models);
    }

    [Fact]
    public void ExpressionRewordingAndRemovalKeepOrderedAnchors()
    {
        using var session = new RewriteSession(Editor(), 10, 12, Envelope(), null);
        session.Edit("Hello there word11 word12");
        Assert.True(session.AddExpression(1, "laughs", 2));
        Assert.True(session.EditChange(1, "Well Hello there now"));
        var hunk = Assert.Single(session.Review!.Diff.Hunks);
        Assert.Equal(4, Assert.Single(hunk.AudioTags).BeforeToken);
        Assert.Equal("Well Hello there now", string.Join(" ", hunk.NewTokens));
        Assert.DoesNotContain("laughs", session.NewWords);
        Assert.True(session.RemoveExpression(1, 0));
        Assert.Empty(Assert.Single(session.Review!.Diff.Hunks).AudioTags);
    }

    [Fact]
    public void PrepayFitActionsAreInlineAndFirstTakeIsNamedMakeTake()
    {
        var review = AppSource("Controls", "RewritePanel.Review.cs");
        Assert.Contains("Ask for shorter", review);
        Assert.Contains("Keep original words", review);
        Assert.Contains("Price it anyway", review);
        Assert.Contains("Make take", AppSource("ViewModels", "RewriteGeneration.cs"));
    }

    [Fact]
    public void UnusablePaidTakeHasInlineWordingRecovery()
    {
        var takes = AppSource("Controls", "RewritePanel.Takes.cs");
        Assert.Contains("Ask for shorter", takes);
        Assert.Contains("Keep original words", takes);
        Assert.Contains("Use surrounding sentence", takes);
    }

    [Fact]
    public async Task ShorterWordingIsAFreshTextOnlySendAndReplacesTheProposal()
    {
        var connector = new RecordingConnector { Rewrite = "straightforwardness word11 word12" };
        var consentCount = 0;
        using var session = new RewriteSession(Editor(), 10, 12, Envelope(), new(connector, "chosen", "Stub", "apiKey", ""),
            consent: _ => { consentCount++; return Task.FromResult(true); });
        await session.SetInstructionAsync("Keep my casual tone");
        var previous = session.Prepared!;
        session.MarkEstimateShown(previous);
        Assert.True(await session.ProposeAsync(previous, true));
        session.Edit("a very long phrase with far too many extra words for this tiny slot word11 word12");
        var blocked = Assert.Single(session.BlockedVoiceHunks);
        Assert.Empty(session.PricedVoiceHunks);
        Assert.Null(session.Review!.Summary);
        Assert.Equal("1 phrase needs a shorter wording.", session.FitFooter);
        var oldWords = session.NewWords;
        Assert.True(await session.PrepareShorterAsync());
        Assert.Single(connector.Requests);
        var prepared = session.Prepared!;
        Assert.False(await session.ProposeAsync(previous, true));
        Assert.False(await session.ProposeAsync(prepared, true));
        session.MarkEstimateShown(prepared);
        Assert.True(await session.ProposeAsync(prepared, true), session.Problem);
        Assert.Equal(2, consentCount);
        Assert.Equal(2, connector.Requests.Count);
        var sent = connector.Requests[^1];
        Assert.Contains("SHORTER WORDING FEEDBACK", sent.Instruction);
        Assert.Contains("Original words: word10", sent.Instruction);
        Assert.Contains("Proposed words: " + blocked.PatchText, sent.Instruction);
        Assert.Contains("Say it in fewer words; keep the other changes as they are.", sent.Instruction);
        Assert.Equal("straightforwardness word11 word12", session.NewWords);
        Assert.NotEqual(oldWords, session.NewWords);
        Assert.Empty(session.BlockedVoiceHunks);
        Assert.Equal("Nothing paid yet.", session.FitFooter);
        Assert.Equal("Get Price · 1 phrase", session.GetPriceTitle);
        Assert.Equal(2, session.ProposalRevision);
    }

    [Fact]
    public void PricingExcludesBlockedPhrasesUntilExplicitOverrideAndKeepOriginalExcludesTheChange()
    {
        var prices = VoiceLabPriceCatalog.Parse(File.ReadAllBytes(Path.Combine(Shared, "catalog", "voice-lab.json")));
        using var session = new RewriteSession(Editor(), 10, 18, Envelope(), null, prices: prices);
        session.Edit("a very long phrase with far too many extra words for this tiny slot word11 word12 word13 word14 word15 word16 word17 straightforwardness");
        Assert.Equal(2, session.Review!.VoiceHunks.Count);
        Assert.Single(session.PricedVoiceHunks);
        Assert.Equal(1, session.Review.Summary!.RevoicedPhrases);
        var fittingPrice = session.Review.Summary.CostEstimate!.Usd;
        Assert.True(session.PriceItAnyway(1));
        Assert.Equal(2, session.PricedVoiceHunks.Count);
        Assert.Empty(session.BlockedVoiceHunks);
        Assert.True(session.Review!.Summary!.CostEstimate!.Usd > fittingPrice);
        Assert.True(session.SetChangeIncluded(1, false));
        Assert.Single(session.PricedVoiceHunks);
        Assert.Equal(TranscriptChangeState.Excluded, session.ChangeStates[1]);
        Assert.True(session.SetChangeIncluded(1, true));
        Assert.Single(session.BlockedVoiceHunks);
        session.Edit("a different extremely long phrase with too many words for the slot word11 word12");
        Assert.Single(session.BlockedVoiceHunks);
    }

    [Fact]
    public void ASharedVoiceWindowKeepsItsOriginalChangeOrdinalsForOverridesAndPricing()
    {
        var words = Enumerable.Range(0, 320).Select(index => Word(index, "word" + index) with
            { Start = 1 + index * 0.25 + (index >= 10 ? 0.1 : 0) + (index >= 13 ? 0.1 : 0) + (index >= 16 ? 0.1 : 0),
                End = 1.23 + index * 0.25 + (index >= 10 ? 0.1 : 0) + (index >= 13 ? 0.1 : 0) + (index >= 16 ? 0.1 : 0) }).ToArray();
        using var session = new RewriteSession(Editor(words), 10, 15, Envelope(), null);
        session.Edit("a much longer replacement with many extra words that cannot possibly fit this tiny window even with its natural pauses shortened word11 word12 word13 word14 another long replacement with far too many words to fit this tiny window even after shortening all its pauses");
        Assert.Equal(2, session.Review!.Diff.Hunks.Count);
        var phrase = Assert.Single(session.Review.VoiceHunks);
        Assert.Equal(new[] { 1, 2 }, phrase.Ordinals);
        Assert.Single(session.BlockedVoiceHunks);
        Assert.True(session.PriceItAnyway(2));
        Assert.Single(session.PricedVoiceHunks);
        Assert.Equal(1, session.Review!.Summary!.RevoicedPhrases);
    }

    [Fact]
    public async Task TooShortPhrasesOfferSentenceRecoveryWithoutRequestingEvenShorterWords()
    {
        // Every take carries the provider's onset (ADR-R43): one letter is too short only for a slot of about two seconds.
        var words = Enumerable.Range(0, 45).Select(index => Word(index, "word" + index) with { Start = index * 2 + 1, End = index * 2 + 2.98 }).ToArray();
        var connector = new RecordingConnector();
        using var session = new RewriteSession(Editor(words), 10, 12, Envelope(), new(connector, "chosen", "Stub", "local", ""));
        await session.SetInstructionAsync("Plainly");
        session.Edit("z word11 word12");
        var phrase = Assert.Single(session.BlockedVoiceHunks);
        Assert.False(phrase.Fit!.TooLong);
        Assert.Equal("1 phrase needs wording that fits.", session.FitFooter);
        Assert.Equal("Too short for its slot. A take won't fit the video.", VoiceLabRewriteFit.TooShortCopy);
        Assert.False(await session.PrepareShorterAsync(1));
        Assert.False(session.ReviewSurroundingSentence(1));
        Assert.Equal(RewriteSession.SentenceUnavailable, session.SentenceProblem);
        Assert.DoesNotContain("send", connector.Calls);
    }

    [Fact]
    public void ReviewRateUsesCorrectedTranscriptWithoutCutWords()
    {
        var editor = Editor();
        editor.Apply(new EditOperation.SetWordCuts(["w0"], true));
        editor.Apply(new EditOperation.Correct("w1", "a substantially longer corrected word"));
        using var session = new RewriteSession(editor, 10, 12, Envelope(), null);
        session.Edit("Sunday word11 word12");
        var phrase = Assert.Single(session.Review!.VoiceHunks);
        var expected = VoiceLabRewriteFit.Estimate(phrase.PatchText!, VoiceLabRewriteFit.SpeakingRate(session.Transcript.Where(word => word.Id != "w0").ToArray()));
        Assert.Equal(expected, phrase.Fit!.EstimateSeconds * phrase.Fit.Pace, 9);
    }

    [Fact]
    public void ActiveClipUsesItsOwnSpeakingRateInsteadOfTheRestOfTheTake()
    {
        var words = Enumerable.Range(0, 80).Select(index => Word(index, "word" + index) with
            { End = index + 1 + (index is >= 10 and <= 20 ? 0.8 : 0.1) }).ToArray();
        var project = Editor(words).Project;
        var editor = new EditorViewModel(project with { Edits = project.Edits with
            { Clips = [new("timing-clip", "w10", "w20", "Timing", ClipOrigin.Manual, null, null, true)], ActiveClipId = "timing-clip" } });
        using var session = new RewriteSession(editor, 10, 12, Envelope(), null);
        session.Edit("Sunday word11 word12");
        var phrase = Assert.Single(session.Review!.VoiceHunks);
        var expected = VoiceLabRewriteFit.Estimate(phrase.PatchText!, VoiceLabRewriteFit.SpeakingRate(session.Transcript.Skip(10).Take(11).ToArray()));
        Assert.Equal(expected, phrase.Fit!.EstimateSeconds * phrase.Fit.Pace, 9);
    }

    [Fact]
    public async Task ShortPaidTakeUsesSentenceReviewWithoutSendingAnotherRewrite()
    {
        var connector = new RecordingConnector();
        using var session = new RewriteSession(Editor(), 10, 12, Envelope(), new(connector, "chosen", "Stub", "local", ""));
        await session.SetInstructionAsync("Plainly");
        session.Edit("straightforwardness word11 word12");
        Assert.Single(session.PricedVoiceHunks);
        Assert.False(session.ReviewSurroundingSentence(1));
        Assert.Equal(RewriteSession.SentenceUnavailable, session.SentenceProblem);
        Assert.Empty(connector.Requests);
    }

    [Fact]
    public async Task ScopedShorterSendUsesTheSameScopeAndReplacesItsHunks()
    {
        var editor = Editor();
        var scope = RewriteScope.FullTake;
        var plan = ScopeRewritePlan.Make(editor.Project, scope, "Plainly", "en", Envelope());
        var line = plan.Lines[0];
        const string longWords = "a much longer replacement with far too many extra words for the tiny slot";
        string Text(string replacement) => string.Join(" ", line.Items.Select((word, index) => index == 2 ? replacement : word.Text));
        JsonArray Edits(string replacement) => new(new JsonObject { ["line"] = line.Label, ["text"] = Text(replacement), ["reason"] = "Plainly" });
        var connector = new RecordingConnector { Edits = Edits(longWords) };
        using var session = new RewriteSession(editor, 0, 79, Envelope(), new(connector, "chosen", "Stub", "local", ""), scope: scope);
        await session.SetInstructionAsync("Plainly");
        var first = session.Prepared!; session.MarkEstimateShown(first);
        Assert.True(await session.ProposeAsync(first, true), session.Problem);
        Assert.Single(session.BlockedVoiceHunks);
        Assert.True(session.PriceItAnyway(1));
        connector.Edits = Edits("clear");
        Assert.True(await session.PrepareShorterAsync(1));
        var shorter = session.Prepared!; session.MarkEstimateShown(shorter);
        Assert.True(await session.ProposeAsync(shorter, true), session.Problem);
        Assert.Equal(connector.Requests[0].CachedBlock, connector.Requests[1].CachedBlock);
        Assert.Contains("SHORTER WORDING FEEDBACK", connector.Requests[1].Instruction);
        Assert.DoesNotContain(longWords, session.NewWords);
        Assert.Single(session.ScopeHunks!);
        Assert.Empty(session.ChangeStates);
        Assert.True(session.EditChange(1, longWords));
        Assert.Single(session.BlockedVoiceHunks);
    }

    [Theory]
    [InlineData("Claude Code")]
    [InlineData("Codex")]
    public async Task CliNetworkRecoveryKeepsWindowsCopyInline(string name)
    {
        var message = $"{name} couldn't reach its server from VoxClip. Check your network or proxy, then try again. Your edits are saved.";
        var failure = new LlmException(new(LlmErrorKind.CliNetworkUnreachable, VoxClipErrorCode.Offline, message, Reason: "ECONNREFUSED"));
        var fake = new RecordingConnector { Failure = failure };
        using var session = new RewriteSession(Editor(), 10, 12, Envelope(), new(fake, "chosen", name, "local", ""));
        await session.SetInstructionAsync("Plainly");
        var action = session.Prepared!;
        session.MarkEstimateShown(action);
        Assert.False(await session.ProposeAsync(action, true));
        Assert.Equal(message, session.Problem);
        Assert.DoesNotContain("Local Network", session.Problem, StringComparison.Ordinal);
        Assert.Equal(message, UiError.Message(failure, "Rewrite"));
        fake.Failure = null;
        var retry = session.Prepared!;
        session.MarkEstimateShown(retry);
        Assert.True(await session.ProposeAsync(retry, true));
        Assert.Empty(session.Problem);
    }

    [Theory]
    [InlineData("readonly")]
    [InlineData("leaving")]
    [InlineData("connector")]
    [InlineData("close")]
    public void EveryClosePathHandsPanelFocusOffBeforeRemoval(string path)
    {
        var editor = Editor();
        var current = true;
        using var session = new RewriteSession(editor, 10, 12, Envelope(), null, connectorIsCurrent: () => current);
        var closed = 0;
        session.Changed += (_, _) => { if (!session.IsOpen) closed++; };
        switch (path)
        {
            case "readonly": editor.SetMediaUnavailable(true); break;
            case "leaving": editor.BeginLeaving(); break;
            case "connector": current = false; session.SettingsChanged(true); break;
            default: session.Dispose(); break;
        }
        Assert.False(session.IsOpen);
        Assert.Equal(1, closed);
        Assert.True(FocusCycle.RestoreRewriteFocus(true, false, false));
        Assert.False(FocusCycle.RestoreRewriteFocus(false, false, false));
        Assert.False(FocusCycle.RestoreRewriteFocus(true, true, true));
        var page = AppSource("Pages", "EditorPage.xaml.cs");
        var handoff = page.IndexOf("FocusCycle.RestoreRewriteFocus", StringComparison.Ordinal);
        Assert.True(handoff >= 0 && handoff < page.IndexOf("rightContent.CloseRewrite()", handoff, StringComparison.Ordinal));
        Assert.Contains("InputState.DescendsFrom(FocusManager.GetFocusedElement(XamlRoot) as DependencyObject, panel)", page);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task CostConfirmationCancelsOnCloseOrRevisionWithoutSending(bool revise)
    {
        var fake = new RecordingConnector();
        using var session = new RewriteSession(Editor(), 10, 12, Envelope(), new(fake, "chosen", "Test", "local", ""));
        await session.SetInstructionAsync("Plainly");
        var action = session.Prepared!;
        session.MarkEstimateShown(action);
        CancellationToken observed = default;
        var waiting = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var pending = session.ConfirmCostAsync(action, token => { observed = token; return waiting.Task; });
        if (revise) session.Edit("changed"); else session.Dispose();
        Assert.True(observed.IsCancellationRequested);
        Assert.False(await pending);
        waiting.SetResult(true);
        Assert.DoesNotContain("send", fake.Calls);
        var panel = AppSource("Controls", "RewritePanel.cs");
        Assert.Contains("session.ConfirmCostAsync(action, async token =>", panel);
        Assert.Contains("using var pending = new InlineApproval", panel);
        Assert.Contains("ReferenceEquals(session.Prepared, action)", panel);
        Assert.DoesNotContain("Ui.ConfirmAsync", panel);
        Assert.Contains("private readonly Button cancel = new() { Content = \"Cancel\" }", AppSource("Controls", "InlineConfirmation.cs"));
    }

    [Fact]
    public void NarratorAnnouncesOnlyTransitionsAndEachArrivingProposal()
    {
        var announcements = new RewriteAnnouncements();
        Assert.Empty(announcements.Next(false, 0, "", ""));
        Assert.Equal(["AI request in progress"], announcements.Next(true, 0, "", ""));
        Assert.Empty(announcements.Next(true, 0, "", ""));
        Assert.Equal(["New words ready: 2 changes"], announcements.Next(false, 1, "", "2 changes"));
        Assert.Empty(announcements.Next(false, 1, "", "2 changes"));
        Assert.Equal(["Refused"], announcements.Next(false, 1, "Refused", ""));
        Assert.Empty(announcements.Next(false, 1, "Refused", ""));
        Assert.Empty(announcements.Next(false, 1, "", ""));
        Assert.Equal(new[] { "Refused" }, announcements.Next(false, 1, "Refused", ""));
        Assert.Equal(["New words ready: 2 changes"], announcements.Next(false, 2, "", "2 changes"));
        var panel = AppSource("Controls", "RewritePanel.cs");
        Assert.Contains("Ui.Announce(this, message, \"rewrite\", AutomationNotificationProcessing.All)", panel);
        Assert.DoesNotContain("LiveSetting", panel);
    }

    [Fact]
    public void RapidRewriteTransitionsQueueEveryDeduplicatedMessageInOrder()
    {
        var announcements = new RewriteAnnouncements();
        var emitted = new List<string>();
        emitted.AddRange(announcements.Next(true, 0, "", ""));
        emitted.AddRange(announcements.Next(false, 1, "", "2 changes"));
        emitted.AddRange(announcements.Next(false, 1, "Refused", ""));
        emitted.AddRange(announcements.Next(false, 1, "Refused", ""));
        Assert.Equal(["AI request in progress", "New words ready: 2 changes", "Refused"], emitted);
        Assert.Contains("Ui.Announce(this, message, \"rewrite\", AutomationNotificationProcessing.All)", AppSource("Controls", "RewritePanel.cs"));
        Assert.Contains("AutomationNotificationProcessing processing = AutomationNotificationProcessing.MostRecent", AppSource("Controls", "Ui.cs"));
        Assert.Contains("processing, text, activity", AppSource("Controls", "Ui.cs"));
    }

    [Fact]
    public void PanelHasOneOuterHairlineAndRefreshesAllOwnedBrushesAfterParenting()
    {
        var panel = AppSource("Controls", "RewritePanel.cs");
        Assert.DoesNotContain("BorderThickness = new(0, 1, 0, 0);", panel);
        Assert.Contains("ActualThemeChanged += (_, _) => RefreshBrushes()", panel);
        Assert.Contains("Ui.EffectsChanged += EffectsChanged", panel);
        Assert.Contains("Ui.EffectsChanged -= EffectsChanged", panel);
        Assert.Contains("foreach (var (target, property, key) in brushes) target.SetValue(property, Ui.ThemeBrush(this, key))", panel);
        var loaded = panel.IndexOf("Loaded +=", StringComparison.Ordinal);
        Assert.True(panel.IndexOf("RefreshBrushes();", loaded, StringComparison.Ordinal) > loaded);
        Assert.Contains("x:Name=\"CaptionsHost\"", AppSource("Pages", "EditorPage.xaml"));
    }

    [Theory]
    [InlineData("instruction", true, false, true, false)]
    [InlineData("proposed words", true, false, true, false)]
    [InlineData("correction", false, true, true, false)]
    [InlineData("footer", false, false, true, true)]
    [InlineData("elsewhere", false, false, false, false)]
    public void ReturnDefaultRespectsFocusedEditorsAndTheEnabledButton(string focus, bool textFocus, bool correctionOpen, bool enabled, bool expected)
    {
        Assert.NotEmpty(focus);
        Assert.Equal(expected, enabled && ShortcutPolicy.EditorMayHandle(textFocus, correctionOpen, false, false, true));
        var panel = AppSource("Controls", "RewritePanel.cs");
        Assert.Contains("apply.IsEnabled && apply.Visibility == Visibility.Visible &&", panel);
        Assert.Contains("ShortcutPolicy.EditorMayHandle(", panel);
        Assert.Contains("InputState.IsTextFocus(FocusManager.GetFocusedElement(XamlRoot)), correctionOpen()", panel);
        Assert.Contains("RewriteFooterAction.ApplyLocal or RewriteFooterAction.ApplyTextFixes => !session.Editor.Busy", AppSource("Controls", "RewritePanel.NextSteps.cs"));
        Assert.Contains("new RewritePanel(rewrite, () => Transcript.CorrectionOpen, owner)", AppSource("Pages", "EditorPage.xaml.cs"));
    }

    [Theory]
    [InlineData("word12", "Apply Cuts")]
    [InlineData("WORD10 word11 word12", "Apply Correction")]
    public void ReturnAppliesTheLabelledLocalDefaultWithoutAi(string text, string label)
    {
        var editor = Editor();
        using var session = new RewriteSession(editor, 10, 12, Envelope(), null);
        session.Edit(text);
        Assert.Equal(label, session.LocalAction);
        Assert.Equal(new RewriteFooterStep($"{label} needs no new audio.", label, RewriteFooterAction.ApplyLocal), session.FooterStep);
        Assert.True(session.ApplyLocalChanges());
        Assert.False(session.IsOpen);
        Assert.True(editor.CanUndo);
        editor.Undo();
        Assert.False(editor.CanUndo);
        var panel = AppSource("Controls", "RewritePanel.cs");
        Assert.Contains("args.Key == VirtualKey.Enter", panel);
        Assert.Contains("PreviewKeyDown += Escape", panel);
        Assert.Contains("RewriteFooterAction.ApplyLocal:", AppSource("Controls", "RewritePanel.NextSteps.cs"));
    }

    /// <summary>voice-lab.md §6.5.2: with the speaker check calibrated only for English, an Estonian project's voice row explains why no
    /// voice can be used, with no Create Your Voice… and no voice discovery, while no voice is listed.</summary>
    [Theory]
    [InlineData("et", true)]
    [InlineData("en", false)]
    public void VoiceRowExplainsWhenNoVoiceCouldBeListedInTheProjectLanguage(string language, bool unavailable)
    {
        EditorViewModel Project()
        {
            var project = Editor().Project;
            return new(project with { Transcript = project.Transcript! with { Language = language } });
        }
        using (var session = new RewriteSession(Project(), 10, 12, Envelope(), null, speakerCalibrated: calibrated => calibrated == "en"))
            Assert.Equal(unavailable, session.VoicesUnavailable);
        // A8 keeps the Windows check closed, so production counts no language as calibrated and keeps Create Your Voice….
        using (var production = new RewriteSession(Project(), 10, 12, Envelope(), null)) Assert.False(production.VoicesUnavailable);
        var panel = AppSource("Controls", "RewritePanel.cs");
        Assert.Contains("var unavailable = generation.Voices.Count == 0 && session.VoicesUnavailable;", panel);
        Assert.Contains("var hasPhrasesToPrice = session.HasPhrasesToPrice;", panel);
        Assert.Contains("discover.Visibility = unavailable || !hasPhrasesToPrice ? Visibility.Collapsed : Visibility.Visible;", panel);
        Assert.Contains("generate.Visibility = hasPhrasesToPrice ? Visibility.Visible : Visibility.Collapsed;", panel);
        Assert.Contains("noVoice.Visibility = !unavailable && generation.HasDiscovered && generation.Voices.Count == 0 ? Visibility.Visible : Visibility.Collapsed;", panel);
        Assert.Contains("languageUnavailable.Visibility = unavailable ? Visibility.Visible : Visibility.Collapsed;", panel);
        Assert.Contains("var unavailable = Small(VoiceLabCopy.LanguageUnavailable);", panel);
        Assert.Contains("AutomationProperties.SetAutomationId(unavailable, \"Rewrite.LanguageUnavailable\");", panel);
        Assert.Contains("SetName(unavailable, VoiceLabCopy.LanguageUnavailable);", panel);
    }

    /// <summary>Opening another Rewrite (the toolbar, the menu, a shell job, a tone) over the open one's paid takes used to retire them
    /// unasked (<c>OpenRewriteAsync</c> called <c>RetireRewrite()</c> first). It now asks in the open one, as closing does (Mac
    /// <c>askBeforeReplacing</c>): "Start a new Rewrite and discard 2 paid takes?" with Keep Working, the default, and Discard and
    /// Rewrite, which disposes them and runs the press again. The panel comes forward without ever being closed for a job; when it
    /// can't, the editor's notice says how to go on and nothing opens.</summary>
    [Fact]
    public void OpeningAnotherRewriteOverPaidTakesAsksFirst()
    {
        Assert.Equal("Start a new Rewrite and discard 1 paid take?", RewriteSession.CloseQuestion(1, newRewrite: true));
        Assert.Equal("Start a new Rewrite and discard 2 paid takes?", RewriteSession.CloseQuestion(2, newRewrite: true));
        Assert.Equal("Start a new Rewrite and discard the takes being made?", RewriteSession.CloseQuestion(0, newRewrite: true));
        Assert.Equal("Close Rewrite and discard 2 paid takes?", RewriteSession.CloseQuestion(2));
        var page = AppSource("Pages", "EditorPage.xaml.cs");
        var opening = page[page.IndexOf("private async Task OpenRewriteAsync", StringComparison.Ordinal)..page.IndexOf("private bool AskBeforeReplacingRewrite", StringComparison.Ordinal)];
        var ask = opening.IndexOf("if (AskBeforeReplacingRewrite(() => OpenRewriteAsync(insertion, instruction, wholeClipIntent, savedNotice))) return;", StringComparison.Ordinal);
        Assert.True(ask > 0 && ask < opening.IndexOf("RetireRewrite();", StringComparison.Ordinal), "the open Rewrite asks before anything is retired");
        var guard = page[page.IndexOf("private bool AskBeforeReplacingRewrite", StringComparison.Ordinal)..page.IndexOf("private void ShowRewriteSession", StringComparison.Ordinal)];
        Assert.Contains("rewrite is not { IsOpen: true, HoldsPaidWork: true } open", guard);
        Assert.Contains("rightContent.RevealRewrite(panel)", guard);
        Assert.Contains("panel.AskBeforeReplacing(() => RunAsync(replay, \"Rewrite\"))", guard);
        // The panel can't come forward while a job that stays holds the column: the notice names that job, the step that shows
        // Rewrite again. It used to say "Use or discard them in Rewrite" while Rewrite couldn't be seen.
        Assert.Contains("ViewModel.Notice = RewriteSession.ReplaceHeldNotice(rightContent?.HeldJobLabel);", guard);
        Assert.Equal("Finish or close Export to see Rewrite, then use or discard its paid takes before starting another. They are kept.",
            RewriteSession.ReplaceHeldNotice("Export"));
        Assert.Equal("Rewrite has paid takes you haven't used. Use or discard them in Rewrite before starting another. They are kept.",
            RewriteSession.ReplaceHeldNotice(null));
        Assert.DoesNotContain("RetireRewrite", guard);
        var tones = AppSource("Pages", "EditorPage.RewriteTones.cs");
        Assert.True(tones.IndexOf("if (AskBeforeReplacingRewrite(() => RewriteAsAsync(request))) return;", StringComparison.Ordinal)
            < tones.IndexOf("ViewModel.Select(words.First)", StringComparison.Ordinal), "a tone asks before it changes the selection");
        var panel = AppSource("Controls", "RewritePanel.cs");
        var replacing = panel[panel.IndexOf("internal void AskBeforeReplacing", StringComparison.Ordinal)..panel.IndexOf("private void KeepWorking", StringComparison.Ordinal)];
        Assert.Contains("RewriteSession.CloseQuestion(session.PaidTakeCount, newRewrite: replay is not null)", replacing);
        Assert.Contains("\"Discard and Rewrite\"", replacing);
        Assert.Contains("var keep = Ui.Button(\"Keep Working\", KeepWorking, accent: true);", replacing);
        Assert.Contains("keep.Focus(FocusState.Programmatic);", replacing);
        var column = AppSource("Controls", "RightColumn.cs");
        var reveal = column[column.IndexOf("internal bool RevealRewrite", StringComparison.Ordinal)..column.IndexOf("internal void CloseRewrite", StringComparison.Ordinal)];
        Assert.DoesNotContain("CloseForHost", reveal);
        Assert.DoesNotContain("Close()", reveal);
        Assert.Contains("internal string? HeldJobLabel => job?.JobLabel;", column);
    }

    private static string AppSource(string directory, string name) => File.ReadAllText(Path.Combine(Path.GetDirectoryName(Shared)!, "apps", "windows", "src", "VoxClip.WinUI", directory, name));

    private static string Shared => Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR")!;
    private static EditorViewModel Editor(params TimedWord[] words)
    {
        var project = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(Shared, "fixtures", "projects", "interview-take.voxclip")));
        if (words.Length == 0) words = Enumerable.Range(0, 80).Select(index => Word(index, "word" + index)).ToArray();
        project = project with { Transcript = project.Transcript! with { Words = words },
            Media = project.Media with { Source = project.Media.Source with { DurationSeconds = 100, Audio = new(48000, 1) } },
            Edits = project.Edits with { CutWordIds = [], CutPauseIds = [], Corrections = new Dictionary<string, string>(), Clips = [], ActiveClipId = null } };
        return new(project, now: () => new DateTimeOffset(2026, 10, 28, 0, 0, 0, TimeSpan.Zero));
    }
    private static TimedWord Word(int index, string text, WordKind kind = WordKind.Word) =>
        new("w" + index, text, kind, index + 1, index + 1.4, null, null, 1, null, TimingSource.Native);
    private static AudioEnvelope Envelope() => new(48000, 0.01, Enumerable.Repeat(0.01f, 10000).ToArray());

    [Fact]
    public void CaptionRegionOnlyFocusesAVisibleTileOrItsVisibleToggle()
    {
        var panel = File.ReadAllText(Path.Combine(Path.GetDirectoryName(Shared)!, "apps", "windows", "src", "VoxClip.WinUI", "Controls", "CaptionsPanel.cs"));
        Assert.Contains("gallery.IsEnabled && gallery.ActualHeight > 0", panel);
        Assert.Contains("gallery.ScrollIntoView(selected, ScrollIntoViewAlignment.Leading);", panel);
        Assert.Contains("gallery.ContainerFromItem(selected) is Control target", panel);
        Assert.Contains("CreatePeerForElement(target).IsOffscreen()", panel);
        Assert.Contains("if (enabled.IsEnabled) return enabled;", panel);
        Assert.Contains("FocusManager.FindFirstFocusableElement(fineTuneViewport)", panel);
        Assert.Contains("Read-only Captions has no enabled, visible F6 focus target.", panel);
    }

    [Fact]
    public void PanelUsesTheRightColumnFocusSlotAndExactControlNames()
    {
        var app = Path.Combine(Path.GetDirectoryName(Shared)!, "apps", "windows", "src", "VoxClip.WinUI");
        var panel = File.ReadAllText(Path.Combine(app, "Controls", "RewritePanel.cs"));
        var column = File.ReadAllText(Path.Combine(app, "Controls", "RightColumn.cs"));
        var page = File.ReadAllText(Path.Combine(app, "Pages", "EditorPage.xaml.cs"));
        Assert.Contains("SetName(close, \"Close Rewrite\")", panel);
        Assert.Contains("SetName(instruction, \"What should change?\")", panel);
        Assert.Contains("SetName(words, \"New words\")", panel);
        Assert.Contains("instruction.Focus(FocusState.Programmatic)", panel);
        Assert.Contains("VirtualKey.Escape", panel);
        var footer = File.ReadAllText(Path.Combine(app, "Controls", "RewritePanel.NextSteps.cs"));
        Assert.Contains("ReturnFocusOnClose = true", footer);
        Assert.Contains("ReturnFocusOnClose = session.ApplyLocalChanges()", footer);
        Assert.Contains("\"Rewrite\" => director.FocusTarget ?? selector", column);
        Assert.Contains("FocusManager.FindFirstFocusableElement(this)", AppSource("Controls", "DirectorPanel.cs"));
        Assert.Contains("case EditorFocusRegion.Stage:", page);
        Assert.Contains("rightContent?.FocusTarget", page);
        Assert.Contains("panel.ReturnFocusOnClose", page);
        Assert.Contains("FocusTranscript()", page);
#if DEBUG
        Assert.Contains("session.CanAcceptAll", footer);
#endif
        Assert.Contains("Content = \"Generate Takes\"", panel);
    }

    [Fact]
    public void LeavingOrLosingTheSourceClosesAndClearsThePassage()
    {
        var leaving = Editor();
        using var first = new RewriteSession(leaving, 10, 12, Envelope(), null);
        leaving.BeginLeaving();
        Assert.False(first.IsOpen);
        Assert.Equal(-1, leaving.RewriteStart);
        var missing = Editor();
        using var second = new RewriteSession(missing, 10, 12, Envelope(), null);
        missing.SetMediaUnavailable(true);
        Assert.False(second.IsOpen);
        Assert.Equal(-1, missing.RewriteEnd);
    }

    [Fact]
    public void ApplyCutsMatchesTheManualSavedProjectByteForByteAndUndoesOnce()
    {
        var edited = Editor();
        var manual = new EditorViewModel(edited.Project, now: () => new DateTimeOffset(2026, 10, 28, 0, 0, 0, TimeSpan.Zero));
        using var session = new RewriteSession(edited, 10, 12, null, null);
        session.Edit("word12");
        Assert.Equal("Apply Cuts", session.LocalAction);
        Assert.True(session.ApplyLocalChanges());
        Assert.False(session.IsOpen);
        Assert.True(manual.ApplyBatch([new EditOperation.SetWordCuts(["w10", "w11"], true)]));
        Assert.Equal(System.Text.Encoding.UTF8.GetBytes(ProjectSerialization.Serialize(manual.Project)),
            System.Text.Encoding.UTF8.GetBytes(ProjectSerialization.Serialize(edited.Project)));
        edited.Undo();
        Assert.Empty(edited.State!.CutWordIds);
        Assert.False(edited.CanUndo);
        edited.Redo();
        Assert.Equal(new[] { "w10", "w11" }, edited.State.CutWordIds.Order());
        Assert.False(session.ApplyLocalChanges());
    }

    [Fact]
    public void ApplyCorrectionUsesWholeItemTextsAndOneUndoStepWithoutAi()
    {
        var words = Enumerable.Range(0, 80).Select(index => Word(index, "word" + index)).ToArray();
        words[10] = Word(10, "Hello world"); words[11] = Word(11, "SUNDAY");
        var editor = Editor(words);
        var fake = new RecordingConnector();
        using var session = new RewriteSession(editor, 10, 11, null, new(fake, "chosen", "Test", "local", ""));
        session.Edit("hello WORLD, Sunday!");
        Assert.Equal("Apply Correction", session.LocalAction);
        Assert.True(session.ApplyLocalChanges());
        Assert.Equal("hello WORLD,", editor.State!.Corrections["w10"]);
        Assert.Equal("Sunday!", editor.State.Corrections["w11"]);
        Assert.Equal(words, editor.Words);
        Assert.Empty(fake.Calls);
        editor.Undo();
        Assert.Empty(editor.State.Corrections);
        Assert.False(editor.CanUndo);
    }

    [Fact]
    public void VoiceChangesCannotApplyLocallyAndScopedEditsSetThemAside()
    {
        var editor = Editor();
        using var session = new RewriteSession(editor, 10, 12, Envelope(), null);
        session.Edit("Sunday");
        Assert.Null(session.LocalAction);
        Assert.False(session.ApplyLocalChanges());
        editor.Apply(new EditOperation.SetWordCuts(["w11"], true));
        Assert.True(session.IsOpen);
        Assert.Null(session.Review);
        Assert.Equal("These words changed", session.ScopeChangedHeadline);
    }

    [Fact]
    public void LiveReviewUsesCoreMetersAndCompletePatchPricingForEachHunk()
    {
        var prices = VoiceLabPriceCatalog.Parse(File.ReadAllBytes(Path.Combine(Shared, "catalog", "voice-lab.json")));
        using var session = new RewriteSession(Editor(), 10, 18, Envelope(), null, prices: prices);
        session.Edit("straightforwardness word11 word12 word13 word14 word15 word16 word17 straightforwardness");
        var review = Assert.IsType<RewriteReview>(session.Review);
        Assert.Equal(2, review.VoiceHunks.Count);
        foreach (var hunk in review.VoiceHunks)
        {
            var window = Assert.IsType<VoiceLabWindow>(hunk.Window);
            var silence = VoiceLabWindowPlanner.LendableSilence(session.Project, session.Scope, window);
            var expected = VoiceLabFitMeter.Measure(hunk.PatchText!, window, silence.Incoming, silence.Outgoing,
                VoiceLabLengthBudget.Rate(session.Transcript).CharactersPerSecond, string.Join(" ", hunk.Hunk.NewTokens), true);
            Assert.Equal(expected, hunk.Meter);
            Assert.StartsWith("“" + string.Join(" ", hunk.Hunk.NewTokens) + "” · about ", hunk.Meter!.Copy);
        }
        var priced = session.PricedVoiceHunks;
        var summary = VoiceLabDiffSummary.Make(review.Diff with { Hunks = priced.Select(hunk => hunk.Hunk).ToArray() },
            priced.Select(hunk => hunk.Meter! with { EstimateSeconds = hunk.Fit!.EstimateSeconds }).ToArray(), prices,
            "eleven_v4", patchTexts: priced.Select(hunk => hunk.PatchText).ToArray());
        Assert.Equal(summary, review.Summary);
        Assert.NotNull(review.Summary!.CostEstimate!.Usd);
        session.Edit("Sunday word11 word12 word13 word14 word15 word16 word17 word18");
        Assert.Single(session.Review!.VoiceHunks);
        Assert.StartsWith("about ", session.Review.VoiceHunks[0].Meter!.Copy);
    }

    [Fact]
    public void MissingWindowsAndUnknownModelNeverInventAHeaderPrice()
    {
        var prices = VoiceLabPriceCatalog.Parse(File.ReadAllBytes(Path.Combine(Shared, "catalog", "voice-lab.json")));
        using var unavailable = new RewriteSession(Editor(), 10, 12, null, null, prices: prices);
        unavailable.Edit("Sunday word11 word12");
        Assert.Null(unavailable.Review!.Summary);
        Assert.All(unavailable.Review.VoiceHunks, hunk => { Assert.Null(hunk.Window); Assert.Null(hunk.PatchText); Assert.NotNull(hunk.Refusal); });
        var unpriced = VoiceLabPriceCatalog.Parse(System.Text.Encoding.UTF8.GetBytes(File.ReadAllText(Path.Combine(Shared, "catalog", "voice-lab.json"))
            .Replace("\"model\": \"eleven_v4\",", "\"model\": \"eleven_unpriced\",", StringComparison.Ordinal)));
        using var unknown = new RewriteSession(Editor(), 10, 12, Envelope(), null, prices: unpriced);
        unknown.Edit("straightforwardness word11 word12");
        Assert.Null(unknown.Review!.Summary!.CostEstimate!.Usd);
        Assert.DoesNotContain("$", unknown.Review.Summary.Copy);
        Assert.Equal("This change is too close to the end of the take to blend in. Re-record this sentence instead.",
            RewriteSession.Refusal(new VoiceLabGeometryException(VoiceLabGeometryErrorCode.SeamFadeOutsideTake) { TakeEdgeIsStart = false }));
    }

    [Fact]
    public void DiffLineIncludesAbsorbedLabelsBridgesAndTheSpokenDescription()
    {
        var words = Enumerable.Range(0, 80).Select(index => Word(index, "word" + index)).ToArray();
        words[10] = Word(10, "one"); words[18] = Word(18, "seven");
        using var session = new RewriteSession(Editor(words), 10, 18, Envelope(), null);
        session.Edit("on Sunday word11 word12 word13 word14 word15 word16 word17 five");
        Assert.Equal("one becomes on Sunday, seven becomes five", session.Review!.AccessibleDescription);
        Assert.Contains(session.Review.Runs, run => run.Text == "one" && run.Kind == RewriteDiffKind.Removed);
        Assert.Contains(session.Review.Runs, run => run.Text == "Sunday" && run.Kind == RewriteDiffKind.Inserted);
        session.Edit("on Sunday word11 word12 five word14 word15 word16 word17 seven");
        Assert.Contains(session.Review!.Runs, run => run.SourceId == "w11" && run.Kind == RewriteDiffKind.Bridge);
        words[11] = Word(11, "[laughter]", WordKind.Event);
        words[12] = Word(12, "[unlabeled speech]", WordKind.UnlabeledSpeech);
        using var absorbed = new RewriteSession(Editor(words), 10, 13, Envelope(), null);
        absorbed.Edit("Sunday");
        Assert.Contains(absorbed.Review!.Runs, run => run.Text == "[laughter]" && run.Kind == RewriteDiffKind.Removed);
        Assert.Contains(absorbed.Review.Runs, run => run.Text == "[unlabeled speech]" && run.Kind == RewriteDiffKind.Removed);
        Assert.Contains("[laughter] removed", absorbed.Review.AccessibleDescription);
        Assert.Contains("[unlabeled speech] removed", absorbed.Review.AccessibleDescription);
    }

    [Fact]
    public void PatchBudgetUsesTheWholeTranscriptAndUpdatesWithoutCalls()
    {
        var fake = new RecordingConnector();
        using var session = new RewriteSession(Editor(), 10, 29, Envelope(), new(fake, "chosen", "Test", "local", ""));
        session.Edit(string.Join(" ", Enumerable.Repeat("replacement", 20)));
        Assert.Equal(VoiceLabPatchBudgetFlag.ReRecordInstead, session.Review!.Budget.Flag);
        Assert.Equal(VoiceLabPatchBudget.DisabledCopy, session.Review.Budget.Copy);
        Assert.Equal(VoiceLabPatchBudget.Evaluate(session.Review.Diff, session.Transcript), session.Review.Budget);
        session.Edit("");
        Assert.Equal(VoiceLabPatchBudgetFlag.Allowed, session.Review!.Budget.Flag);
        Assert.Empty(fake.Calls);
    }

    [Fact]
    public async Task PanelProposalIsInertUntilTheDisplayedEstimateIsApproved()
    {
        var editor = Editor();
        var fake = new RecordingConnector();
        using var session = new RewriteSession(editor, 10, 12, Envelope(), new(fake, "chosen", "Test connector", "apiKey", ""),
            consent: _ => Task.FromResult(true));
        Assert.Equal("", editor.SelectionText);
        Assert.Equal("3 words at 0:11.0", session.Header);
        Assert.Equal("word10 word11 word12", session.NewWords);
        await session.SetInstructionAsync("Say it plainly");
        Assert.Equal("", session.Problem);
        var action = Assert.IsType<VoxClip.Core.Domain.VoiceLab.VoiceLabPreparedAction>(session.Prepared);
        Assert.False(session.CanPropose);
        Assert.False(await session.ProposeAsync(action, true));
        Assert.Empty(fake.Calls);
        session.MarkEstimateShown(action);
        Assert.True(session.CanPropose);
        Assert.False(await session.ProposeAsync(action, false));
        Assert.Empty(fake.Calls);
        Assert.True(await session.ProposeAsync(action, true));
        Assert.Equal("Better passage", session.NewWords);
        Assert.Equal(1, fake.Calls.Count(call => call == "send"));
        Assert.Equal("word10", editor.Words[10].Text);
        session.Edit("My own words");
        Assert.Equal("My own words", session.NewWords);
        session.Dispose();
        Assert.False(session.IsOpen);
        Assert.Equal(-1, editor.RewriteStart);
        Assert.False(await session.ProposeAsync(action, true));
    }

    [Fact]
    public async Task ChangedInstructionInvalidatesTheDisplayedAuthorizationWithoutDiscovery()
    {
        var fake = new RecordingConnector();
        using var session = new RewriteSession(Editor(), 10, 12, Envelope(), new(fake, "chosen", "Test", "local", ""));
        await session.SetInstructionAsync("First");
        var first = session.Prepared!;
        session.MarkEstimateShown(first);
        await session.SetInstructionAsync("Second");
        Assert.False(await session.ProposeAsync(first, true));
        Assert.Empty(fake.Calls);
        Assert.Equal("Runs on this PC. Nothing leaves it.", session.SendLine);
    }

    [Fact]
    public async Task FailedProposalKeepsItsInlineErrorAndLateProposalCannotReplaceTyping()
    {
        var failed = new RecordingConnector { Failure = new IOException("offline") };
        using var failure = new RewriteSession(Editor(), 10, 12, Envelope(), new(failed, "chosen", "Test", "apiKey", ""),
            consent: _ => Task.FromResult(true));
        await failure.SetInstructionAsync("First");
        var quote = failure.Prepared!;
        failure.MarkEstimateShown(quote);
        Assert.False(await failure.ProposeAsync(quote, true));
        Assert.NotEmpty(failure.Problem);
        Assert.DoesNotContain("offline", failure.Problem);
        failed.Failure = null;
        var retry = failure.Prepared!;
        failure.MarkEstimateShown(retry);
        Assert.True(await failure.ProposeAsync(retry, true));
        Assert.Empty(failure.Problem);
        var late = new RecordingConnector { Pending = new(TaskCreationOptions.RunContinuationsAsynchronously) };
        using var typing = new RewriteSession(Editor(), 10, 12, Envelope(), new(late, "chosen", "Test", "apiKey", ""),
            consent: _ => Task.FromResult(true));
        await typing.SetInstructionAsync("Second");
        var action = typing.Prepared!;
        typing.MarkEstimateShown(action);
        var pending = typing.ProposeAsync(action, true);
        Assert.Contains("send", late.Calls);
        typing.Edit("Keep my typing");
        late.Pending.SetResult(new(null, new JsonObject { ["rewrite"] = "Late answer" }, "chosen", new StopKind.Complete(), null, "fake"));
        Assert.False(await pending);
        Assert.Equal("Keep my typing", typing.NewWords);
    }

    [Fact]
    public async Task PersistingConsentDoesNotCloseTheUnchangedSession()
    {
        var fake = new RecordingConnector();
        RewriteSession? open = null;
        using var session = new RewriteSession(Editor(), 10, 12, Envelope(), new(fake, "chosen", "Test", "apiKey", ""),
            consent: _ => { open!.SettingsChanged(true); return Task.FromResult(true); }, connectorIsCurrent: () => true);
        open = session;
        await session.SetInstructionAsync("Plainly");
        var quote = session.Prepared!;
        session.MarkEstimateShown(quote);
        Assert.True(await session.ProposeAsync(quote, true));
        Assert.True(session.IsOpen);
        Assert.Single(fake.Calls, call => call == "send");
        session.SettingsChanged(false);
        Assert.True(session.IsOpen);
        Assert.Null(session.Generation);
    }

    [Theory]
    [InlineData("apiKey", false)]
    [InlineData("apiKey", true)]
    [InlineData("cli", false)]
    [InlineData("cli", true)]
    public async Task ConsentPrecedesAllDiscoveryAndOnlyAnApprovedProposalSends(string group, bool granted)
    {
        var fake = new RecordingConnector();
        var asked = 0;
        using var session = new RewriteSession(Editor(), 10, 12, Envelope(), new(fake, "chosen", "Test", group, ""),
            consent: _ => { Assert.Empty(fake.Calls); asked++; return Task.FromResult(granted); });
        await session.SetInstructionAsync("Plainly");
        if (group == "cli")
        {
            Assert.Null(session.Prepared);
            Assert.Contains("Check the connector's sign-in method", session.Problem);
            Assert.Equal(0, asked);
            Assert.Empty(fake.Calls);
            return;
        }
        var action = session.Prepared!;
        session.MarkEstimateShown(action);
        Assert.Equal(granted, await session.ProposeAsync(action, true));
        Assert.Equal(1, asked);
        Assert.Equal(granted ? 1 : 0, fake.Calls.Count(call => call == "send"));
        if (!granted) Assert.Empty(fake.Calls);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task RealRewriteProposalNeverSendsWhileConsentIsPendingOrCancelled(bool grant)
    {
        var fake = new RecordingConnector();
        var consent = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var session = new RewriteSession(Editor(), 10, 12, Envelope(), new(fake, "chosen", "Test", "apiKey", ""), consent: _ => consent.Task);
        await session.SetInstructionAsync("Plainly");
        var action = session.Prepared!;
        session.MarkEstimateShown(action);
        var pending = session.ProposeAsync(action, true);
        Assert.False(pending.IsCompleted);
        Assert.DoesNotContain("send", fake.Calls);
        consent.SetResult(grant);
        Assert.Equal(grant, await pending);
        Assert.Equal(grant ? 1 : 0, fake.Calls.Count(call => call == "send"));
    }

    [Theory]
    [InlineData("instruction")]
    [InlineData("words")]
    [InlineData("passage")]
    [InlineData("connector")]
    [InlineData("close")]
    public async Task ChangesDuringConsentNeverDiscoverOrSend(string change)
    {
        var fake = new RecordingConnector();
        var consent = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var currentConnector = true;
        var editor = Editor();
        using var session = new RewriteSession(editor, 10, 12, Envelope(), new(fake, "chosen", "Test", "apiKey", ""),
            consent: _ => consent.Task, connectorIsCurrent: () => currentConnector);
        await session.SetInstructionAsync("Plainly");
        var action = session.Prepared!;
        session.MarkEstimateShown(action);
        var proposing = session.ProposeAsync(action, true);
        Assert.False(await session.ProposeAsync(action, true));
        switch (change)
        {
            case "instruction": await session.SetInstructionAsync("Differently"); break;
            case "words": session.Edit("My typing"); break;
            case "passage": editor.Apply(new EditOperation.Correct("w10", "New passage")); break;
            case "connector": currentConnector = false; break;
            case "close": session.Dispose(); break;
        }
        consent.SetResult(true);
        Assert.False(await proposing);
        Assert.Empty(fake.Calls);
    }

    [Fact]
    public async Task LocalConnectorNeverAsksForConsentAndCloudFailsClosedWithoutIt()
    {
        foreach (var group in new[] { "local", "apiKey" })
        {
            var fake = new RecordingConnector();
            using var session = new RewriteSession(Editor(), 10, 12, Envelope(), new(fake, "chosen", "Test", group, ""));
            await session.SetInstructionAsync("Plainly");
            var action = session.Prepared!;
            session.MarkEstimateShown(action);
            Assert.Equal(group == "local", await session.ProposeAsync(action, true));
            if (group != "local") Assert.Empty(fake.Calls);
        }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task FindClipsAndRewriteShareOneRunInEitherStartOrder(bool rewriteFirst)
    {
        var editor = Editor();
        var fake = new RecordingConnector { Pending = new(TaskCreationOptions.RunContinuationsAsynchronously) };
        using var session = new RewriteSession(editor, 10, 12, Envelope(), new(fake, "chosen", "Test", "local", ""));
        await session.SetInstructionAsync("Plainly");
        var action = session.Prepared!;
        session.MarkEstimateShown(action);
        if (rewriteFirst)
        {
            var pending = session.ProposeAsync(action, true);
            Assert.True(editor.Busy);
            AssertFindEntries(editor, false, true);
            Assert.Null(editor.LlmRuns.TryAcquire());
            Assert.False(session.CanPropose);
            session.Dispose();
            Assert.False(await pending);
        }
        else
        {
            using (var findRun = editor.LlmRuns.TryAcquire())
            {
                Assert.NotNull(findRun);
                Assert.True(editor.Busy);
                AssertFindEntries(editor, false, true);
                Assert.False(session.CanPropose);
                Assert.False(await session.ProposeAsync(action, true));
                Assert.Empty(fake.Calls);
            }
            Assert.True(session.CanPropose);
        }
        Assert.False(editor.Busy);
        AssertFindEntries(editor, true, false);
        using var next = editor.LlmRuns.TryAcquire();
        Assert.NotNull(next);
        var source = Path.Combine(Path.GetDirectoryName(Shared)!, "apps", "windows", "src", "VoxClip.WinUI", "Controls", "FindClipsJob.cs");
        var find = File.ReadAllText(source);
        Assert.Contains("using var run = model.LlmRuns.TryAcquire()", find);
        Assert.True(find.IndexOf("model.LlmRuns.TryAcquire()", StringComparison.Ordinal) < find.IndexOf("await ChosenAsync()", find.IndexOf("private async Task FindAsync(", StringComparison.Ordinal), StringComparison.Ordinal));
    }

    private static void AssertFindEntries(EditorViewModel editor, bool enabled, bool busy)
    {
        Assert.Equal(enabled, editor.CanFindClips);
        var shell = new ShellViewModel { NoneFound = "No clips found.", Callout = new("Try again", "", "Retry") };
        shell.Update(editor, false, [], null);
        var action = shell.Rows.Single(row => row.Key == "action:find");
        Assert.Equal(enabled, action.IsEnabled);
        Assert.Equal(busy, action.IsLlmBusy);
        Assert.Equal(enabled, shell.Rows.Single(row => row.Kind == SidebarKind.NoneFound).Edits);
        Assert.Equal(enabled, shell.Rows.Single(row => row.Kind == SidebarKind.Callout).IsEnabled);
        var app = Path.Combine(Path.GetDirectoryName(Shared)!, "apps/windows/src/VoxClip.WinUI");
        var page = File.ReadAllText(Path.Combine(app, "Pages/EditorPage.xaml.cs"));
        var chat = new AgentChatViewModel(() => editor.Project, (_, _) => false)
        {
            WorkspaceEditor = editor,
            WorkspaceJobReason = _ => editor.CanFindClips ? null : "Wait for the current work to finish."
        };
        chat.Refresh();
        var chip = Assert.Single(chat.Chips, item => item.Id == "find-clips");
        Assert.Equal(enabled, chip.Enabled);
        Assert.Equal(enabled, chip.Reason is null);
        Assert.Contains("RewriteCommand.IsEnabled = ShellJobAvailable(ShellJob.Rewrite)", page);
        Assert.Contains("IsActive=\"{x:Bind IsLlmBusy, Mode=OneWay}\"", File.ReadAllText(Path.Combine(app, "MainWindow.xaml")));
    }

    [Fact]
    public async Task ClosingPendingConsentReleasesTheLeaseWithoutCompletingTheDialog()
    {
        var editor = Editor();
        var fake = new RecordingConnector();
        var dialog = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var session = new RewriteSession(editor, 10, 12, Envelope(), new(fake, "chosen", "Test", "apiKey", ""), consent: _ => dialog.Task);
        await session.SetInstructionAsync("Plainly");
        var action = session.Prepared!;
        session.MarkEstimateShown(action);
        var proposing = session.ProposeAsync(action, true);
        Assert.True(editor.Busy);
        session.Dispose();
        Assert.False(editor.Busy);
        using var next = editor.LlmRuns.TryAcquire();
        Assert.NotNull(next);
        Assert.False(await proposing.WaitAsync(TimeSpan.FromSeconds(2), TestContext.Current.CancellationToken));
        Assert.False(dialog.Task.IsCompleted);
        Assert.Empty(fake.Calls);
        Assert.True(editor.Busy);
    }

    [Fact]
    public async Task ClosingAfterDispatchHoldsTheLeaseUntilTheRequestActuallyStops()
    {
        var editor = Editor();
        var fake = new RecordingConnector { Pending = new(TaskCreationOptions.RunContinuationsAsynchronously), IgnoreCancellation = true };
        using var session = new RewriteSession(editor, 10, 12, Envelope(), new(fake, "chosen", "Test", "local", ""));
        await session.SetInstructionAsync("Plainly");
        var action = session.Prepared!;
        session.MarkEstimateShown(action);
        var proposing = session.ProposeAsync(action, true);
        Assert.Contains("send", fake.Calls);
        session.Dispose();
        Assert.True(editor.Busy);
        Assert.Null(editor.LlmRuns.TryAcquire());
        Assert.False(proposing.IsCompleted);
        fake.Pending.SetResult(new(null, new JsonObject { ["rewrite"] = "Late answer" }, "chosen", new StopKind.Complete(), null, "fake"));
        Assert.False(await proposing);
        Assert.False(editor.Busy);
        using var next = editor.LlmRuns.TryAcquire();
        Assert.NotNull(next);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ProposalSuccessAndFailureBothReleaseTheProjectRun(bool fail)
    {
        var editor = Editor();
        var fake = new RecordingConnector { Failure = fail ? new IOException("offline") : null };
        using var session = new RewriteSession(editor, 10, 12, Envelope(), new(fake, "chosen", "Test", "local", ""));
        await session.SetInstructionAsync("Plainly");
        var action = session.Prepared!;
        session.MarkEstimateShown(action);
        Assert.Equal(!fail, await session.ProposeAsync(action, true));
        Assert.False(editor.Busy);
        using var next = editor.LlmRuns.TryAcquire();
        Assert.NotNull(next);
    }

    [Fact]
    public async Task ProjectRunIsAtomicAndAConcurrentFindCancellationReleasesIt()
    {
        var runs = new ProjectLlmRuns();
        using var ready = new CountdownEvent(8);
        using var release = new ManualResetEventSlim();
        var winners = 0;
        var tasks = Enumerable.Range(0, 8).Select(_ => Task.Run(() =>
        {
            using var run = runs.TryAcquire();
            if (run is not null) Interlocked.Increment(ref winners);
            ready.Signal();
            release.Wait(TestContext.Current.CancellationToken);
        }, TestContext.Current.CancellationToken)).ToArray();
        try { Assert.True(ready.Wait(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken)); Assert.Equal(1, winners); }
        finally { release.Set(); await Task.WhenAll(tasks); }
        Assert.False(runs.IsBusy);
        using var cancellation = new CancellationTokenSource();
        async Task FindAsync()
        {
            using var run = runs.TryAcquire();
            Assert.NotNull(run);
            await Task.Delay(Timeout.Infinite, cancellation.Token);
        }
        var find = FindAsync();
        Assert.Null(runs.TryAcquire());
        cancellation.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => find);
        Assert.False(runs.IsBusy);
        using var resumed = runs.TryAcquire();
        Assert.NotNull(resumed);
    }

    [Theory]
    [InlineData("selection", false)]
    [InlineData("selection-away-and-back", false)]
    [InlineData("caret", false)]
    [InlineData("project", false)]
    [InlineData("outline", true)]
    [InlineData("unchanged", true)]
    public async Task DelayedOpeningNeverUsesAnOldSelectionOrCaret(string change, bool opens)
    {
        var editor = Editor();
        editor.Select(10); editor.Select(12, true);
        var opening = new RewriteOpening(editor, null);
        var loading = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        async Task<RewriteSession?> OpenAsync()
        {
            await loading.Task;
            return opening.IsCurrent ? new RewriteSession(editor, opening.First, opening.Last, Envelope(), null, opening.InsertionAfter) : null;
        }
        var pending = OpenAsync();
        switch (change)
        {
            case "selection": editor.Select(20); break;
            case "selection-away-and-back": editor.Select(20); editor.Select(10); editor.Select(12, true); break;
            case "caret": editor.RewriteCaretChanged(); break;
            case "project": editor.Apply(new EditOperation.Correct("w10", "changed")); break;
            case "outline": editor.SetRewriteRange(1, 2); break;
        }
        loading.SetResult();
        using var session = await pending;
        Assert.Equal(opens, session is not null);
        if (opens) Assert.Equal("word10 word11 word12", session!.NewWords);
        else Assert.Equal(-1, editor.RewriteStart);
        var app = Path.Combine(Path.GetDirectoryName(Shared)!, "apps", "windows", "src", "VoxClip.WinUI");
        Assert.Contains("opening == rewriteOpenRevision && passage.IsCurrent", File.ReadAllText(Path.Combine(app, "Pages", "EditorPage.xaml.cs")));
        Assert.Contains("model?.RewriteCaretChanged()", File.ReadAllText(Path.Combine(app, "Controls", "TranscriptView.InlineEditing.cs")));
    }

    [Fact]
    public async Task ALongSourceKeepsTheProposalCutsAndCorrectionsAndPreparesNewTakes()
    {
        static EditorViewModel Long(double seconds, int rate = 48_000)
        {
            var project = Editor().Project;
            return new(project with { Media = project.Media with { Source = project.Media.Source with { DurationSeconds = seconds, Audio = new(rate, 1) } } },
                now: () => new DateTimeOffset(2026, 10, 28, 0, 0, 0, TimeSpan.Zero));
        }
        // A 44-minute talk gets the AI proposal (none of it reads the source audio) and can apply its cuts.
        var editor = Long(2_640);
        var fake = new RecordingConnector { Rewrite = "word10 word12" };
        using var session = new RewriteSession(editor, 10, 12, Envelope(), new(fake, "chosen", "Test", "local", ""));
        await session.SetInstructionAsync("Plainly");
        Assert.Equal("", session.Problem);
        var action = Assert.IsType<VoxClip.Core.Domain.VoiceLab.VoiceLabPreparedAction>(session.Prepared);
        session.MarkEstimateShown(action);
        Assert.True(session.CanPropose);
        Assert.True(await session.ProposeAsync(action, true));
        Assert.Equal(1, fake.Calls.Count(call => call == "send"));
        Assert.Equal("", session.Problem);
        Assert.Equal("Apply Cuts", session.LocalAction);
        session.Edit("WORD10 word11 word12");
        Assert.Equal("Apply Correction", session.LocalAction);
        Assert.Equal("", session.Problem);
        // New words now prepare takes at any length, as on the Mac: the reader is asked for the regions of a 126,720,000-frame
        // track (the old cap refused anything over 30,000,000 frames, 10 min 25 s at 48 kHz, before decoding).
        session.Edit("much clearer words");
        if (session.BlockedVoiceHunks.Count > 0) Assert.True(session.PriceItAnyway(1));
        var hunk = Assert.Single(session.Review!.VoiceHunks);
        RewriteSourceRequest? request = null;
        var input = await session.GenerationInputAsync("voice", "model", 1, true, (value, _) =>
        {
            request = value;
            var excerpt = new VoiceLabSourceExcerpt(value.Frames, [new(value.Window.StartSample, new float[value.Window.EndSample - value.Window.StartSample])]);
            return Task.FromResult((excerpt, new AudioEnvelope(value.SampleRate, 0.01, new float[value.Frames / 480])));
        }, CancellationToken.None);
        Assert.NotNull(input); Assert.NotNull(request);
        Assert.Equal(126_720_000, request.Frames); Assert.Equal(48_000, request.SampleRate); Assert.Equal(hunk.Window, request.Window);
        Assert.Equal(126_720_000, input.Source.TotalFrames); Assert.Equal(264_000, input.SourceEnvelope.Rms.Count);
        Assert.Equal(hunk.PatchText, input.Text);
        session.Edit("word10 word12");
        Assert.True(session.ApplyLocalChanges());
        Assert.Contains("w11", editor.State!.CutWordIds);
        // An hour at 44.1 kHz reaches the reader too; nothing in the App refuses by length any more.
        using var hour = new RewriteSession(Long(3_600, 44_100), 10, 12, new(44_100, 0.01, Enumerable.Repeat(0.01f, 10_000).ToArray()), null);
        hour.Edit("much clearer words");
        if (hour.BlockedVoiceHunks.Count > 0) Assert.True(hour.PriceItAnyway(1));
        long? frames = null;
        await hour.GenerationInputAsync("voice", "model", 1, true, (value, _) =>
        {
            frames = value.Frames;
            return Task.FromResult((VoiceLabSourceExcerpt.Whole([0f]), new AudioEnvelope(value.SampleRate, 0.01, [])));
        }, CancellationToken.None);
        Assert.Equal(158_760_000, frames);
        Assert.Contains("RewriteSourceRequest.Reader(() => media?.Path ?? \"\", VoiceLabSourceAudio.RewriteSourceAsync)", AppSource("Pages", "EditorPage.xaml.cs"));
        var app = Path.Combine(Path.GetDirectoryName(Shared)!, "apps", "windows", "src", "VoxClip.WinUI");
        foreach (var file in Directory.EnumerateFiles(app, "*.cs", SearchOption.AllDirectories).Where(file => !file.Contains(Path.DirectorySeparatorChar + "obj" + Path.DirectorySeparatorChar)))
        {
            var text = File.ReadAllText(file);
            Assert.DoesNotContain("New takes work only", text);
            Assert.DoesNotContain("RewriteSourceLimit", text);
            Assert.DoesNotContain("ReadSourceAsync", text);
        }
    }

    internal sealed class RecordingConnector : ILlmConnector
    {
        internal List<string> Calls { get; } = [];
        internal List<LlmRequest> Requests { get; } = [];
        internal Exception? Failure { get; set; }
        internal TaskCompletionSource<RawCompletion>? Pending { get; set; }
        internal bool IgnoreCancellation { get; init; }
        internal string Rewrite { get; init; } = "Better passage";
        internal JsonArray? Edits { get; set; }
        public ConnectorId Id => ConnectorId.OpenAI;
        public Task<ConnectorStatus> GetStatusAsync(CancellationToken ct) { Calls.Add("status"); return Task.FromResult<ConnectorStatus>(new ConnectorStatus.Ready()); }
        public Task<IReadOnlyList<LlmModel>> GetModelsAsync(bool refresh, CancellationToken ct)
        { Calls.Add("models"); return Task.FromResult<IReadOnlyList<LlmModel>>([new("chosen", "Chosen", null, 32768, ModelSource.Discovered)]); }
        public Task<int?> GetContextTokensAsync(string model, CancellationToken ct) { Calls.Add("context"); return Task.FromResult<int?>(32768); }
        public Task<RawCompletion> SendAsync(LlmRequest request, string model, CancellationToken ct)
        {
            Calls.Add("send");
            Requests.Add(request);
            if (Failure is not null) return Task.FromException<RawCompletion>(Failure);
            return (IgnoreCancellation ? Pending?.Task : Pending?.Task.WaitAsync(ct)) ?? Task.FromResult(new RawCompletion(null,
                Edits is null ? new JsonObject { ["rewrite"] = Rewrite } : new JsonObject { ["edits"] = Edits.DeepClone() }, model, new StopKind.Complete(), null, "fake"));
        }
    }
    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    [InlineData(2)]
    [InlineData(3)]
    [InlineData(4)]
    public void EveryEntryRespectsTheReleaseGate(int entryIndex)
    {
        var entry = (RewriteEntry)entryIndex;
        Assert.Equal(entry == RewriteEntry.InsertWords ? RewriteEntryAction.Unavailable : RewriteEntryAction.OpenPassage,
            RewriteEntryPolicy.Resolve(entry, true, true, true, true, true, false));
        Assert.Equal(RewriteEntryAction.Unavailable, RewriteEntryPolicy.Resolve(entry, true, true, false, true, true, true));
    }

    [Fact]
    public void TextRewriteRemainsAvailableWithoutVoiceLabAndInsertionRemainsUnavailable()
    {
        foreach (var entry in Enum.GetValues<RewriteEntry>())
            Assert.Equal(entry == RewriteEntry.InsertWords ? RewriteEntryAction.Unavailable : RewriteEntryAction.OpenPassage,
                RewriteEntryPolicy.Resolve(entry, false, true, true, true, true, true));
        Assert.Equal(RewriteEntryAction.Unavailable, RewriteEntryPolicy.Resolve(RewriteEntry.InsertWords, true, true, true, true, false, true));
        Assert.True(RewriteEntryPolicy.BetweenWords([Word(0, "one"), Word(1, "two")], 0));
        Assert.False(RewriteEntryPolicy.BetweenWords([Word(0, "one"), Word(1, "[event]", WordKind.Event)], 0));
        Assert.False(RewriteEntryPolicy.BetweenWords([Word(0, "one")], 0));
    }

    [Fact]
    public async Task ApprovedFallbackCopyAndConnectorTitlesMatchDesign()
    {
        using var missing = new RewriteSession(Editor(), 10, 12, null, null);
        Assert.Equal("Choose a connector in Settings → Providers & Keys.", missing.SendLine);
        Assert.Equal("This change can't be placed in this take. Your edits are saved.",
            RewriteSession.Refusal(new VoiceLabGeometryException(VoiceLabGeometryErrorCode.InvalidInput)));
        Assert.Equal("This adds words where you said nothing, and the video has no time for them, so it stays as recorded. Your edits are saved.",
            RewriteSession.Refusal(new VoiceLabGeometryException(VoiceLabGeometryErrorCode.InsertionUnsupported)));
        foreach (var group in new[] { "local", "cli" })
        {
            using var session = new RewriteSession(Editor(), 10, 12, Envelope(), new(new RecordingConnector(), "chosen", "Test", group, "ChatGPT plan"));
            await session.SetInstructionAsync("Plainly");
            Assert.Equal(group == "local" ? "Rewrite · No charge" : "Rewrite", session.ProposalButton);
        }
        using var video = new RewriteSession(Editor(), 10, 12, null, new(new RecordingConnector(), "chosen", "Test", "local", ""));
        await video.SetInstructionAsync("Plainly");
        Assert.Equal("", video.Problem);
        Assert.NotNull(video.Prepared);
    }
}
#endif
