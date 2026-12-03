#if WIN_UI_TESTS
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinUi;

public sealed class SpokenRetakeReviewTests
{
    private static readonly string[] RetakeWords = ["Intro.", "discardedmarker", "cobalt", "lanterns—", "Cut", "this.", "cobalt", "lanterns", "keptmarker."];
    private static readonly string[] RetakeIds = ["word1", "word2", "word3", "word4", "word5"];

    [Fact]
    public async Task SwitchingToClaudeKeepsPendingRetakeCutsBeforeFindStarts()
    {
        var (project, transcript) = Take();
        var editor = new EditorViewModel(project, newVideoImport: true);
        var claude = new ClaudeModeTests.Claude { Settings = new(Mode: ClipsMode.Pick) };
        bool? reviewAtFind = null;
        editor.ClaudeMode.Services = claude.Services(editor) with
        {
            FindIfFree = () =>
            {
                reviewAtFind = editor.ShowsSpokenRetakeReview;
                return Task.FromResult<ClaudeModeBlocker?>(new ClaudeModeBlocker.FindAgain("Synthetic test"));
            }
        };
        editor.ArmClaudeMode();
        editor.SetTranscript(transcript);
        Assert.True(editor.ShowsSpokenRetakeReview);

        await editor.ChooseClipsModeAsync(ClipsMode.Claude);

        Assert.Equal(false, reviewAtFind);
        Assert.Null(editor.Project.PendingSpokenRetakes);
        Assert.Equal(RetakeIds, editor.Project.Edits.CutWordIds);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void SettingsKeepPendingSpokenRetakes(bool reopenedInClaudeMode)
    {
        var (project, transcript) = Take();
        var saved = project with
        {
            Transcript = transcript,
            Edits = project.Edits with { CutWordIds = RetakeIds },
            PendingSpokenRetakes = new(1, RetakeIds)
        };
        var claude = new ClaudeModeTests.Claude { Settings = new(Mode: reopenedInClaudeMode ? ClipsMode.Claude : ClipsMode.Pick) };
        var editor = new EditorViewModel(saved);
        editor.ClaudeMode.Services = claude.Services(editor);
        editor.KeepSpokenRetakesInClaudeMode();
        if (!reopenedInClaudeMode)
        {
            Assert.True(editor.ShowsSpokenRetakeReview);
            claude.Settings = claude.Settings with { Mode = ClipsMode.Claude };
            editor.KeepSpokenRetakesInClaudeMode();
        }

        Assert.True(editor.ClaudeModeOn);
        Assert.False(editor.ShowsSpokenRetakeReview);
        Assert.Null(editor.Project.PendingSpokenRetakes);
        Assert.Equal(RetakeIds, editor.Project.Edits.CutWordIds);
    }

    [Fact]
    public void FirstTranscriptAppliesOnceAndKeepLeavesOneNormalUndoStep()
    {
        var (project, transcript) = Take();
        var editor = new EditorViewModel(project, newVideoImport: true);
        IReadOnlyList<string>? cutsAtTranscribed = null;
        editor.Transcribed += (_, _) => cutsAtTranscribed = editor.Project.Edits.CutWordIds;

        editor.SetTranscript(transcript);

        Assert.Equal(RetakeIds, cutsAtTranscribed);
        Assert.Equal(transcript.Words, editor.Project.Transcript!.Words);
        Assert.Equal("Cut 1 spoken “cut this” retake", editor.SpokenRetakeReviewTitle);
        Assert.Equal("Cut spoken retakes", editor.UndoActionName);
        Assert.True(editor.CanUndoSpokenRetakes);

        var edited = editor.Project;
        editor.KeepSpokenRetakes();
        Assert.Null(editor.SpokenRetakeReviewTitle);
        Assert.Null(editor.Project.PendingSpokenRetakes);
        Assert.Equal(edited.Edits, editor.Project.Edits);
        editor.Undo();
        Assert.Empty(editor.Project.Edits.CutWordIds);
        Assert.False(editor.CanUndo);
        editor.Redo();
        Assert.Equal(RetakeIds, editor.Project.Edits.CutWordIds);
        editor.Undo();
        editor.SetTranscript(transcript with { RawKey = "second" });
        Assert.Empty(editor.Project.Edits.CutWordIds);
        Assert.Null(editor.SpokenRetakeReviewTitle);
    }

    [Fact]
    public void FirstTranscriptCanSelectivelyUndoWithoutRestoringOtherCutsOrCorrections()
    {
        var (project, transcript) = Take([.. RetakeWords, "Scratch", "that."]);
        var editor = new EditorViewModel(project, newVideoImport: true);

        editor.SetTranscript(transcript);

        Assert.Equal("Cut 2 spoken “cut this” retakes", editor.SpokenRetakeReviewTitle);
        Assert.Equal([.. RetakeIds, "word9", "word10"], editor.Project.Edits.CutWordIds);
        Assert.True(editor.Apply(new EditOperation.SetWordCuts(["word0"], true)));
        Assert.True(editor.Apply(new EditOperation.Correct("word8", "better ending.")));
        editor.SetMediaUnavailable(true);
        Assert.False(editor.CanUndoSpokenRetakes);
        Assert.Equal("The transcript isn’t editable right now.", editor.SpokenRetakeUndoReason);
        editor.UndoSpokenRetakes();
        Assert.NotNull(editor.SpokenRetakeReviewTitle);
        editor.SetMediaUnavailable(false);

        editor.UndoSpokenRetakes();

        Assert.Null(editor.SpokenRetakeReviewTitle);
        Assert.Equal(["word0"], editor.Project.Edits.CutWordIds);
        Assert.Equal("better ending.", editor.Project.Edits.Corrections["word8"]);
        Assert.Equal("Undo spoken retake cuts", editor.UndoActionName);
        editor.Undo();
        Assert.Equivalent((string[])["word0", .. RetakeIds, "word9", "word10"], editor.Project.Edits.CutWordIds, strict: true);
        Assert.Equal("better ending.", editor.Project.Edits.Corrections["word8"]);
    }

    [Fact]
    public void ReviewUndoDoesNotRestoreAManuallyRecutWord()
    {
        var (project, transcript) = Take();
        var editor = new EditorViewModel(project, newVideoImport: true);
        editor.SetTranscript(transcript);
        Assert.Contains("word5", editor.Project.Edits.CutWordIds);
        Assert.True(editor.Apply(new EditOperation.SetWordCuts(["word5"], false)));
        Assert.DoesNotContain("word5", editor.Project.Edits.CutWordIds);
        Assert.True(editor.Apply(new EditOperation.SetWordCuts(["word5"], true)));

        editor.UndoSpokenRetakes();

        Assert.Equal(["word5"], editor.Project.Edits.CutWordIds);
        Assert.False(editor.ShowsSpokenRetakeReview);
    }

    [Fact]
    public void GlobalUndoLeavesTheReviewVisibleWithoutReclaimingRedoneCuts()
    {
        var (project, transcript) = Take();
        var editor = new EditorViewModel(project, newVideoImport: true);
        editor.SetTranscript(transcript);

        editor.Undo();

        Assert.Equal("Cut 1 spoken “cut this” retake", editor.SpokenRetakeReviewTitle);
        Assert.False(editor.CanUndoSpokenRetakes);
        Assert.Equal("These cuts have already been undone.", editor.SpokenRetakeUndoReason);
        editor.UndoSpokenRetakes();
        Assert.False(editor.CanUndo);
        editor.Redo();
        Assert.Equal(RetakeIds, editor.Project.Edits.CutWordIds);
        Assert.False(editor.CanUndoSpokenRetakes);
        Assert.Equal("These cuts have already been undone.", editor.SpokenRetakeUndoReason);
        editor.SetTranscript(transcript with { RawKey = "replacement" });
        Assert.Null(editor.SpokenRetakeReviewTitle);
        Assert.False(editor.CanUndo);
    }

    [Fact]
    public void ReopensAndFirstTranscriptsWithoutCommandsDoNotCreateARetakeEdit()
    {
        var (project, transcript) = Take();
        var reopened = new EditorViewModel(project with { Transcript = transcript, Edits = project.Edits with { CutWordIds = RetakeIds } });
        Assert.Equal(RetakeIds, reopened.Project.Edits.CutWordIds);
        Assert.Null(reopened.SpokenRetakeReviewTitle);
        Assert.False(reopened.CanUndo);

        var reopenedUntranscribed = new EditorViewModel(project);
        reopenedUntranscribed.SetTranscript(transcript);
        Assert.Empty(reopenedUntranscribed.Project.Edits.CutWordIds);
        Assert.Null(reopenedUntranscribed.SpokenRetakeReviewTitle);

        var (cleanProject, cleanTranscript) = Take(["We", "cut", "costs."]);
        var cleanImport = new EditorViewModel(cleanProject, newVideoImport: true);
        cleanImport.SetTranscript(cleanTranscript);
        Assert.Null(cleanImport.SpokenRetakeReviewTitle);
        Assert.False(cleanImport.CanUndo);
        cleanImport.SetTranscript(transcript);
        Assert.Empty(cleanImport.Project.Edits.CutWordIds);
        Assert.Null(cleanImport.SpokenRetakeReviewTitle);
    }

    [Fact]
    public async Task ClaudeStartsWithConfirmedCutsAndDraftProjectionDoesNotChangeTheProject()
    {
        var (project, transcript) = Take();
        var (_, draft) = Take(prefix: "draft");
        var editor = new EditorViewModel(project, newVideoImport: true);
        var shared = FixtureLoader.SharedRoot;
        var catalog = LlmCatalog.Load(shared);
        var service = new ClipAutopilotService(new LlmRunner(new OfflineKeys(), catalog, new Redactor()), catalog, shared);
        LlmRequest? confirmed = null;
        editor.ClaudeMode.Services = new ClaudeModeTests.Claude().Services(editor) with
        {
            FindIfFree = () =>
            {
                confirmed = service.Request(editor.MakeStoryRequest(editor.State!.Transcript), ConnectorId.ClaudeCode);
                return Task.FromResult<ClaudeModeBlocker?>(null);
            }
        };
        editor.ArmClaudeMode();
        Task? continued = null;
        editor.Transcribed += (_, _) => continued = editor.ClaudeModeContinueAsync();

        var draftRequest = editor.MakeStoryRequest(draft);
        Assert.Equal(["draft1", "draft2", "draft3", "draft4", "draft5"], draftRequest.Edits.CutWordIds);
        AssertPromptOmitsRetake(service.Request(draftRequest, ConnectorId.ClaudeCode));
        Assert.Same(project, editor.Project);
        Assert.False(editor.CanUndo);

        editor.SetTranscript(transcript);
        await Assert.IsAssignableFrom<Task>(continued);

        Assert.Equal(RetakeIds, editor.Project.Edits.CutWordIds);
        Assert.Null(editor.SpokenRetakeReviewTitle);
        Assert.Equal("Cut spoken retakes", editor.UndoActionName);
        AssertPromptOmitsRetake(Assert.IsType<LlmRequest>(confirmed));
        Assert.True(editor.Apply(new EditOperation.AddClip(new("clip", "word0", "word8", "Synthetic clip", ClipOrigin.Manual, null, null, true))));
        AssertPromptOmitsRetake(service.Request(editor.MakeItRequest("clip")!, ConnectorId.ClaudeCode));

        var result = await HarnessTools.Call(HarnessTool.ReadTranscript, default(JsonElement), editor.Project, shared, ct: TestContext.Current.CancellationToken);
        var words = Assert.IsType<JsonArray>(result.Fields["words"]);
        Assert.Equal(transcript.Words.Count, words.Count);
        Assert.Equal("discardedmarker", words[1]!["text"]!.GetValue<string>());
        Assert.Equal("this.", words[5]!["text"]!.GetValue<string>());
        Assert.Equal(RetakeIds, words.Where(word => word!["cut"]!.GetValue<bool>()).Select(word => word!["id"]!.GetValue<string>()));
        Assert.Equal(6, words[6]!["index"]!.GetValue<int>());

        Assert.True(editor.Apply(new EditOperation.SetWordCuts(RetakeIds, false)));
        var retry = service.Request(editor.MakeStoryRequest(editor.State!.Transcript), ConnectorId.ClaudeCode);
        Assert.Contains("discardedmarker", retry.CachedBlock);
    }

    private static void AssertPromptOmitsRetake(LlmRequest request)
    {
        Assert.Contains("keptmarker.", request.CachedBlock);
        Assert.DoesNotContain("discardedmarker", request.CachedBlock);
        Assert.DoesNotContain("this.", request.CachedBlock);
    }

    private static (Project Project, Transcript Transcript) Take(string[]? text = null, string prefix = "word")
    {
        var seed = RewriteAutoFixTests.Editor().Project;
        var words = (text ?? RetakeWords).Select((word, index) => new TimedWord($"{prefix}{index}", word, WordKind.Word,
            index + 1, index + 1.4, null, null, null, null, TimingSource.Native)).ToArray();
        return (seed with { Transcript = null }, seed.Transcript! with { Words = words });
    }

    private sealed class OfflineKeys : IKeyProvider
    {
        public Task<string?> GetKeyAsync(string account, CancellationToken ct) => throw new InvalidOperationException("No request should be sent.");
    }
}
#endif
