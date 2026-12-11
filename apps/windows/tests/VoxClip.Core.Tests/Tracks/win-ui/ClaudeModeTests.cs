#if WIN_UI_TESTS
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.App.ViewModels;
using VoxClip.Core.Tests.Tracks.WinAi;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using Xunit;
using static VoxClip.Core.Tests.Tracks.WinUi.MakeItPostableTests;

namespace VoxClip.Core.Tests.Tracks.WinUi;

/// <summary>"✦ Claude does it all" on Windows (design §6.6, §6.7), twin of the Mac <c>ClaudeModeTests</c>: card A asks once and the
/// choice persists; a newly imported video, once transcribed, runs Find Clips and then Make top N postable with the per-video cap as
/// its budget, started only after the find task has ended; the cap stops the run until Continue approves exactly the shortfall;
/// card D exports every ready clip with its post text beside it. Stub services only: nothing is sent or paid.</summary>
public sealed class ClaudeModeTests
{
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task TargetedTranscriptionQuotesAndOnlyMergesApprovedSpots(bool paid)
    {
        var project = RewriteAutoFixTests.Editor().Project;
        TimedWord[] original = [new("spot", "", WordKind.UnlabeledSpeech, 1, 2, null, null, null, null, TimingSource.Native),
                                new("other", "", WordKind.UnlabeledSpeech, 3, 4, null, null, null, null, TimingSource.Native)];
        var transcript = project.Transcript! with { Engine = project.Transcript.Engine with { Id = paid ? TranscriptEngine.Elevenlabs : TranscriptEngine.Whispercpp }, Words = original };
        var editor = new EditorViewModel(project with { Transcript = transcript });
        using var vector = JsonDocument.Parse(File.ReadAllText(Path.Combine(Root, "fixtures", "editing", "speech-quality", "retranscribe-recovered.json")));
        var padding = vector.RootElement.GetProperty("input").GetProperty("spotPaddingSeconds").GetDouble();
        var requested = new List<double>();
        Task<IReadOnlyList<TimedWord>> Recognize(TranscriptionSpot spot, CancellationToken token)
        {
            requested.AddRange([spot.Start, spot.End]);
            return Task.FromResult<IReadOnlyList<TimedWord>>([original[0] with { Id = "new", Kind = WordKind.Word, Text = "orchard", Start = 1.2, End = 1.8 }]);
        }
        var ct = TestContext.Current.CancellationToken;
        await editor.TranscribeSpotsAsync(new HashSet<string> { "spot" }, false, Recognize, ct);
        var beforeApproval = requested.Count;
        if (paid) await editor.TranscribeSpotsAsync(new HashSet<string> { "spot" }, true, Recognize, ct);
        var words = editor.Project.Transcript!.Words;
        editor.Undo();
        Assert.Equal((paid ? "≈ $0.24" : "Free on this PC", paid ? 0 : 2, 2, 1 - padding, 2 + padding, "orchard", original[1], true),
            (editor.TranscriptionSpotPriceLabel(0.24m), beforeApproval, requested.Count, requested.FirstOrDefault(), requested.LastOrDefault(),
                words[0].Text, words[^1], editor.Project.Transcript!.Words.SequenceEqual(original)));
    }

    [Fact]
    public async Task TargetedRetryKeepsRecordingsLocalAndUndoesTogether()
    {
        var project = RewriteAutoFixTests.Editor().Project;
        var marker = new TimedWord("spot", "…", WordKind.UnlabeledSpeech, 1, 2, null, null, null, null, TimingSource.Native);
        var anchor = marker with { Id = "anchor", Text = "spring", Kind = WordKind.Word, Start = 3.000_001, End = 3.4 };
        var transcript = project.Transcript! with { Words = [marker, anchor], Engine = project.Transcript.Engine with { Id = TranscriptEngine.Whispercpp } };
        var companion = project.Media.Source with { ContentKey = new string('b', 64), AbsolutePath = "/synthetic/companion.mov" };
        project = project with { Transcript = transcript, Media = project.Media with { AdditionalSources = [companion] } };
        project = Assert.IsType<RecordingEditResult.Applied>(RecordingEdits.Apply(new RecordingEdit.AddSpokenSource(companion.ContentKey, transcript), project)).Project;
        var editor = new EditorViewModel(project);
        var requested = new List<string>();
        await editor.TranscribeSpotsAsync(null, false, (spot, _) =>
        {
            requested.Add(spot.Id);
            Assert.Equal((0.85, 2.15), (spot.Start, spot.End));
            return Task.FromResult<IReadOnlyList<TimedWord>>([anchor with { Text = spot.Id == "spot" ? "primary" : "companion", Start = 1.2, End = 1.8 }]);
        }, TestContext.Current.CancellationToken);
        var merged = editor.Project;
        Assert.Equal(["spot", "r2.spot"], requested);
        Assert.Equal(["primary", "spring"], merged.Transcript!.Words.Select(word => word.Text));
        Assert.Equal(["companion", "spring"], merged.Media.SpokenSources!.Single().Transcript.Words.Select(word => word.Text));
        Assert.Equal(anchor, merged.Media.SpokenSources!.Single().Transcript.Words[^1]);
        Assert.Equal(["spot", "anchor", "r2.spot", "r2.anchor"], ProjectClock.Build(merged).Words.Select(word => word.Id));
        _ = ProjectSerialization.Serialize(merged);
        editor.Undo();
        Assert.Equal(project.Transcript, editor.Project.Transcript);
        Assert.Equal(project.Media.SpokenSources, editor.Project.Media.SpokenSources);
        Assert.False(editor.CanUndo);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task PaidRetryAppliesOnlyMarkersStillInTheSameContext(bool onlyChangedSpot)
    {
        var project = RewriteAutoFixTests.Editor().Project;
        var marker = new TimedWord("first", "…", WordKind.UnlabeledSpeech, 1, 2, null, null, null, null, TimingSource.Native);
        var middle = marker with { Id = "middle", Text = "orchards", Kind = WordKind.Word, Start = 2.2, End = 2.5 };
        var second = marker with { Id = "second", Start = 3, End = 4 };
        var last = middle with { Id = "last", Text = "spring", Start = 4.2, End = 4.5 };
        var transcript = project.Transcript! with { Words = [marker, middle, second, last], Engine = project.Transcript.Engine with { Id = TranscriptEngine.Elevenlabs } };
        var editor = new EditorViewModel(project with { Transcript = transcript });
        var count = await editor.TranscribeSpotsAsync(onlyChangedSpot ? new HashSet<string> { "second" } : null, true, (spot, _) =>
        {
            if (spot.Id == "second")
                Assert.True(editor.ReplaceProject(editor.Project with
                {
                    Transcript = transcript with { Words = [marker, middle, second, last with { Id = "replacement" }] },
                    Edits = editor.Project.Edits with { CutWordIds = ["middle"] },
                }, "Edit during retry"));
            return Task.FromResult<IReadOnlyList<TimedWord>>([middle with { Text = "bloom", Start = spot.Start + 0.3, End = spot.End - 0.3 }]);
        }, TestContext.Current.CancellationToken);
        Assert.Equal(onlyChangedSpot ? 0 : 1, count);
        Assert.Equal((onlyChangedSpot ? "" : "Recovered words in 1 unclear spot. ") + "Some results weren’t applied because the transcript changed.", editor.Notice);
        Assert.Equal(onlyChangedSpot ? "…" : "bloom", editor.Project.Transcript!.Words[0].Text);
        Assert.True(editor.Project.Transcript!.Words[2].IsUnclearSpeech);
        Assert.Equal("replacement", editor.Project.Transcript!.Words[^1].Id);
        Assert.Equal(["middle"], editor.Project.Edits.CutWordIds);
    }

    [Theory]
    [InlineData("cut")]
    [InlineData("restore")]
    [InlineData("edge")]
    public async Task PaidRetryPreservesMarkerEditsMadeDuringRecognition(string edit)
    {
        var project = RewriteAutoFixTests.Editor().Project;
        var first = new TimedWord("first", "…", WordKind.UnlabeledSpeech, 1, 2, null, null, null, null, TimingSource.Native);
        var middle = first with { Id = "middle", Text = "orchards", Kind = WordKind.Word, Start = 2.2, End = 2.9 };
        var marker = first with { Id = "second", Start = 3, End = 4 };
        var last = middle with { Id = "last", Text = "spring", Start = 4.2, End = 4.5 };
        var transcript = project.Transcript! with { Words = [first, middle, marker, last], Engine = project.Transcript.Engine with { Id = TranscriptEngine.Elevenlabs } };
        var editor = new EditorViewModel(project with { Transcript = transcript, Edits = project.Edits with { CutWordIds = edit == "cut" ? [] : [marker.Id] } });
        var count = await editor.TranscribeSpotsAsync(null, true, (spot, _) =>
        {
            if (spot.Id == marker.Id)
                Assert.True(edit switch
                {
                    "cut" => editor.Apply(new EditOperation.CutSelection([marker.Id])),
                    "restore" => editor.Apply(new EditOperation.RestoreSelection([marker.Id])),
                    _ => editor.ReplaceProject(editor.Project with
                    {
                        Edits = editor.Project.Edits with { CutEdges = new Dictionary<string, double> { [marker.Id] = 2.95 } },
                    }, "Adjust marker cut edge"),
                });
            return Task.FromResult<IReadOnlyList<TimedWord>>([middle with { Text = "bloom", Start = spot.Start + 0.3, End = spot.End - 0.3 }]);
        }, TestContext.Current.CancellationToken);
        Assert.Equal(1, count);
        Assert.Equal("bloom", editor.Project.Transcript!.Words[0].Text);
        Assert.Equal(marker, editor.Project.Transcript.Words[2]);
        Assert.Equal(edit != "restore", editor.Project.Edits.CutWordIds.Contains(marker.Id));
        if (edit == "edge") Assert.Equal(2.95, editor.Project.Edits.CutEdges![marker.Id]);
        Assert.Equal("Recovered words in 1 unclear spot. Some results weren’t applied because the transcript changed.", editor.Notice);
    }

    [Fact]
    public async Task AppleSpeechSpotRetryRequiresAnExplicitWindowsEngine()
    {
        var project = RewriteAutoFixTests.Editor().Project;
        var marker = new TimedWord("spot", "…", WordKind.UnlabeledSpeech, 1, 2, null, null, null, null, TimingSource.Native);
        var transcript = project.Transcript! with { Words = [marker], Engine = project.Transcript.Engine with { Id = TranscriptEngine.AppleSpeech } };
        var editor = new EditorViewModel(project with { Transcript = transcript });
        var calls = 0;
        Task<IReadOnlyList<TimedWord>> Recognize(TranscriptionSpot spot, CancellationToken token)
        {
            calls++;
            return Task.FromResult<IReadOnlyList<TimedWord>>([marker with { Text = "orchard", Kind = WordKind.Word }]);
        }
        var title = editor.TranscriptionSpotsAction();
        var ct = TestContext.Current.CancellationToken;
        await editor.TranscribeSpotsAsync(null, true, Recognize, ct);
        Assert.Equal(("Transcribe these spots again · Apple Speech isn't available on Windows", 0), (title, calls));
        Assert.True(editor.SpotEngineUnavailable);
        Assert.Equal("Whisper · Free on this PC", editor.TranscriptionSpotsAction(choice: TranscriptEngine.Whispercpp));
        Assert.StartsWith("ElevenLabs · ", editor.TranscriptionSpotsAction(choice: TranscriptEngine.Elevenlabs));
        Assert.Contains("$", editor.TranscriptionSpotsAction(choice: TranscriptEngine.Elevenlabs));
        await editor.TranscribeSpotsAsync(null, false, Recognize, ct, TranscriptEngine.Elevenlabs);
        Assert.Equal(0, calls);
        Assert.Equal(1, await editor.TranscribeSpotsAsync(null, false, Recognize, ct, TranscriptEngine.Whispercpp));
        Assert.Equal(1, calls);
        Assert.Equal(TranscriptEngine.AppleSpeech, editor.Project.Transcript!.Engine.Id);
    }

    [Fact]
    public void PaidSpotRetryShowsAQuoteUntilConfirmedOrCancelled()
    {
        var project = RewriteAutoFixTests.Editor().Project;
        var marker = new TimedWord("spot", "…", WordKind.UnlabeledSpeech, 1, 2, null, null, null, null, TimingSource.Native);
        var transcript = project.Transcript! with { Words = [marker, marker with { Id = "other", Start = 3, End = 4 }] };
        var editor = new EditorViewModel(project with { Transcript = transcript });
        var spots = editor.TranscriptionSpots(new HashSet<string>(StringComparer.Ordinal) { marker.Id });
        var quote = editor.EstimateTranscriptionSpots(spots, TranscriptEngine.Elevenlabs);

        Assert.Null(editor.ConfirmPaidSpotRetry());
        Assert.True(editor.OfferPaidSpotRetry(spots));
        Assert.True(editor.HasPaidSpotRetry);
        Assert.Contains("Only these unclear spots", editor.PaidSpotRetryMessage, StringComparison.Ordinal);
        Assert.Contains("$", editor.PaidSpotRetryMessage, StringComparison.Ordinal);
        Assert.False(editor.Busy);
        editor.CancelPaidSpotRetry();
        Assert.Null(editor.PaidSpotRetryMessage);
        Assert.False(editor.HasPaidSpotRetry);
        Assert.Null(editor.ConfirmPaidSpotRetry());

        Assert.True(editor.OfferPaidSpotRetry(spots));
        var confirmed = Assert.IsType<EditorViewModel.PaidSpotRetry>(editor.ConfirmPaidSpotRetry());
        Assert.Equal(marker.Id, Assert.Single(confirmed.Ids));
        Assert.Equal(quote, confirmed.Quote);
        Assert.Null(editor.PaidSpotRetryMessage);
        Assert.Null(editor.ConfirmPaidSpotRetry());

        Assert.True(editor.OfferPaidSpotRetry(spots));
        Assert.True(editor.Apply(new EditOperation.CutSelection([marker.Id])));
        Assert.Null(editor.ConfirmPaidSpotRetry());
        Assert.Null(editor.PaidSpotRetryMessage);
    }

    /// <summary>In-memory settings and a stub Find Clips that adds four suggestions once its gate opens.</summary>
    internal sealed class Claude
    {
        internal ClipsAutopilotSettings Settings { get; set; } = new(ClipsMode.Claude, 3, 2);
        internal int Saves { get; private set; }
        internal bool Finding { get; private set; }
        internal string? Problem { get; set; }
        internal List<ClaudeModeBlocker> Fixes { get; } = [];
        internal ClaudeModeBlocker? Blocker { get; set; }
        internal TaskCompletionSource Gate { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);
        internal int Finds { get; private set; }
        internal Queue<LlmErrorKind> Failures { get; } = new();
        internal List<double> RetrySeconds { get; } = [];
        private LlmErrorKind? failure;
        /// <summary>The scores of the suggestions the find adds, by start word (0, 20, 40, 60); empty finds nothing.</summary>
        internal int[] Scores { get; set; } = [4, 9, 7, 8];

        internal ClaudeModeServices Services(EditorViewModel editor) => new(
            () => Settings,
            value => { Settings = value; Saves++; return Task.CompletedTask; },
            () => Finding,
            () => Problem,
            () =>
            {
                if (Blocker is { } blocker) return Task.FromResult<ClaudeModeBlocker?>(blocker);
                Finds++;
                Finding = true;
                editor.ClaudeModeFindStarted(FindAsync(editor));
                return Task.FromResult<ClaudeModeBlocker?>(null);
            },
            Fixes.Add)
        {
            FindErrorKind = () => failure,
            WaitForRetry = delay => { RetrySeconds.Add(delay.TotalSeconds); return Task.CompletedTask; }
        };

        private async Task FindAsync(EditorViewModel editor)
        {
            await Gate.Task;
            if (Failures.TryDequeue(out var error))
            {
                failure = error;
                Problem = error switch
                {
                    LlmErrorKind.ModelNotFound => "Claude Code doesn't offer missing-model to this account.",
                    LlmErrorKind.CliSignedOut => "Claude Code isn't signed in.",
                    LlmErrorKind.QuotaExceeded => "Claude Code says this account is over its quota.",
                    _ => "Couldn't reach Claude Code."
                };
                Finding = false;
                return;
            }
            if (Scores.Length > 0)
                editor.AddAiResult(Result(Scores.Select((score, index) => new AiClip("Clip " + index, "", score, "w" + index * 20, "w" + (index * 20 + 9))).ToArray()));
            else editor.AddAiResult(Result([]));
            Finding = false;
        }
    }

    public static IEnumerable<object[]> FindRetryCases()
    {
        var shared = Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR")!;
        using var cases = JsonDocument.Parse(File.ReadAllText(Path.Combine(shared, "fixtures", "clips-mode", "find-retry-cases.json")));
        foreach (var row in cases.RootElement.EnumerateArray())
            yield return [row.GetProperty("name").GetString()!,
                row.GetProperty("failures").EnumerateArray().Select(value => Enum.Parse<LlmErrorKind>(value.GetString()!, ignoreCase: true)).ToArray(),
                row.GetProperty("requests").GetInt32(), row.GetProperty("retrySeconds").EnumerateArray().Select(value => value.GetDouble()).ToArray(),
                row.GetProperty("action").GetString()!];
    }

    [Theory]
    [MemberData(nameof(FindRetryCases))]
    public async Task FindFailuresStopOrRetryTheRun(string name, LlmErrorKind[] failures, int requests, double[] retrySeconds, string action)
    {
        var (editor, claude, _) = Video();
        foreach (var failure in failures) claude.Failures.Enqueue(failure);
        await editor.ClaudeModeContinueAsync();
        claude.Gate.SetResult();
        await editor.ClaudeMode.WaitAsync().WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken);
        await editor.ClaudeModeContinueAsync();
        Assert.Equal(requests, claude.Finds);
        Assert.Equal(retrySeconds, claude.RetrySeconds);
        if (action == "done")
        {
            Assert.Equal(ClaudeModePhase.Done, editor.ClaudeMode.Phase);
            return;
        }
        Assert.Equal(ClaudeModePhase.Blocked, editor.ClaudeMode.Phase);
        Assert.Equal(action == "settings" ? "AI Settings…" : "Find Clips Again", editor.ClaudeMode.Blocker?.Action);
        Assert.Equal(claude.Problem, editor.ClaudeMode.Blocker?.Reason);
        editor.FixClaudeModeBlocker();
        var fix = Assert.Single(claude.Fixes);
        if (name == "unavailable model") Assert.Contains("missing-model", fix.Reason, StringComparison.Ordinal);
    }

    /// <summary>A newly imported, transcribed video with no clips yet, Claude mode's stubs and Make it postable's.</summary>
    internal static (EditorViewModel Editor, Claude Claude, Stub Stub) Video(Claude? claude = null, Stub? stub = null)
    {
        var editor = RewriteAutoFixTests.Editor();
        claude ??= new Claude();
        stub ??= new Stub();
        // Each clip of the .clips request gets its own plan: a filler cut and one rewrite.
        stub.Series = request => new(((ClipAutopilotMode.Clips)request.Mode).Spans.Select((span, index) => Plan(span.Start, span.End, 9 - index) with
            { Corrections = [], Zooms = [], Questions = [], Cuts = [new(span.Start + 1, span.Start + 1, ClipAutopilotCutKind.Filler, "um")], Rewrites = [new(span.Start + 3, span.Start + 4, "much clearer", "a stumble")] }).ToArray(), [], []);
        editor.MakeIt.Services = stub.Services();
        editor.ClaudeMode.Services = claude.Services(editor);
        editor.ArmClaudeMode();
        return (editor, claude, stub);
    }

    [Fact]
    public void SavedClipSkillsReachTheirActionsWithoutAnotherQuestion()
    {
        var (editor, claude, _) = Video();
        var settings = new AppSettings("voxclip-settings/1").WithClipsAutopilot(claude.Settings);
        var library = new SkillLibrary(new Dictionary<string, string>(), new Dictionary<string, string>
        {
            ["my-discovery"] = "---\nname: my-discovery\ndescription: My clip taste.\ncategory: Clips\nruns: Claude mode\n---\nBegin quietly.",
            ["my-post"] = "---\nname: my-post\ndescription: My post taste.\ncategory: Posting\nruns: Make it postable\n---\nEnd with a question."
        });
        void Save(string key, string value)
        {
            settings = settings.With(key, JsonSerializer.SerializeToElement(value));
            claude.Settings = settings.GetClipsAutopilot();
        }
        var discovery = new ClipSkillPicker(ClipSkillPicker.Use.ClaudeMode, library, claude.Settings, Save);
        var post = new ClipSkillPicker(ClipSkillPicker.Use.MakeItPostable, library, claude.Settings, Save);
        Assert.Equal(["Default", "my-discovery"], discovery.Options);
        Assert.Equal(["Default", "my-post"], post.Options);
        discovery.SelectedIndex = 1;
        post.SelectedIndex = 1;
        Assert.Equal(1, discovery.SelectedIndex);
        Assert.Equal(1, post.SelectedIndex);
        var transcript = Assert.IsType<Transcript>(editor.Project.Transcript);
        var request = editor.MakeStoryRequest(transcript, claudeRun: true);
        Assert.Equal(SkillLibrary.ClaudeMode, request.DiscoveryRun);
        Assert.Equal("my-discovery", request.DiscoverySkill);
        Assert.Null(editor.MakeStoryRequest(transcript).DiscoverySkill);
        Assert.Equal("my-post", request.PostSkill);
    }

    [Fact]
    public async Task ThinTranscriptWarnsAndContinuationFindsClipsOnce()
    {
        var (editor, claude, _) = Video(new Claude { Scores = [] });
        var transcript = editor.Project.Transcript!;
        editor.SetTranscript(transcript with { Words = [
            editor.Words[0],
            editor.Words[1] with { Kind = WordKind.UnlabeledSpeech, Start = 1.4, End = 12 },
            editor.Words[2] with { Start = 12, End = 12.4 }
        ] });
        await editor.ClaudeModeContinueAsync();
        Assert.IsType<ClaudeModeBlocker.ThinTranscript>(editor.ClaudeMode.Blocker);
        Assert.Equal(0, claude.Finds);

        await editor.ContinueClaudeModeDespiteThinTranscriptAsync();
        await editor.ContinueClaudeModeDespiteThinTranscriptAsync();
        Assert.Equal(1, claude.Finds);
        claude.Gate.SetResult();
        await editor.ClaudeMode.WaitAsync();
    }

    [Fact]
    public async Task CardAAsksOnceAndTheChoicePersists()
    {
        var (editor, claude, _) = Video(new Claude { Settings = new() });
        Assert.True(editor.ShowsClipsModeCard);
        Assert.Equal("Choose how clips are made", editor.ClaudeModeStatus);
        Assert.Equal("Top 3 clips · up to $2.00 per video for voice · Opus, extra high", editor.ClaudeModeMeta);
        Assert.Equal("✦ Claude does it all · up to $2.00", editor.ClaudeModeButtonTitle);
        await editor.ChooseClipsModeAsync(ClipsMode.Pick);
        Assert.Equal((ClipsMode.Pick, 1), (claude.Settings.Mode, claude.Saves));
        Assert.False(editor.ShowsClipsModeCard);
        Assert.Null(editor.ClaudeModeStatus);
        Assert.Equal(0, claude.Finds);
        // The next video reads the remembered choice: no card A.
        var (next, _, _) = Video(new Claude { Settings = claude.Settings });
        Assert.False(next.ShowsClipsModeCard);
        Assert.False(next.ShowsClaudeModeCard);
        // Choosing Claude on a video that is still new starts it.
        var (fresh, chooser, _) = Video(new Claude { Settings = new() });
        await fresh.ChooseClipsModeAsync(ClipsMode.Claude);
        Assert.Equal(1, chooser.Finds);
        Assert.Equal(ClaudeModePhase.Waiting, fresh.ClaudeMode.Phase);
        // While Find Clips runs for the new video the status says so (design §6.7).
        Assert.Equal("✦ Claude does it all · Finding clips…", fresh.ClaudeModeStatus);
        await fresh.SetClaudeClipCountAsync(5);
        await fresh.SetClaudeSpendCapAsync(5);
        await fresh.SetClaudeSpendCapAsync(4);
        Assert.Equal((5, 5), (chooser.Settings.Count, chooser.Settings.CapUsd));
    }

    [Fact]
    public async Task ItStartsOnlyAfterTheFindTaskEndsWithTheCapAsItsBudget()
    {
        var (editor, claude, stub) = Video();
        await editor.ClaudeModeContinueAsync();
        Assert.Equal(1, claude.Finds);
        Assert.Equal(ClaudeModePhase.Waiting, editor.ClaudeMode.Phase);
        Assert.Equal("Finding clips…", editor.ClaudeModeSteps[1].Text);
        Assert.Equal("✦ Claude does it all · Finding clips…", editor.ClaudeModeStatus);
        // While the find task runs nothing starts, even when Claude is asked to go on again.
        await editor.ClaudeModeContinueAsync();
        Assert.Empty(stub.Requests);
        Assert.Equal(1, claude.Finds);
        claude.Gate.SetResult();
        await editor.ClaudeMode.WaitAsync();
        await editor.ClaudeMode.WaitAsync();
        var request = Assert.Single(stub.Requests);
        Assert.Equal([new WordSpan(20, 29), new WordSpan(60, 69), new WordSpan(40, 49)], ((ClipAutopilotMode.Clips)request.Mode).Spans);
        Assert.Equal(ClaudeModePhase.Done, editor.ClaudeMode.Phase);
        Assert.Equal(2m, editor.ClaudeMode.Budget!.Cap);
        Assert.Equal(3, editor.ClaudeMode.ClipIds.Count);
        Assert.All(editor.ClaudeModeRuns, run => Assert.Same(editor.ClaudeMode.Budget, run.Budget));
        Assert.Equal(("Found the best moments", "4 · top 3 kept"), (editor.ClaudeModeSteps[1].Text, editor.ClaudeModeSteps[1].Detail));
        Assert.Equal("✦ 3 clips ready", editor.ClaudeModeDoneTitle);
        Assert.Equal(ClaudeClipState.Ready, editor.ClaudeClipStateFor(editor.ClaudeMode.ClipIds[0]));
        Assert.Equal("Export all 3 · 16:9 + 9:16", editor.ClaudeExportAllTitle);
        Assert.Equal("Next: Export. Each post text is copied beside its video.", editor.ClaudeModeNextStep);
        // It ran once: a later transcript or Continue never starts it again on this video.
        await editor.ClaudeModeContinueAsync();
        Assert.Single(stub.Requests);
    }

    [Fact]
    public async Task LaterPlansDoNotInterruptReviewOfTheFirstReadyClip()
    {
        var (editor, claude, stub) = Video();
        var firstPlan = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var laterPlans = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        editor.MakeIt.Services = stub.Services() with
        {
            Plan = async (request, progress, _, cancellation) =>
            {
                var series = stub.Series(request);
                progress.Report(new ClipAutopilotProgress.Ready(0, series.Plans.Count, series.Plans[0]));
                firstPlan.SetResult();
                await laterPlans.Task.WaitAsync(cancellation);
                return series;
            }
        };
        await editor.ClaudeModeContinueAsync();
        claude.Gate.SetResult();
        try
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
            deadline.CancelAfter(TimeSpan.FromSeconds(5));
            await firstPlan.Task.WaitAsync(deadline.Token);
            while (editor.ClaudeModeReady.Count == 0) await Task.Delay(10, deadline.Token);
            var reviewing = Assert.Single(editor.ClaudeModeReady).ClipId;
            editor.ReviewClaudeMode();
            laterPlans.SetResult();
            await editor.ClaudeMode.WaitAsync();
            await editor.ClaudeMode.WaitAsync();
            Assert.Equal(3, editor.ClaudeModeReady.Count);
            Assert.Equal(reviewing, editor.MakeIt.Shown?.ClipId);
            Assert.Equal(reviewing, editor.Project.Edits.ActiveClipId);
        }
        finally { laterPlans.TrySetResult(); }
    }

    [Fact]
    public async Task AReopenedOrReadOnlyProjectNeverStarts()
    {
        var reopened = RewriteAutoFixTests.Editor();
        var claude = new Claude();
        reopened.ClaudeMode.Services = claude.Services(reopened);
        await reopened.ClaudeModeContinueAsync();
        Assert.Equal((0, ClaudeModePhase.Idle), (claude.Finds, reopened.ClaudeMode.Phase));
        Assert.False(reopened.ShowsClaudeModeCard);
        var (locked, lockedClaude, _) = Video();
        locked.SetMediaUnavailable(true);
        await locked.ClaudeModeContinueAsync();
        Assert.Equal(0, lockedClaude.Finds);
        Assert.False(locked.ShowsClipsModeCard);
    }

    [Fact]
    public async Task WithoutAnAIItSaysSoWithTheOneFix()
    {
        var (editor, claude, _) = Video(new Claude { Blocker = new ClaudeModeBlocker.SetUp("Claude isn't set up yet.") });
        await editor.ClaudeModeContinueAsync();
        Assert.Equal(ClaudeModePhase.Blocked, editor.ClaudeMode.Phase);
        Assert.Equal("Set Up Claude…", editor.ClaudeMode.Blocker!.Action);
        editor.FixClaudeModeBlocker();
        Assert.IsType<ClaudeModeBlocker.SetUp>(Assert.Single(claude.Fixes));
        Assert.Equal(ClaudeModePhase.Blocked, editor.ClaudeMode.Phase);
        // A send that asks first waits for Find Clips' own inline approval; its find then goes on as any other.
        var (asking, asker, _) = Video(new Claude { Blocker = new ClaudeModeBlocker.ApproveSend("Claude waits for your OK.") });
        await asking.ClaudeModeContinueAsync();
        Assert.Equal("Find Clips", asking.ClaudeMode.Blocker!.Action);
        asking.FixClaudeModeBlocker();
        Assert.Equal(ClaudeModePhase.Waiting, asking.ClaudeMode.Phase);
        Assert.IsType<ClaudeModeBlocker.ApproveSend>(Assert.Single(asker.Fixes));
        // Find Clips found nothing: find again.
        var (empty, emptyClaude, _) = Video(new Claude { Scores = [] });
        emptyClaude.Gate.SetResult();
        await empty.ClaudeModeContinueAsync();
        await empty.ClaudeMode.WaitAsync();
        Assert.Equal(("Find Clips Again", "Claude found no clip worth posting in this video."), (empty.ClaudeMode.Blocker!.Action, empty.ClaudeMode.Blocker.Reason));
    }

    [Fact]
    public async Task TheCapStopsTheRunAndContinueApprovesExactlyTheShortfall()
    {
        var calls = 0;
        var stub = new Stub { VoiceReady = true };
        var (editor, claude, _) = Video(new Claude { Settings = new(ClipsMode.Claude, 1, 1) }, stub);
        stub.Voice = _ => ++calls == 1 ? new(new MakeItRewriteResult.OverCap(1.234m)) : new(new MakeItRewriteResult.Voiced(["s1"]), 1.234m);
        claude.Gate.SetResult();
        var waited = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        editor.MakeItChanged += (_, _) => { if (editor.ClaudeMode.Budget?.Needed is not null) waited.TrySetResult(); };
        await editor.ClaudeModeContinueAsync();
        await editor.ClaudeMode.AfterFind!;
        await waited.Task.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken);
        Assert.Equal(0.24m, editor.ClaudeMode.Budget!.Needed);
        Assert.EndsWith("Next: Continue, or Stop to keep what's done.", editor.ClaudeModeFooter, StringComparison.Ordinal);
        Assert.Equal("✦ Claude does it all · 0 of 1 ready · $0.00 / $1", editor.ClaudeModeStatus);
        editor.ContinueClaudeMode();
        await editor.ClaudeMode.WaitAsync();
        Assert.Equal(1.24m, editor.ClaudeMode.Budget.Approved);
        Assert.Equal(1.234m, editor.ClaudeMode.Budget.Spent);
        Assert.Equal(ClaudeModePhase.Done, editor.ClaudeMode.Phase);
        Assert.Equal("Spent $1.24 of $1.24 · 1 phrase in your voice", editor.ClaudeModeSummary);
    }

    [Fact]
    public async Task StopAtTheCapKeepsWhatIsDone()
    {
        var stub = new Stub { VoiceReady = true, Voice = _ => new(new MakeItRewriteResult.OverCap(5m)) };
        var (editor, claude, _) = Video(new Claude { Settings = new(ClipsMode.Claude, 3, 1) }, stub);
        claude.Gate.SetResult();
        var waited = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        editor.MakeItChanged += (_, _) => { if (editor.ClaudeMode.Budget?.Needed is not null) waited.TrySetResult(); };
        await editor.ClaudeModeContinueAsync();
        await editor.ClaudeMode.AfterFind!;
        await waited.Task.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken);
        editor.StopClaudeMode();
        await editor.ClaudeMode.WaitAsync();
        Assert.Equal(ClaudeModePhase.Stopped, editor.ClaudeMode.Phase);
        Assert.Equal(1m, editor.ClaudeMode.Budget!.Approved);
        Assert.Equal(0m, editor.ClaudeMode.Budget.Spent);
        Assert.Equal("Stopped · what was done is kept", editor.ClaudeModeDoneTitle);
        // The first clip's cuts stay.
        Assert.Contains("w21", editor.State!.CutWordIds);
    }

    [Fact]
    public async Task AZeroCapNeverVoicesOrAsks()
    {
        var stub = new Stub { VoiceReady = true };
        var (editor, claude, _) = Video(new Claude { Settings = new(ClipsMode.Claude, 3, 0) }, stub);
        Assert.Equal("Top 3 clips · no paid voice · Opus, extra high", editor.ClaudeModeMeta);
        claude.Gate.SetResult();
        await editor.ClaudeModeContinueAsync();
        await editor.ClaudeMode.WaitAsync();
        await editor.ClaudeMode.WaitAsync();
        Assert.Empty(stub.Voiced);
        Assert.Null(editor.ClaudeMode.Budget!.Needed);
        Assert.Equal(ClaudeModePhase.Done, editor.ClaudeMode.Phase);
        Assert.Equal("Spent $0.00 of $0.00 · your own words", editor.ClaudeModeSummary);
    }

    [Theory]
    [InlineData("off", typeof(ClipAutopilotTone.AsSaid))]
    [InlineData("fix-only", typeof(ClipAutopilotTone.Fixed))]
    public async Task TheRunSendsTheClipStylesEffectiveTone(string rewording, Type expected)
    {
        var (editor, claude, stub) = Video();
        editor.ChooseClipStyle(Style() with { Rewording = rewording, Tone = "viral-youtuber" }, Library, collapse: true);
        claude.Gate.SetResult();
        await editor.ClaudeModeContinueAsync();
        await editor.ClaudeMode.WaitAsync();
        await editor.ClaudeMode.WaitAsync();
        Assert.IsType(expected, Assert.Single(stub.Requests).Tone);
    }

    [Fact]
    public async Task ExportAllHoldsProjectSwitchesBetweenRendersAndThroughTheFinalSidecar()
    {
        var (editor, claude, stub) = Video();
        claude.Gate.SetResult();
        await editor.ClaudeModeContinueAsync();
        await editor.ClaudeMode.WaitAsync();
        await editor.ClaudeMode.WaitAsync();
        var leave = new ProjectLeaveBoundary(editor);
        var refusals = new List<Exception?>();
        var finalSidecarHeld = false;
        var services = editor.MakeIt.Services!;
        editor.MakeIt.Services = services with
        {
            Export = async (clip, shapes, ct) =>
            {
                editor.Busy = true;
                var files = await services.Export!(clip, shapes, ct);
                editor.Busy = false;
                refusals.Add(await Record.ExceptionAsync(() => leave.BeginAsync(() => Task.CompletedTask)));
                leave.Resume();
                return files;
            }
        };
        editor.MakeItChanged += (_, _) =>
        {
            if (editor.ClaudeExporting && editor.ClaudeExported.Count == 6)
                finalSidecarHeld = File.Exists(Path.ChangeExtension(editor.ClaudeExported[^1], ".txt")) && leave.HasBusyWork;
        };

        try
        {
            Assert.True(await editor.ClaudeExportAllAsync());
            Assert.Equal(3, refusals.Count);
            Assert.All(refusals, refusal => Assert.IsType<ProjectLeaveHeldException>(refusal));
            Assert.True(finalSidecarHeld);
            await leave.BeginAsync(() => Task.CompletedTask);
        }
        finally { if (Directory.Exists(stub.ExportFolder)) Directory.Delete(stub.ExportFolder, true); }
    }

    [Fact]
    public async Task ExportAllWritesEachPostTextBesideItsVideosAndNamesAFailure()
    {
        var (editor, claude, stub) = Video();
        claude.Gate.SetResult();
        await editor.ClaudeModeContinueAsync();
        await editor.ClaudeMode.WaitAsync();
        await editor.ClaudeMode.WaitAsync();
        Assert.True(editor.CanClaudeExportAll);
        try
        {
            Assert.True(await editor.ClaudeExportAllAsync());
            Assert.Equal(6, editor.ClaudeExported.Count);
            Assert.Equal(3, stub.Exports.Count);
            Assert.Equal(EditorViewModel.MakeItPostCopy(editor.ClaudeModeReady[0]), stub.Copied);
            foreach (var run in editor.ClaudeModeReady)
                Assert.All(run.Exported, file => Assert.Equal(EditorViewModel.MakeItPostCopy(run), File.ReadAllText(Path.ChangeExtension(file, ".txt"))));
            Assert.Equal("Next: post them. The first post text is copied; each is beside its video.", editor.ClaudeModeNextStep);
        }
        finally { if (Directory.Exists(stub.ExportFolder)) Directory.Delete(stub.ExportFolder, true); }
        // A clip that fails is named; the rest still render.
        var (broken, brokenClaude, brokenStub) = Video();
        brokenClaude.Gate.SetResult();
        await broken.ClaudeModeContinueAsync();
        await broken.ClaudeMode.WaitAsync();
        await broken.ClaudeMode.WaitAsync();
        var failing = broken.ClaudeMode.ClipIds[1];
        var services = broken.MakeIt.Services!;
        broken.MakeIt.Services = services with
        {
            Export = (clip, shapes, ct) => clip == failing ? throw new IOException("disk full") : services.Export!(clip, shapes, ct)
        };
        try
        {
            Assert.False(await broken.ClaudeExportAllAsync());
            Assert.Equal(4, broken.ClaudeExported.Count);
            Assert.StartsWith("“Sleep wins” didn't export", Assert.Single(broken.ClaudeExportProblems), StringComparison.Ordinal);
        }
        finally { if (Directory.Exists(brokenStub.ExportFolder)) Directory.Delete(brokenStub.ExportFolder, true); }
    }

    [Fact]
    public void TheCardSaysEachRunsLineInItsOwnWords()
    {
        Assert.Equal("rewording 2 phrases in your voice…", EditorViewModel.ClaudeLine("Voicing 2 fixes…"));
        Assert.Equal("rewording 1 phrase in your voice…", EditorViewModel.ClaudeLine("Voicing 1 fix…"));
        Assert.Equal("cutting 3 fillers…", EditorViewModel.ClaudeLine("Cutting 3 fillers…"));
        Assert.Equal(["Ready", "Making…", "Waiting", "Stopped", "Not made"],
            new[] { ClaudeClipState.Ready, ClaudeClipState.Making, ClaudeClipState.Waiting, ClaudeClipState.Stopped, ClaudeClipState.Failed }.Select(EditorViewModel.ClaudeClipLabel));
    }

    [Fact]
    public void TheCardsSettingsAndHooksAreWired()
    {
        var app = Path.Combine(Path.GetDirectoryName(Root)!, "apps", "windows", "src", "VoxClip.WinUI");
        var window = File.ReadAllText(Path.Combine(app, "MainWindow.xaml"));
        Assert.Contains("x:Name=\"ClaudeModeHost\"", window);
        var import = File.ReadAllText(Path.Combine(app, "MainWindow.xaml.cs"));
        Assert.True(import.IndexOf("ArmClaudeMode(importClock)", StringComparison.Ordinal) is > 0 and var arm && arm < import.IndexOf("await incoming.PromptTranscriptionAsync()", StringComparison.Ordinal));
        var page = File.ReadAllText(Path.Combine(app, "Pages", "EditorPage.MakeIt.cs"));
        Assert.Contains("FindClips.Started += (_, find) => ViewModel.ClaudeModeFindStarted(find)", page);
        var find = File.ReadAllText(Path.Combine(app, "Controls", "FindClipsJob.cs"));
        Assert.Contains("Started?.Invoke(this, task)", find);
        var settings = File.ReadAllText(Path.Combine(app, "SettingsWindow.xaml"));
        Assert.Contains("Tag=\"Clips\"", settings);
        var card = File.ReadAllText(Path.Combine(app, "Controls", "ClipStyleCardPanel.cs"));
        foreach (var row in new[] { "\"Clips\"", "\"Spend\"", "\"Tone\"", "\"Mode\"", "\"Transcript\"" }) Assert.Contains(row, card);
    }

    [Fact]
    public void ClaudeDropAndMakeTopPostableShareStorySelection()
    {
        var app = Path.Combine(Path.GetDirectoryName(Root)!, "apps", "windows", "src", "VoxClip.WinUI");
        var page = File.ReadAllText(Path.Combine(app, "Pages", "EditorPage.MakeIt.cs"));
        var find = File.ReadAllText(Path.Combine(app, "Controls", "FindClipsJob.cs"));
        Assert.Contains("FindClips.MakeStoryPostable", page);
        Assert.Contains("StartStory(model.ClipsAutopilot.Count)", find);
        Assert.Contains("PickMomentsAsync", find);
    }

    [Fact]
    public void SidebarRetryResumesManualTopPostable()
    {
        var app = Path.Combine(Path.GetDirectoryName(Root)!, "apps", "windows", "src", "VoxClip.WinUI");
        var find = File.ReadAllText(Path.Combine(app, "Controls", "FindClipsJob.cs"));
        var retry = find[find.IndexOf("internal Task RetryAsync()", StringComparison.Ordinal)..
            find.IndexOf("internal event EventHandler<Task>? Started", StringComparison.Ordinal)];
        Assert.Contains("RunStoryPostableAsync(retry.Count, retry.Target, retrying: true)", retry);
        Assert.Contains("(count, postableAnchor)", find);
        Assert.Contains("await StartStory(count, target, retrying: retrying)", find);
        Assert.Contains("model.MakeStoryPostable(story, notices: findNotices)", find);
    }

    [Fact]
    public void LongTakesUseWindowedFindBeforePlanning()
    {
        var app = Path.Combine(Path.GetDirectoryName(Root)!, "apps", "windows", "src", "VoxClip.WinUI");
        var find = File.ReadAllText(Path.Combine(app, "Controls", "FindClipsJob.cs"));
        var selection = find[find.IndexOf("var selection = await service.PickMomentsAsync", StringComparison.Ordinal)..
            find.IndexOf("var result = await ConnectorPreflight.FindAsync", StringComparison.Ordinal)];
        Assert.Contains("catch (ClipAutopilotRequestBuilder.StorySelectionTooLongException)", selection);
        Assert.Contains("Long take: finding clips in parts", selection);
        Assert.Contains("authorize = _ => Task.FromResult(Current())", selection);
        Assert.Contains("story?.Invoke(null, added)", find);
        Assert.Contains("model.MakeFoundClipsPostable(count, fallbackClipIds, findNotices)", find);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ClaudeFindActionUsesTheLongTakeFallback(bool approval)
    {
        var ct = TestContext.Current.CancellationToken;
        var app = Path.Combine(Path.GetDirectoryName(Root)!, "apps", "windows", "src", "VoxClip.WinUI");
        var page = File.ReadAllText(Path.Combine(app, "Pages", "EditorPage.MakeIt.cs"));
        var find = File.ReadAllText(Path.Combine(app, "Controls", "FindClipsJob.cs"));
        var fix = page[page.IndexOf("FindClips.FindIfFreeAsync,", StringComparison.Ordinal)..
            page.IndexOf("FindErrorKind =", StringComparison.Ordinal)];
        var storyFirst = fix.Contains("claudeStory: true", StringComparison.Ordinal) &&
            System.Text.RegularExpressions.Regex.IsMatch(find, @"if \(claudeStory\)\s*\{\s*await StartStory\(model\.ClipsAutopilot\.Count\);");
        var project = RewriteAutoFixTests.Editor().Project;
        var words = Enumerable.Range(0, 8_001).Select(index => new TimedWord($"w{index}", "synthetic", WordKind.Word,
            index * 0.3, index * 0.3 + 0.28, null, null, null, null, TimingSource.Native)).ToArray();
        var duration = words.Length * 0.3;
        var transcript = project.Transcript! with { Words = words, DurationSeconds = duration };
        var editor = new EditorViewModel(project with { Transcript = transcript,
            Media = project.Media with { Source = project.Media.Source with { DurationSeconds = duration } } });
        var stub = new Stub();
        editor.MakeIt.Services = stub.Services();
        var claude = new Claude { Blocker = approval ? new ClaudeModeBlocker.ApproveSend("Allow find") : new ClaudeModeBlocker.FindAgain("Retry find") };
        var connector = new WindowedFindConnector();
        var catalog = LlmCatalog.Load(Root);
        var runner = new LlmRunner(connector, catalog, new Redactor());
        var story = new ClipAutopilotService(runner, catalog, Root);
        var finder = new ClipFinder(runner, _ => connector, Root);
        const string model = "synthetic-4096";
        async Task<(IReadOnlyList<(string Id, ClipAutopilotMoment Moment)>? Story, IReadOnlyList<string>? FallbackClipIds)> Find()
        {
            await Assert.ThrowsAsync<ClipAutopilotRequestBuilder.StorySelectionTooLongException>(() =>
                story.PickMomentsAsync(editor.MakeStoryRequest(transcript), connector, model, ct));
            Assert.Empty(connector.Requests);
            var result = await finder.FindClipsAsync(new(words, new Dictionary<string, string>(), new HashSet<string>(),
                ClipPreset.Best, "", transcript.Language, connector.Id, model), null, ct);
            Assert.Equal(ClipPreset.Best, result.Preset);
            Assert.True(connector.Requests.Count > 1, "The fallback must split the take into windows.");
            return (null, editor.AddAiResult(result));
        }

        Assert.True(storyFirst);
        Task? pending = null;
        editor.ClaudeMode.Services = claude.Services(editor) with { Fix = _ => editor.ClaudeModeFindStarted(pending = Find()) };
        editor.ArmClaudeMode();
        await editor.ClaudeModeContinueAsync();
        Assert.Equal(claude.Blocker, editor.ClaudeMode.Blocker);
        editor.AddAiResult(Result([new AiClip("Older", "", 10, "w0", "w9")]));
        editor.FixClaudeModeBlocker();
        await Assert.IsAssignableFrom<Task>(pending);
        await editor.ClaudeMode.WaitAsync();
        await editor.MakeIt.WaitForSeriesAsync();

        var planned = Assert.Single(((ClipAutopilotMode.Clips)Assert.Single(stub.Requests).Mode).Spans);
        Assert.True(planned.Start > 9, "Only this run's new suggestion should be planned.");
    }

    [Fact]
    public async Task AutomaticStretchDiscoveryKeepsItsNoticeOnTheResult()
    {
        var (editor, _, stub) = Video();
        stub.Series = request => new([Plan(request.Moments[0].StartWord, request.Moments[0].EndWord)], [], []);
        var transcript = editor.Project.Transcript!;
        var folder = Path.Combine(Path.GetTempPath(), "voxclip-stretch-" + Guid.NewGuid().ToString("N"));
        var overridePath = Path.Combine(folder, "skills", "showreel");
        Directory.CreateDirectory(overridePath);
        try
        {
            await File.WriteAllTextAsync(Path.Combine(overridePath, "SKILL.md"), "Invalid override", TestContext.Current.CancellationToken);
            var catalog = LlmCatalog.Load(Root);
            var service = new ClipAutopilotService(new LlmRunner(new WindowedFindConnector(), catalog, new Redactor()), catalog, Root,
                DataLocations.Resolve(folder, folder, testing: true));
            var connector = new ScriptedConnector([JsonNode.Parse("""
                {"clips":[{"parts":[{"startWord":10,"endWord":40}],"title":"Lanterns","kind":"stretch","score":9,"idea":"One thought",
                "verdict":"post","captionStyle":"karaoke","captionReason":"","scoreReason":"","not_in_take":""}]}
                """)]);
            var discovery = await service.PickMomentsAsync(editor.MakeStoryRequest(transcript, claudeRun: true), connector,
                "synthetic", TestContext.Current.CancellationToken);
            Assert.True(discovery.Result.Series.Moments.Count == 1, string.Join("; ", discovery.Result.Series.Repairs.Select(repair => repair.Detail)));
            Assert.Equal("stretch", discovery.Result.Series.Moments[0].Kind);
            var story = editor.InstallStoryMoments(discovery.Result, 1, "claude-code", discovery.InputSha256, editor.ClaudeMode.Notices);
            editor.ClaudeModeFindStarted(Task.FromResult<(IReadOnlyList<(string Id, ClipAutopilotMoment Moment)>? Story, IReadOnlyList<string>? FallbackClipIds)>((story, null)));
            await editor.ClaudeMode.WaitAsync();
            await editor.MakeIt.WaitForSeriesAsync();
            var run = Assert.IsType<MakeItRun>(editor.MakeIt.Run(Assert.Single(story).Id));
            Assert.Equal("Using the shipped skill showreel because your skill is unavailable.", Assert.Single(run.SkillNotices));
            Assert.Contains(editor.ClaudeModeSteps, step => step.Id == "skill-showreel");
        }
        finally { Directory.Delete(folder, recursive: true); }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task BlockedClaudeCardRendersDiscoveryNotices(bool failed)
    {
        var (editor, claude, _) = Video();
        var transcript = editor.Project.Transcript!;
        var folder = Path.Combine(Path.GetTempPath(), "voxclip-blocked-notice-" + Guid.NewGuid().ToString("N"));
        var overridePath = Path.Combine(folder, "skills", "showreel");
        Directory.CreateDirectory(overridePath);
        try
        {
            await File.WriteAllTextAsync(Path.Combine(overridePath, "SKILL.md"), "Invalid override", TestContext.Current.CancellationToken);
            var catalog = LlmCatalog.Load(Root);
            var service = new ClipAutopilotService(new LlmRunner(new WindowedFindConnector(), catalog, new Redactor()), catalog, Root,
                DataLocations.Resolve(folder, folder, testing: true));
            editor.ArmClaudeMode();
            if (failed)
            {
                var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
                {
                    (_, _, _) => throw LlmErrors.Create(LlmErrorKind.Timeout, "Transient failure")
                });
                await Assert.ThrowsAsync<LlmException>(() => service.PickMomentsAsync(editor.MakeStoryRequest(transcript, claudeRun: true),
                    connector, "synthetic", TestContext.Current.CancellationToken, notice => editor.ClaudeMode.Notices.Merge(notice.Name, notice.Text)));
                claude.Problem = "Transient failure";
                editor.ClaudeModeFindStarted(Task.FromResult<(IReadOnlyList<(string Id, ClipAutopilotMoment Moment)>? Story, IReadOnlyList<string>? FallbackClipIds)>((null, null)));
            }
            else
            {
                var connector = new ScriptedConnector([JsonNode.Parse("{\"clips\":[]}")]);
                var discovery = await service.PickMomentsAsync(editor.MakeStoryRequest(transcript, claudeRun: true),
                    connector, "synthetic", TestContext.Current.CancellationToken, notice => editor.ClaudeMode.Notices.Merge(notice.Name, notice.Text));
                var story = editor.InstallStoryMoments(discovery.Result, 1, "claude-code", discovery.InputSha256, editor.ClaudeMode.Notices);
                Assert.Empty(story);
                editor.ClaudeModeFindStarted(Task.FromResult<(IReadOnlyList<(string Id, ClipAutopilotMoment Moment)>? Story, IReadOnlyList<string>? FallbackClipIds)>((story, null)));
            }
            await editor.ClaudeMode.WaitAsync();
            Assert.Equal(ClaudeModePhase.Blocked, editor.ClaudeMode.Phase);
            var step = Assert.Single(editor.ClaudeModeSteps, item => item.Id == "skill-showreel");
            Assert.Equal("Using the shipped skill showreel because your skill is unavailable.", step.Text);

            var card = File.ReadAllText(Path.Combine(Path.GetDirectoryName(Root)!, "apps", "windows", "src", "VoxClip.WinUI", "Controls", "ClaudeModeCard.cs"));
            var blocked = card[card.IndexOf("private static void Blocked(", StringComparison.Ordinal)..
                card.IndexOf("private static void Running(", StringComparison.Ordinal)];
            Assert.Contains("editor.ClaudeModeSteps", blocked, StringComparison.Ordinal);
            Assert.Contains("Step(step)", blocked, StringComparison.Ordinal);
        }
        finally { Directory.Delete(folder, recursive: true); }
    }

    [Theory]
    [InlineData(null, false, false)]
    [InlineData(true, false, false)]
    [InlineData(false, false, false)]
    [InlineData(true, true, false)]
    [InlineData(false, true, false)]
    [InlineData(true, true, true)]
    public async Task ChecksAndRepairsClaudeStory(bool? repaired, bool showreel, bool stretchFirst)
    {
        var (editor, _, _) = Video();
        var vector = JsonNode.Parse(File.ReadAllText(Path.Combine(Root, "fixtures", "autopilot", "listen-through-repair.json")))!;
        var text = (repaired.HasValue ? vector["words"]!.GetValue<string>() :
            "Copper lanterns all glowed brightly beside the pond. And past the silver gate they faded.").Split(' ');
        var words = text.Select((word, index) => new TimedWord($"w{index}", word, WordKind.Word, index, index + 1,
            null, null, null, null, TimingSource.Native)).ToArray();
        var transcript = editor.Project.Transcript! with { Words = words, DurationSeconds = words.Length };
        var moment = JsonNode.Parse("""
            {"kind":"story","title":"Lanterns","idea":"The lights fade.","score":9,"verdict":"post","not_in_take":"",
             "captionStyle":"karaoke","captionReason":"","scoreReason":"","parts":[{"startWord":0,"endWord":7},{"startWord":10,"endWord":14}]}
            """)!;
        var reply = JsonNode.Parse("""
            {"title":"Lanterns","score":9,"verdict":"post","scoreReason":"","not_in_take":"","hook":"","corrections":[],"cuts":[],
             "pauseCuts":[],"rewrites":[],"tone":"none","toneSummary":"","lengthReason":"","captionStyle":"karaoke","captionReason":"",
             "captionFont":"","captionWeight":0,"captionCase":"asIs","wordsPerCaption":4,"look":"original","lookAmount":100,"lookFix":false,
             "lookAlternatives":[],"lookReason":"","speed":1,"speedReason":"","zooms":[],"music":[],"musicPick":0,"musicTrackId":"",
             "postText":"Synthetic post","questions":[],"frames":{"blur":[],"cover":{"id":"","reason":""}}}
            """)!;
        if (repaired.HasValue) moment["parts"] = vector["initialParts"]!.DeepClone();
        reply["parts"] = stretchFirst ? new JsonArray(moment["parts"]![0]!.DeepClone()) : moment["parts"]!.DeepClone();
        var revised = reply.DeepClone();
        var shape = showreel ? "showreel" : "story";
        var expectedParts = vector[showreel ? "showreelParts" : "repairedParts"]!.AsArray();
        revised["kind"] = shape;
        revised["parts"] = expectedParts.DeepClone();
        if (showreel)
        {
            revised["effects"] = vector["showreelEffects"]!.DeepClone();
            revised["music"] = vector["showreelMusic"]!.DeepClone();
        }
        var selection = new JsonObject { ["clips"] = new JsonArray(moment) };
        var connector = new ScriptedConnector(stretchFirst ? [reply, vector["failure"], revised, vector["pass"]] : repaired.HasValue
            ? new JsonNode?[] { selection, reply, vector["failure"], revised, vector[repaired.Value ? "pass" : "failure"] }
            : new JsonNode?[] { selection, reply, vector["pass"] });
        var catalog = LlmCatalog.Load(Root);
        ClipAutopilotResult result;
        var request = editor.MakeStoryRequest(transcript);
        var folder = Path.Combine(Path.GetTempPath(), "voxclip-repair-" + Guid.NewGuid().ToString("N"));
        try
        {
            if (stretchFirst)
            {
                var overridePath = Path.Combine(folder, "skills", "showreel");
                Directory.CreateDirectory(overridePath);
                await File.WriteAllTextAsync(Path.Combine(overridePath, "SKILL.md"), "Invalid override", TestContext.Current.CancellationToken);
                request = request with { Mode = new ClipAutopilotMode.Clip(new(0, 7)) };
            }
            var service = new ClipAutopilotService(new LlmRunner(new WindowedFindConnector(), catalog, new Redactor()), catalog, Root,
                stretchFirst ? DataLocations.Resolve(folder, folder, testing: true) : null);
            result = await service.PlanAsync(request, connector, "synthetic", ct: TestContext.Current.CancellationToken);
        }
        finally { if (stretchFirst) Directory.Delete(folder, recursive: true); }

        if (stretchFirst)
        {
            Assert.Equal(new[] { "clip_autopilot_plan", "clip_listen_through", "clip_autopilot_plan", "clip_listen_through" },
                connector.Requests.Select(send => send.SchemaName));
            Assert.Equal("Using the shipped skill showreel because your skill is unavailable.", result.SkillNotices["showreel"]);
            return;
        }

        Assert.True(result.Series.Plans.Count == 1, string.Join("; ", result.Series.Repairs.Select(repair => repair.Detail)));
        var plan = result.Series.Plans[0];
        if (repaired.HasValue)
        {
            Assert.Equal(new[] { "clip_autopilot_moments", "clip_autopilot_plan", "clip_listen_through", "clip_autopilot_plan", "clip_listen_through" },
                connector.Requests.Select(request => request.SchemaName));
            Assert.Equal(expectedParts.Select(part => (part!["startWord"]!.GetValue<int>(), part["endWord"]!.GetValue<int>())),
                plan.Parts.Select(part => (part.StartWord, part.EndWord)));
            Assert.Equal(shape, plan.Kind);
            Assert.Contains("kind", connector.Requests[3].Schema["required"]!.AsArray().Select(value => value!.GetValue<string>()));
            Assert.Equal(vector["repairKinds"]!.AsArray().Select(value => value!.GetValue<string>()),
                connector.Requests[3].Schema["properties"]!["kind"]!["enum"]!.AsArray().Select(value => value!.GetValue<string>()));
            Assert.Equal(repaired, plan.ListenThrough?.HoldsTogether);
            Assert.Equal(repaired.Value ? null : "Introduce the watchkeeper's red flag.", plan.ListenThrough?.Reason);
            Assert.Contains("Introduce the watchkeeper's red flag.", connector.Requests[3].Instruction, StringComparison.Ordinal);
            Assert.DoesNotContain("raised a red flag", connector.Requests[2].Instruction, StringComparison.Ordinal);
            Assert.Contains("raised a red flag", connector.Requests[4].Instruction, StringComparison.Ordinal);
            return;
        }
        var part = Assert.Single(plan.Parts);
        Assert.Equal((0, 7), (part.StartWord, part.EndWord));
        Assert.Contains(plan.Repairs, repair => repair is { Field: "parts[1]", Dropped: true });
        var check = Assert.Single(connector.Requests, request => request.SchemaName == "clip_listen_through");
        Assert.Contains("Copper lanterns all glowed", check.Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain("the silver gate", check.Instruction, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(true, null, "Holds together")]
    [InlineData(false, null, "Doesn’t hold together: The lanterns need an introduction.")]
    [InlineData(false, "unavailable", "Check unavailable")]
    [InlineData(false, "metered", "Not checked: the connector is billed per request")]
    public void ListenThroughVerdictSurvivesOlderProjectRoundTrip(bool holdsTogether, string? skipped, string label)
    {
        var (editor, _, _) = Video();
        var older = ProjectSerialization.Serialize(editor.Project);
        Assert.DoesNotContain("listenThrough", older, StringComparison.Ordinal);
        var original = ProjectSerialization.Deserialize(older);
        Assert.Equal(older, ProjectSerialization.Serialize(original));
        var modified = JsonNode.Parse(older)!;
        var words = original.Transcript!.Words;
        var verdict = new JsonObject { ["holdsTogether"] = holdsTogether };
        if (skipped is not null) verdict["notChecked"] = skipped;
        else if (!holdsTogether) verdict["reason"] = "The lanterns need an introduction.";
        modified["edits"]!["clips"]!.AsArray().Add(new JsonObject
        {
            ["id"] = "listen-fixture", ["startWordId"] = words[0].Id, ["endWordId"] = words[7].Id,
            ["title"] = "Lanterns", ["origin"] = "manual", ["selected"] = true, ["aiResultId"] = null, ["aiClipIndex"] = null,
            ["listenThrough"] = verdict
        });
        var reopened = ProjectSerialization.Deserialize(modified.ToJsonString());
        Assert.Equal(label, reopened.Edits.Clips.Single(clip => clip.Id == "listen-fixture").ListenThrough?.Label);
        var roundTrip = JsonNode.Parse(ProjectSerialization.Serialize(reopened));
        Assert.True(JsonNode.DeepEquals(verdict, roundTrip!["edits"]!["clips"]!.AsArray().Last()!["listenThrough"]));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ManualFindSendsTheTrimmedAndCappedNoteWithTheMomentRequest(bool pasteLongNote)
    {
        var (editor, _, _) = Video();
        var transcript = editor.Project.Transcript;
        Assert.NotNull(transcript);
        var connector = new ScriptedConnector([JsonNode.Parse("{\"clips\":[]}")]);
        var catalog = LlmCatalog.Load(Root);
        var service = new ClipAutopilotService(new LlmRunner(new WindowedFindConnector(), catalog, new Redactor()), catalog, Root);
        var expected = pasteLongNote ? "hooks only " + new string('a', 489) : "hooks only";
        var pasted = pasteLongNote ? " \t" + expected + "suffix " : expected;
        await service.PickMomentsAsync(editor.MakeStoryRequest(transcript, pasted), connector, "synthetic", TestContext.Current.CancellationToken);
        Assert.EndsWith($"The creator adds: {expected}", Assert.Single(connector.Requests).Instruction, StringComparison.Ordinal);
    }

    private sealed class WindowedFindConnector : ILlmConnector, IKeyProvider
    {
        internal List<LlmRequest> Requests { get; } = [];
        public ConnectorId Id => ConnectorId.Ollama;
        public Task<string?> GetKeyAsync(string account, CancellationToken ct) => Task.FromResult<string?>(null);
        public Task<ConnectorStatus> GetStatusAsync(CancellationToken ct) => Task.FromResult<ConnectorStatus>(new ConnectorStatus.Ready());
        public Task<IReadOnlyList<LlmModel>> GetModelsAsync(bool refresh, CancellationToken ct) => Task.FromResult<IReadOnlyList<LlmModel>>([]);
        public Task<int?> GetContextTokensAsync(string model, CancellationToken ct) => Task.FromResult<int?>(4096);
        public Task<RawCompletion> SendAsync(LlmRequest request, string model, CancellationToken ct)
        {
            Requests.Add(request);
            var reply = Requests.Count == 1
                ? """{"clips":[{"title":"New","reason":"synthetic","score":9,"parts":[{"start_line":2,"end_line":2}],"not_in_take":""}]}"""
                : """{"clips":[]}""";
            return Task.FromResult(new RawCompletion(null, JsonNode.Parse(reply)!.AsObject(), model, new StopKind.Complete(), null, null));
        }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task LongTakesPlanOnlyNewSuggestions(bool hasNewSuggestions)
    {
        var (editor, _, stub) = Video();
        editor.AddAiResult(Result([new AiClip("Older", "", 10, "w0", "w9")]));
        IReadOnlyList<string> fallbackClipIds = hasNewSuggestions
            ? editor.AddAiResult(Result([new AiClip("New", "", 8, "w20", "w29"), new AiClip("Newer", "", 9, "w40", "w49")]) with { Id = "r2" })
            : [];

        editor.ClaudeModeFindStarted(Task.FromResult<(IReadOnlyList<(string Id, ClipAutopilotMoment Moment)>? Story, IReadOnlyList<string>? FallbackClipIds)>((null, fallbackClipIds)));
        await editor.ClaudeMode.WaitAsync();
        await editor.MakeIt.WaitForSeriesAsync();

        if (hasNewSuggestions)
            Assert.Equal([new WordSpan(40, 49), new WordSpan(20, 29)], ((ClipAutopilotMode.Clips)Assert.Single(stub.Requests).Mode).Spans);
        else
            Assert.Empty(stub.Requests);
    }
}
#endif
