#if WIN_UI_TESTS
using System.Text.Json.Nodes;
using VoxClip.App.ViewModels;
using VoxClip.Core.Tests.Tracks.WinAi;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Services.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinUi;

/// <summary>✦ Make it postable on Windows (design §6.7), twin of the Mac <c>MakeItPostableTests</c>: one click plans the clip, applies
/// every decision as one undo step within the cap shown on the button, and lists each decision in the review with ▶, Undo and Change.
/// The planner, the voice and the export are stubs: nothing is sent or paid.</summary>
public sealed class MakeItPostableTests
{
    [Fact]
    public void WorkerSnapshotsKeepCheckingBeforeDone()
    {
        var editor = Editor();
        var chat = new AgentChatViewModel(() => editor.Project, (_, _) => true);
        var workers = editor.MakeIt.AgentWorkers;
        var queued = new List<IReadOnlyList<AgentChatActivity.Worker>>();
        var run = workers.Begin(["clip-paper"], queued.Add);
        workers.Report(new ClipAutopilotProgress.Checking(0), run);
        workers.Report(new ClipAutopilotProgress.Planned(0, 1), run);
        Assert.Equal(AgentChatActivity.WorkerState.Applying, Assert.Single(workers.Snapshot).State);
        workers.FinishApplying(0, true, run);

        Assert.Equal(AgentChatActivity.WorkerState.Done, Assert.Single(workers.Snapshot).State);
        var delivered = new List<AgentChatActivity.WorkerState>();
        chat.Changed += (_, _) => delivered.AddRange(chat.Activity.Workers.Select(worker => worker.State));
        foreach (var snapshot in queued) chat.UpdateWorkerActivity(snapshot);
        Assert.Equal(new[] { AgentChatActivity.WorkerState.Checking, AgentChatActivity.WorkerState.Applying, AgentChatActivity.WorkerState.Done }, delivered);
    }
    internal static string Root => SharedResources.ResolveRoot();

    /// <summary>The 80-word editor with clip c1 on words 10–40 (a suggestion when <paramref name="suggested"/>), and nothing to undo.</summary>
    internal static EditorViewModel Editor(bool suggested = false, string? title = "Old", int? score = null)
    {
        var editor = RewriteAutoFixTests.Editor();
        var clip = new ClipRange("c1", "w10", "w40", title, suggested ? ClipOrigin.Ai : ClipOrigin.Manual, suggested && score is not null ? "r1" : null, suggested && score is not null ? 0 : null, !suggested);
        var project = editor.Project with { Edits = editor.Project.Edits with { Clips = [clip] } };
        if (suggested && score is { } value)
            project = project with { Ai = new([Result([new AiClip(title ?? "", "", value, "w10", "w40")])]) };
        return new(project, now: () => new DateTimeOffset(2026, 11, 4, 0, 0, 0, TimeSpan.Zero));
    }

    internal static AiResult Result(IReadOnlyList<AiClip> clips) =>
        new("r1", DateTimeOffset.UnixEpoch, "stub", "model", ClipPreset.Best, null, null, new string('0', 64), clips);

    internal static ClipStyle Style(string preset = "auto") => ClipStyleCatalog.Load(Root).Find(preset).Style;
    internal static IReadOnlySet<string> Library => CaptionStyleLibrary.Load(Root).Styles.Select(style => style.Id).ToHashSet(StringComparer.Ordinal);

    /// <summary>A plan for words 10–40 with every kind of decision.</summary>
    internal static ClipAutopilotPlan Plan(int start = 10, int end = 40, int score = 8) => new()
    {
        StartWord = start, EndWord = end, Title = "Sleep wins", Hook = "Sleep beats coffee",
        Cuts = [new(start + 2, start + 2, ClipAutopilotCutKind.Filler, "a filler")],
        Corrections = [new(start + 4, "word" + (start + 4), "Coffee", "the name")],
        Rewrites = [new(start + 10, start + 11, "much clearer", "a stumble")],
        CaptionChoice = new("vox-bold", new("Inter", 800), ClipAutopilotCaptionCase.Upper, 3, "punchy"),
        ClipLookChoice = new(ClipLook.Warm, "warmth"),
        SpeedChoice = new(1.1, "pace"),
        Zooms = [new(start + 5, start + 7, 1.2, "emphasis")],
        MusicChoices = [new("Morning", "calm", "soft piano", "calm", 18)], MusicPick = 0,
        PostText = "Sleep first. #sleep", Score = score, Verdict = ClipAutopilotVerdict.Post, Seconds = 28,
        Questions = [new("Keep the intro?", "Yes", ["Yes", "No"])]
    };

    /// <summary>Stub services: the plan comes back at once (or after <paramref name="gate"/>), the voice answers with <paramref name="voice"/>.</summary>
    internal sealed class Stub
    {
        internal List<ClipAutopilotRequest> Requests { get; } = [];
        internal List<MakeItRewriteRequest> Voiced { get; } = [];
        internal Func<ClipAutopilotRequest, ClipAutopilotSeries> Series { get; set; } = _ => new([Plan()], [], []);
        internal bool StreamReadyPlans { get; set; }
        internal Func<IProgress<ClipAutopilotProgress>, Task>? ExerciseNotices { get; set; }
        internal Func<MakeItRewriteRequest, MakeItRewriteOutcome> Voice { get; set; } = _ => new(new MakeItRewriteResult.NeedsYou("Rewrite is waiting for you."));
        internal TaskCompletionSource? Gate { get; set; }
        internal bool VoiceReady { get; set; }
        internal string? Copied { get; private set; }
        internal List<(string Clip, IReadOnlyList<ExportAspect> Shapes)> Exports { get; } = [];
        internal string ExportFolder { get; } = Path.Combine(Path.GetTempPath(), "voxclip-make-it-" + Guid.NewGuid().ToString("N"));
        /// <summary>The looks the look row applies and offers (shared/looks/clip-looks.json).</summary>
        internal ClipLookLibrary Looks { get; set; } = ClipLookLibrary.Load(Root);
        /// <summary>Whether the editor has a Picture tab for the "All looks in Picture ›" chip; not yet on Windows.</summary>
        internal bool PictureTab { get; set; }

        /// <summary>The frames each plan was handed (null: text only, as before the picture).</summary>
        internal List<MakeItFrameSources?> FrameSources { get; } = [];
        /// <summary>Who the planner says the frames go to; with frames, each clip asks for its own, as the live planner does.</summary>
        internal MakeItFrameAi? Ai { get; set; }
        /// <summary>The frames each clip's send carried.</summary>
        internal List<ClipAutopilotFrames?> Sent { get; } = [];

        internal MakeItServices Services() => new(
            async (request, progress, frames, ct) =>
            {
                Requests.Add(request);
                if (ExerciseNotices is { } exercise) await exercise(progress);
                FrameSources.Add(frames);
                if (frames is not null && Ai is { } ai)
                {
                    var source = frames(ai);
                    IReadOnlyList<WordSpan> spans = request.Mode switch { ClipAutopilotMode.Clip clip => [clip.Span], ClipAutopilotMode.Clips clips => clips.Spans, _ => [] };
                    for (var index = 0; index < spans.Count; index++) Sent.Add(await source(index, spans[index], ct));
                }
                progress.Report(new ClipAutopilotProgress.Planning(0, 1));
                if (Gate is { } gate) await gate.Task.WaitAsync(ct);
                ct.ThrowIfCancellationRequested();
                var series = Series(request);
                if (StreamReadyPlans)
                    for (var index = series.Plans.Count - 1; index >= 0; index--)
                        progress.Report(new ClipAutopilotProgress.Ready(index, series.Plans.Count, series.Plans[index]));
                return series;
            },
            (rewrite, _) => { Voiced.Add(rewrite); return Task.FromResult(Voice(rewrite)); },
            () => VoiceReady,
            (clip, shapes, _) =>
            {
                Exports.Add((clip, shapes));
                Directory.CreateDirectory(ExportFolder);
                var files = shapes.Select(shape => Path.Combine(ExportFolder, clip + "-" + EditorViewModel.ShapeName(shape).Replace(':', 'x') + ".mp4")).ToArray();
                foreach (var file in files) File.WriteAllText(file, "");
                return Task.FromResult<IReadOnlyList<string>>(files);
            },
            text => Copied = text)
        { SharedRoot = Root, Prices = VoxClip.Core.Services.VoiceLab.VoiceLabPrices.Load(Root), Tones = RewriteToneCatalog.Load(Root), Looks = Looks, PictureTab = PictureTab };
    }

    internal static async Task<MakeItRun> RunAsync(EditorViewModel editor, Stub stub, string clip = "c1")
    {
        editor.MakeIt.Services ??= stub.Services();
        Assert.True(editor.MakeItPostable(clip));
        var run = editor.MakeIt.Run(clip)!;
        await run.Task!;
        return run;
    }

    [Fact]
    public async Task NoticeRenderingUsesASnapshotWhileThePlannerReports()
    {
        var editor = Editor();
        var stub = new Stub
        {
            ExerciseNotices = async progress =>
            {
                progress.Report(new ClipAutopilotProgress.SkillNotice(new("looks", "Using the shipped look.")));
                var active = Assert.IsType<MakeItRun>(editor.MakeIt.Run("c1"));
                using var render = active.SkillNotices.GetEnumerator();
                Assert.True(render.MoveNext());
                await Task.Run(() => progress.Report(new ClipAutopilotProgress.SkillNotice(new("post-text", "Using the shipped post copy."))),
                    TestContext.Current.CancellationToken);
                Assert.False(render.MoveNext());
            }
        };
        var run = await RunAsync(editor, stub);
        Assert.Equal(MakeItPhase.Ready, run.Phase);
        Assert.Equal(["Using the shipped look.", "Using the shipped post copy."], run.SkillNotices);
    }

    [Fact]
    public async Task TryAgainAfterFailedRunKeepsNoticesWhileANewRunClearsThem()
    {
        const string notice = "Using the shipped skill looks because your skill is unavailable.";
        var editor = Editor();
        var stub = new Stub
        {
            ExerciseNotices = progress =>
            {
                progress.Report(new ClipAutopilotProgress.SkillNotice(new("looks", notice)));
                return Task.CompletedTask;
            },
            Series = _ => throw LlmErrors.Create(LlmErrorKind.Timeout, "Transient failure")
        };
        var failed = await RunAsync(editor, stub);
        Assert.Equal(MakeItPhase.Failed, failed.Phase);
        Assert.Equal([notice], failed.SkillNotices);

        stub.ExerciseNotices = null;
        stub.Series = _ => new([Plan()], [], []);
        Assert.True(editor.RetryMakeItPostable(failed));
        var retried = Assert.IsType<MakeItRun>(editor.MakeIt.Run("c1"));
        await retried.Task!;
        Assert.NotSame(failed, retried);
        Assert.Equal(MakeItPhase.Ready, retried.Phase);
        Assert.Equal([notice], retried.SkillNotices);

        Assert.True(editor.MakeItPostable("c1"));
        var fresh = Assert.IsType<MakeItRun>(editor.MakeIt.Run("c1"));
        await fresh.Task!;
        Assert.NotSame(retried, fresh);
        Assert.Equal(MakeItPhase.Ready, fresh.Phase);
        Assert.Empty(fresh.SkillNotices);

        var panel = File.ReadAllText(Path.Combine(Path.GetDirectoryName(Root)!, "apps", "windows", "src", "VoxClip.WinUI", "Controls", "MakeItPanel.cs"));
        Assert.Contains("Editor.RetryMakeItPostable(run)", panel, StringComparison.Ordinal);
    }

    [Fact]
    public async Task OneClickAppliesEveryKindOfDecisionAndListsItInTheReview()
    {
        var editor = Editor();
        var stub = new Stub { VoiceReady = true };
        var run = await RunAsync(editor, stub);
        Assert.Equal(MakeItPhase.Ready, run.Phase);
        var project = editor.Project;
        var state = editor.State!;
        Assert.Contains("w12", state.CutWordIds);
        Assert.Equal("Coffee", state.Corrections["w14"]);
        Assert.Equal("vox-bold", project.Captions.StyleId);
        Assert.Equal("Sleep wins", state.Clips.Single().Title);
        Assert.Equal((ClipLook.Warm, 1.1), (ClipControlsProject.Controls("c1", project)!.Look, ClipControlsProject.Controls("c1", project)!.Speed));
        Assert.True(ClipHookTitle.Existing("c1", project) is not null, "the hook is a title card");
        Assert.Equal("Sleep first. #sleep", project.Share.Captions["c1"]);
        // The zoom applies as the clip's motion cue; this editor has no music sources, so music isn't applied and the review says so.
        Assert.Equal(["c1"], project.MotionCues.Select(cue => cue.ClipID));
        Assert.Empty(project.Music);
        var texts = run.Rows.Select(row => row.Text).ToArray();
        Assert.Contains("Cut “word12”", texts);
        Assert.Contains("Corrected “word14” → “Coffee”", texts);
        Assert.Contains("Claude chose the title “Sleep wins”", texts);
        Assert.Contains("Claude chose Warm", texts);
        Assert.Contains("Claude chose 1.1× speed", texts);
        Assert.Contains(texts, text => text.StartsWith("Claude chose vox-bold captions, UPPER, 3 per line", StringComparison.Ordinal));
        Assert.Contains("“much clearer” needs you", texts);
        var zoom = run.Rows.Single(row => row.Text.StartsWith("Zoom to ", StringComparison.Ordinal));
        Assert.Equal((true, Math.Max(0, project.MotionCues[0].SourceStart - 1)), (zoom.Undoable, zoom.Play));
        Assert.Contains("Claude suggests music “Morning”", texts);
        Assert.Equal(MakeItController.HookRowText("Sleep beats coffee", "Claude"), run.Rows[^2].Text);
        Assert.Equal(MakeItRowKind.Question, run.Rows[^1].Kind);
        Assert.Equal("Claude chose “Yes”", run.Rows[^1].Detail);
        Assert.Equal(["No"], run.Rows[^1].Options);
        Assert.All(run.Rows.Where(row => row.Kind == MakeItRowKind.Note), row => Assert.False(row.Undoable));
        Assert.Equal(["Reading the clip…", "Cutting 1 filler…", "Voicing 1 fix…", "Picking music…", "Ready to post."], run.Lines);
        Assert.StartsWith("Ready to post · ", editor.MakeItHeadline(run), StringComparison.Ordinal);
        Assert.EndsWith(" · score 8/10", editor.MakeItHeadline(run), StringComparison.Ordinal);
        Assert.Equal("Sleep beats coffee\n\nSleep first. #sleep", EditorViewModel.MakeItPostCopy(run));
        Assert.Contains("Claude's cut: 0:28 finished at 1.1×", editor.MakeItLengthNotes(run));
        // The request is the clip's span, with the style's note and the Auto tone offering the catalogue.
        var request = Assert.Single(stub.Requests);
        Assert.Equal(new WordSpan(10, 40), Assert.IsType<ClipAutopilotMode.Clip>(request.Mode).Span);
        Assert.Equal("Reword only what sounds wrong or what the tone needs.", request.Note);
        Assert.IsType<ClipAutopilotTone.Auto>(request.Tone);
    }

    private static (EditorViewModel Editor, ClipAutopilotPlan Plan) StoryPacingFixture()
    {
        var fixture = System.Text.Json.Nodes.JsonNode.Parse(FixtureLoader.ReadText("fixtures/autopilot/story-pacing.json"))!;
        var duration = fixture["wordDuration"]!.GetValue<double>();
        var words = fixture["starts"]!.AsArray().Select((value, index) =>
        {
            var start = value!.GetValue<double>();
            return new TimedWord($"w{index}", "synthetic", WordKind.Word, start, start + duration, null, null, null, null, TimingSource.Native);
        }).ToArray();
        var basis = Editor().Project;
        var clip = new ClipRange("c1", "w0", "w4", "Old", ClipOrigin.Manual, null, null, true,
            Parts: [new("a", "w0", "w3"), new("b", "w4", "w4")], Kind: StoryClipKind.Story);
        var before = basis.Edits with { Clips = [clip], ActiveClipId = "c1", PauseThresholdSeconds = .8 };
        var editor = new EditorViewModel(basis with { Edits = before, Transcript = basis.Transcript! with { Words = words } });
        var plan = Plan(0, 4) with { OrderedParts = [new(0, 3), new(4, 4)], Cuts = [], PauseCuts = [], Corrections = [],
            Rewrites = [], Zooms = [], MusicChoices = [], MusicPick = null, Hook = "" };
        return (editor, plan);
    }

    [Fact]
    public async Task StoryPacingPersistsAndUndoesWithTheWholePlan()
    {
        var (editor, plan) = StoryPacingFixture();
        var before = editor.Project.Edits;
        var run = await RunAsync(editor, new Stub { Series = _ => new([plan], [], []) });
        Assert.True(run.Phase == MakeItPhase.Ready, $"{run.Phase}: {run.Failure}");
        Assert.Contains(run.Rows, row => row.Id == "story-pacing");
        var project = editor.Project;
        var activeClip = Assert.Single(project.Edits.Clips, candidate => candidate.Id == project.Edits.ActiveClipId);
        var cuts = Assert.IsAssignableFrom<IReadOnlyDictionary<string, bool>>(activeClip.PacingPauseCuts);
        Assert.Equal(2, cuts.Count);
        Assert.All(cuts.Values, cut => Assert.True(cut));
        var data = Directory.CreateTempSubdirectory("voxclip-story-pacing-");
        try
        {
            var store = new ProjectStore();
            var path = Path.Combine(data.FullName, "story-pacing.voxclip");
            await store.SaveAsync(project, path, CancellationToken.None);
            var reopened = await store.LoadAsync(path, CancellationToken.None);
            var reopenedClip = Assert.Single(reopened.Project.Edits.Clips, candidate => candidate.Id == activeClip.Id);
            var reopenedCuts = Assert.IsAssignableFrom<IReadOnlyDictionary<string, bool>>(reopenedClip.PacingPauseCuts);
            Assert.Equal(cuts.OrderBy(pair => pair.Key), reopenedCuts.OrderBy(pair => pair.Key));
        }
        finally { data.Delete(true); }
        editor.Undo();
        Assert.False(editor.CanUndo);
        Assert.Equal(before, editor.Project.Edits);
        editor.Redo();
        var shortPause = Assert.Single(editor.TranscriptPauseMarkers.Pauses, pause => pause.AfterIndex == 1);
        Assert.Contains(shortPause.Id, editor.TranscriptPauseMarkers.CutIds);
        editor.Apply(new EditOperation.Toggle(shortPause.Id));
        Assert.Contains(editor.TranscriptPauseMarkers.Pauses, pause => pause.Id == shortPause.Id);
        Assert.DoesNotContain(shortPause.Id, editor.TranscriptPauseMarkers.CutIds);
    }

    [Fact]
    public async Task PacingRowUndoKeepsAnInterveningPauseRestore()
    {
        var (editor, plan) = StoryPacingFixture();
        var existing = Assert.Single(EditingAlgorithms.DetectPauses(editor.Words, .4), pause => pause.AfterIndex == 1);
        editor.Apply(new EditOperation.SetClipPacingPauseCuts("c1", new Dictionary<string, bool> { [existing.Id] = true }));
        var run = await RunAsync(editor, new Stub { Series = _ => new([plan], [], []) });
        Assert.Contains(run.Rows, row => row.Id == "story-pacing");
        editor.Apply(new EditOperation.Toggle(existing.Id));
        Assert.True(editor.MakeItUndo("story-pacing", run));
        var cuts = Assert.IsAssignableFrom<IReadOnlyDictionary<string, bool>>(
            Assert.Single(editor.Project.Edits.Clips, clip => clip.Id == run.ClipId).PacingPauseCuts);
        Assert.Equal(new KeyValuePair<string, bool>(existing.Id, false), Assert.Single(cuts));
    }

    [Fact]
    public async Task PacingRowUndoKeepsALaterManualRecut()
    {
        var (editor, plan) = StoryPacingFixture();
        var shortPause = Assert.Single(EditingAlgorithms.DetectPauses(editor.Words, .4), pause => pause.AfterIndex == 1);
        var run = await RunAsync(editor, new Stub { Series = _ => new([plan], [], []) });
        editor.Apply(new EditOperation.Toggle(shortPause.Id));
        editor.Apply(new EditOperation.Toggle(shortPause.Id));
        Assert.True(editor.MakeItUndo("story-pacing", run));
        var cuts = Assert.Single(editor.Project.Edits.Clips, clip => clip.Id == run.ClipId).PacingPauseCuts;
        Assert.Equal(new KeyValuePair<string, bool>(shortPause.Id, true), Assert.Single(cuts ?? new Dictionary<string, bool>()));
    }

    [Fact]
    public async Task TheWholeRunIsOneUndoStepAndEachDecisionUndoesOnItsOwn()
    {
        var editor = Editor();
        var before = editor.Project;
        var run = await RunAsync(editor, new Stub());
        Assert.Equal("Make it postable", editor.UndoActionName);
        editor.Undo();
        Assert.False(editor.CanUndo);
        Assert.Equal(before.Edits.CutWordIds, editor.Project.Edits.CutWordIds);
        Assert.Equal(before.Captions.StyleId, editor.Project.Captions.StyleId);
        Assert.Empty(editor.Project.ClipControls);
        Assert.Empty(editor.Project.ClipEffects);
        Assert.Empty(editor.Project.MotionCues);
        editor.Redo();
        // Undo on one row takes back that decision only, as its own step.
        var cut = run.Rows.First(row => row.Text == "Cut “word12”");
        Assert.True(editor.MakeItUndo(cut.Id, run));
        Assert.DoesNotContain("w12", editor.State!.CutWordIds);
        Assert.Equal("Coffee", editor.State.Corrections["w14"]);
        Assert.Equal(ClipLook.Warm, ClipControlsProject.Controls("c1", editor.Project)!.Look);
        Assert.True(run.Rows.First(row => row.Id == cut.Id).Undone);
        Assert.False(editor.MakeItUndo(cut.Id, run));
        var look = run.Rows.First(row => row.Change == MakeItChange.Look);
        Assert.True(editor.MakeItUndo(look.Id, run));
        Assert.Equal(ClipLook.Original, ClipControlsProject.Controls("c1", editor.Project)?.Look ?? ClipLook.Original);
        Assert.Equal(1.1, ClipControlsProject.Controls("c1", editor.Project)!.Speed);
        var zoom = run.Rows.First(row => row.Text.StartsWith("Zoom to ", StringComparison.Ordinal));
        Assert.Single(editor.Project.MotionCues);
        Assert.True(editor.MakeItUndo(zoom.Id, run));
        Assert.Empty(editor.Project.MotionCues);
        Assert.Equal(ClipLook.Original, ClipControlsProject.Controls("c1", editor.Project)?.Look ?? ClipLook.Original);
        editor.Undo();
        Assert.Single(editor.Project.MotionCues);
        editor.Undo();
        Assert.Equal(ClipLook.Warm, ClipControlsProject.Controls("c1", editor.Project)!.Look);
    }

    [Fact]
    public async Task UndoAllTakesBackEveryDecisionAsOneStepThePostTextToo()
    {
        var editor = Editor();
        var before = editor.Project;
        var run = await RunAsync(editor, new Stub());
        editor.MakeItUndoAll(run);
        Assert.Equal("Undo Make it postable", editor.UndoActionName);
        Assert.Equal(before.Edits.CutWordIds, editor.Project.Edits.CutWordIds);
        Assert.Empty(editor.Project.Edits.Corrections);
        Assert.Equal("Old", editor.State!.Clips.Single().Title);
        Assert.Equal(before.Captions.StyleId, editor.Project.Captions.StyleId);
        Assert.Empty(editor.Project.ClipEffects);
        Assert.False(editor.Project.Share.Captions.ContainsKey("c1"));
        Assert.Empty(editor.Project.MotionCues);
        Assert.Null(editor.MakeIt.Run("c1"));
        editor.Undo();
        Assert.Contains("w12", editor.State!.CutWordIds);
        editor.Undo();
        Assert.False(editor.CanUndo);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task VoicedWordingInvalidatesListenThrough(bool changesWords)
    {
        var project = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(Root, "fixtures", "voice-lab", "passage-render-v3.voxclip")));
        var original = Assert.Single(project.VoiceLab.Segments);
        var segment = original with { Enabled = false, Text = changesWords ? original.Text : new(original.Text!.Original, original.Text.Original) };
        var editor = new EditorViewModel(project with { VoiceLab = project.VoiceLab with { Segments = [segment] } });
        var plan = Plan(2, 7) with { Cuts = [], Corrections = [], Rewrites = [new(3, 4, "new words", "Clearer wording")],
            Questions = [], Zooms = [], MusicChoices = [], MusicPick = null, ListenThrough = new(true, null) };
        var stub = new Stub { VoiceReady = true, Series = _ => new([plan], [], []), Voice = _ =>
        {
            var next = editor.Project;
            Assert.True(editor.ReplaceProject(next with { VoiceLab = next.VoiceLab with { Segments = [segment with { Enabled = true }] } }, "Use take"));
            return new(new MakeItRewriteResult.Voiced([segment.Id]), 0);
        } };
        await RunAsync(editor, stub, "clip-main");
        Assert.True(Assert.Single(editor.Project.VoiceLab.Segments).Enabled);
        Assert.Equal(changesWords ? null : plan.ListenThrough, Assert.Single(editor.Project.Edits.Clips).ListenThrough);
    }

    [Fact]
    public async Task RerunningMakeItChecksAlreadyVoicedWording()
    {
        var project = ProjectSerialization.Deserialize(File.ReadAllText(Path.Combine(Root, "fixtures", "voice-lab", "passage-render-v3.voxclip")));
        Assert.True(Assert.Single(project.VoiceLab.Segments).Enabled);
        var editor = new EditorViewModel(project);
        var reply = JsonNode.Parse("""
            {"parts":[{"startWord":2,"endWord":7}],"title":"Fixture","score":9,"verdict":"post","scoreReason":"","not_in_take":"","hook":"",
             "corrections":[],"cuts":[],"pauseCuts":[],"rewrites":[],"tone":"none","toneSummary":"","lengthReason":"","captionStyle":"karaoke",
             "captionReason":"","captionFont":"","captionWeight":0,"captionCase":"asIs","wordsPerCaption":4,"look":"original","lookAmount":100,
             "lookFix":false,"lookAlternatives":[],"lookReason":"","speed":1,"speedReason":"","zooms":[],"music":[],"musicPick":0,"musicTrackId":"",
             "postText":"Synthetic post","questions":[],"frames":{"blur":[],"cover":{"id":"","reason":""}}}
            """);
        var connector = new ScriptedConnector(new[] { reply, JsonNode.Parse("""{"problems":[]}""") });
        var catalog = LlmCatalog.Load(Root);
        var service = new ClipAutopilotService(new LlmRunner(new EmptyKeys(), catalog, new Redactor()), catalog, Root);
        var stub = new Stub();
        editor.MakeIt.Services = stub.Services() with
        {
            Plan = async (request, progress, _, ct) => (await service.PlanAsync(request, connector, "synthetic", progress: progress.Report, ct: ct)).Series
        };
        await RunAsync(editor, stub, "clip-main");
        var check = Assert.Single(connector.Requests, request => request.SchemaName == "clip_listen_through");
        Assert.Equal("Part 1: today new words uh the clipper.", check.Instruction);
        Assert.Equal(project.VoiceLab.Segments, editor.Project.VoiceLab.Segments);
        Assert.True(Assert.Single(editor.Project.Edits.Clips).ListenThrough?.HoldsTogether);
    }

    [Fact]
    public async Task ThePriceIsTheCapAndEachRewriteGetsWhatIsLeft()
    {
        var editor = Editor();
        var stub = new Stub { VoiceReady = true, Voice = request => new(new MakeItRewriteResult.Voiced(["s1"]), 0.01m) };
        var plan = Plan() with { Rewrites = [new(20, 21, "much clearer", "a stumble"), new(30, 31, "far brighter", "a stumble")] };
        stub.Series = _ => new([plan], [], []);
        editor.MakeIt.Services = stub.Services();
        var cap = editor.MakeItCap("c1");
        Assert.NotNull(cap);
        Assert.Equal("✦ Make it postable · up to " + MakeItController.Dollars(cap!.Value), editor.MakeItTitle("c1"));
        var run = await RunAsync(editor, stub);
        Assert.Equal(cap, run.Cap);
        Assert.Equal([cap, cap - 0.01m], stub.Voiced.Select(request => request.Budget).ToArray());
        Assert.Equal(0.02m, run.Spent);
        Assert.Equal(0.02m, run.VoiceSpent);
        Assert.Contains("Voiced “much clearer” in your voice", run.Rows.Select(row => row.Text));
        Assert.True(run.Rows.First(row => row.Text == "Voiced “far brighter” in your voice").Undoable);
    }

    [Fact]
    public async Task AutomaticRewriteCountsEachAcceptedRequestEvenWhenCancelled()
    {
        var editor = Editor(suggested: true, score: 9);
        var budget = new MakeItBudget(1m);
        decimal? remainingWhileRunning = null;
        var stub = new Stub { VoiceReady = true, Voice = request =>
        {
            request.PurchaseSaved?.Invoke(null, 0.02m);
            request.PurchaseSaved?.Invoke(null, 0.03m);
            request.PurchaseSaved?.Invoke("saved-take", 0m);
            remainingWhileRunning = budget.Remaining;
            throw new OperationCanceledException();
        } };
        stub.Series = _ => new([Plan() with { Rewrites = [new(20, 21, "much clearer", "a stumble")] }], [], []);
        editor.MakeIt.Services = stub.Services();

        Assert.True(editor.MakeTopPostable(1, budget));
        await editor.MakeIt.WaitForSeriesAsync();

        Assert.Equal(0m, remainingWhileRunning);
        Assert.Equal(0.95m, budget.Remaining);
        Assert.Equal("saved-take", editor.MakeIt.Run("c1")?.PurchasedAssetId);
    }

    [Fact]
    public async Task ChatPostableRecordsNothingWhenTheProviderChargedNothing()
    {
        var editor = Editor();
        // The driver still reports its quoted estimate, but no request was accepted, so nothing was charged.
        var stub = new Stub { VoiceReady = true, Voice = _ =>
            new(new MakeItRewriteResult.NeedsYou("ElevenLabs declined the request. Nothing was charged."), 0.02m) };
        stub.Series = _ => new([Plan() with { Rewrites = [new(20, 21, "much clearer", "a stumble")] }], [], []);
        editor.MakeIt.Services = stub.Services();
        var offer = new AgentOffer("offer", AgentOfferKind.MakeItPostable, "Make it postable", "0.03", AgentOfferState.Offered, Target: "c1");
        var turn = new AgentTurn("turn", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Edit this", []),
            "claude-code", "fixture", "Offered a run", [], AgentTurnState.Pending, [], [offer], []);
        Assert.True(editor.ReplaceChatProject(AgentTurns.Record(turn, editor.Project, "thread"), "Chat update"));
        var video = new MakeItBudget(0.05m);
        video.Charge(0.02m);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject, cap: () => video);
        Assert.False(await editor.PurchaseMakeItPostableAsync(offer, 0.03m, chat,
            TestContext.Current.CancellationToken));

        Assert.Equal(0.03m, video.Remaining);
        Assert.Equal(0m, AgentOffers.Spent(editor.Project));
    }

    [Fact]
    public async Task ChatPostableUsesTheOfferCeilingAndSettlesOnlyActualSpend()
    {
        var editor = Editor();
        var stub = new Stub { VoiceReady = true, Voice = request =>
        {
            if (request.Budget < 0.02m) return new(new MakeItRewriteResult.OverCap(0.02m));
            request.PurchaseSaved!("stored-take", 0.02m);
            return new(new MakeItRewriteResult.Voiced(["stored-take"]), 0.03m);
        } };
        stub.Series = _ => new([Plan() with { Rewrites = [new(20, 21, "much clearer", "a stumble"), new(30, 31, "far brighter", "a stumble")] }], [], []);
        editor.MakeIt.Services = stub.Services();
        var offer = new AgentOffer("offer", AgentOfferKind.MakeItPostable, "Make it postable", "0.03", AgentOfferState.Offered, Target: "c1");
        var turn = new AgentTurn("turn", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Edit this", []),
            "claude-code", "fixture", "Offered a run", [], AgentTurnState.Pending, [], [offer], []);
        Assert.True(editor.ReplaceChatProject(AgentTurns.Record(turn, editor.Project, "thread"), "Chat update"));
        var video = new MakeItBudget(0.05m);
        video.Charge(0.02m);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject, cap: () => video);

        var leave = new ProjectLeaveBoundary(editor);
        var heldAtUpdate = new List<bool>();
        chat.Changed += (_, _) => heldAtUpdate.Add(leave.HasBusyWork);
        Assert.True(await editor.PurchaseMakeItPostableAsync(offer, 0.03m, chat,
            TestContext.Current.CancellationToken));

        Assert.Equal([0.03m, 0.01m], stub.Voiced.Select(request => request.Budget).ToArray());
        Assert.Equal(0.01m, video.Remaining);
        Assert.Null(video.Needed);
        Assert.Equal(0.02m, AgentOffers.Spent(editor.Project));
        Assert.Equal("stored-take", Assert.Single(Assert.Single(editor.Project.AgentThread!.Turns).Offers).AssetId);
        Assert.NotEmpty(heldAtUpdate);
        Assert.All(heldAtUpdate, held => Assert.True(held));
    }

    [Fact]
    public async Task AVoiceStepPastTheCapKeepsTheWordsAndSaysWhy()
    {
        var editor = Editor();
        var stub = new Stub { VoiceReady = true, Voice = _ => new(new MakeItRewriteResult.OverCap(0.31m)) };
        var run = await RunAsync(editor, stub);
        var row = run.Rows.Single(row => row.Change == MakeItChange.Phrase);
        Assert.Equal((MakeItRowKind.Note, "Kept your words for “much clearer”", "The next take ($0.31) would pass this click's cap. Your paid takes stay in Rewrite."),
            (row.Kind, row.Text, row.Detail));
        Assert.False(row.Undoable);
        Assert.Equal((20, 21), row.Words);
        Assert.Equal(0m, run.Spent);
    }

    [Fact]
    public async Task NothingThatCostsMoneyMeansNoAmountOnTheButtonAndNoVoiceIsSent()
    {
        var editor = Editor();
        var stub = new Stub { VoiceReady = false };
        editor.MakeIt.Services = stub.Services();
        Assert.Null(editor.MakeItCap("c1"));
        Assert.Equal("✦ Make it postable", editor.MakeItTitle("c1"));
        var run = await RunAsync(editor, stub);
        Assert.Null(run.Cap);
        Assert.Empty(stub.Voiced);
        Assert.Equal("Claude suggests “much clearer”", run.Rows.Single(row => row.Change == MakeItChange.Phrase).Text);
        // A style that never rewords prices nothing either, and keeps the words.
        var never = Editor();
        never.ChooseClipStyle(Style() with { Rewording = "off" }, Library, collapse: true);
        never.MakeIt.Services = new Stub { VoiceReady = true }.Services();
        Assert.Null(never.MakeItCap("c1"));
    }

    [Fact]
    public async Task AQuestionShowsItsPrePickedAnswerNeverBlocksAndAnotherAnswerReplans()
    {
        var editor = Editor();
        var stub = new Stub();
        var run = await RunAsync(editor, stub);
        Assert.Equal(MakeItPhase.Ready, run.Phase);
        var question = run.Rows.Single(row => row.Kind == MakeItRowKind.Question);
        editor.MakeItChangeRow(question.Id, run);
        Assert.Equal(question.Id, run.OpenChoice);
        Assert.True(editor.MakeItAnswer("No", question.Question, run));
        var again = editor.MakeIt.Run("c1")!;
        await again.Task!;
        Assert.Equal(2, stub.Requests.Count);
        Assert.EndsWith("For “Keep the intro?” the creator chose “No”.", stub.Requests[1].Note, StringComparison.Ordinal);
        Assert.Null(stub.Requests.Count > 2 ? stub.Requests[2].Note : null);
    }

    [Fact]
    public async Task ASuggestedClipIsKeptFirstInTheSameUndoStep()
    {
        var editor = Editor(suggested: true);
        Assert.Single(editor.SuggestedClips);
        await RunAsync(editor, new Stub());
        Assert.Empty(editor.SuggestedClips);
        Assert.True(editor.State!.Clips.Single().Selected);
        Assert.Equal("Make it postable", editor.UndoActionName);
        editor.Undo();
        Assert.False(editor.CanUndo);
        Assert.Single(editor.SuggestedClips);
    }

    [Fact]
    public async Task ProjectSwitchWaitsThroughPlanningAndVoiceApplication()
    {
        var editor = Editor();
        var leave = new ProjectLeaveBoundary(editor);
        var stub = new Stub { Gate = new(), VoiceReady = true };
        var duringVoice = false;
        stub.Voice = _ =>
        {
            duringVoice = leave.HasBusyWork;
            return new(new MakeItRewriteResult.NeedsYou("fixture"));
        };
        editor.MakeIt.Services = stub.Services();

        Assert.True(editor.MakeItPostable("c1"));
        var refused = await Record.ExceptionAsync(() => leave.BeginAsync(() => Task.CompletedTask));
        leave.Resume();
        stub.Gate.SetResult();
        await editor.MakeIt.Run("c1")!.Task!;

        Assert.IsType<ProjectLeaveHeldException>(refused);
        Assert.True(duringVoice);
        await leave.BeginAsync(() => Task.CompletedTask);
    }

    [Fact]
    public async Task StopEndsAtTheNextSafePointAndKeepsWhatIsDone()
    {
        var editor = Editor();
        var stub = new Stub { Gate = new() };
        editor.MakeIt.Services = stub.Services();
        Assert.True(editor.MakeItPostable("c1"));
        var run = editor.MakeIt.Run("c1")!;
        Assert.True(run.Running);
        Assert.False(editor.CanMakeItPostable("c1"));
        editor.StopMakeIt();
        await run.Task!;
        Assert.Equal(MakeItPhase.Stopped, run.Phase);
        Assert.False(editor.CanUndo);
        Assert.Contains("Stopping after this step…", run.Lines);
        // Stop during the voice step keeps what was applied, as one step.
        var second = Editor();
        var voiced = new Stub { VoiceReady = true };
        second.MakeIt.Services = voiced.Services();
        voiced.Voice = _ => { second.StopMakeIt(); return new(new MakeItRewriteResult.NeedsYou("stopped")); };
        voiced.Series = _ => new([Plan() with { Rewrites = [new(20, 21, "much clearer", "a"), new(30, 31, "far brighter", "b")] }], [], []);
        var stopped = await RunAsync(second, voiced);
        Assert.Equal(MakeItPhase.Stopped, stopped.Phase);
        Assert.Single(voiced.Voiced);
        Assert.Contains("w12", second.State!.CutWordIds);
        Assert.Equal("Make it postable", second.UndoActionName);
    }

    [Fact]
    public async Task AnUndoWhileTheRunHoldsItsStepStopsIt()
    {
        var editor = Editor();
        var stub = new Stub { VoiceReady = true };
        editor.MakeIt.Services = stub.Services();
        stub.Voice = _ => { editor.Undo(); return new(new MakeItRewriteResult.NeedsYou("undone")); };
        stub.Series = _ => new([Plan() with { Rewrites = [new(20, 21, "much clearer", "a"), new(30, 31, "far brighter", "b")] }], [], []);
        var run = await RunAsync(editor, stub);
        Assert.Equal(MakeItPhase.Stopped, run.Phase);
        Assert.Single(stub.Voiced);
    }

    [Fact]
    public async Task TheCreatorsEditWhileClaudePlansIsItsOwnStep()
    {
        var editor = Editor();
        var stub = new Stub { Gate = new() };
        editor.MakeIt.Services = stub.Services();
        Assert.True(editor.MakeItPostable("c1"));
        Assert.True(editor.ApplyBatch([new EditOperation.SetWordCuts(["w50"], true)]));
        stub.Gate.SetResult();
        await editor.MakeIt.Run("c1")!.Task!;
        Assert.Equal("Make it postable", editor.UndoActionName);
        editor.Undo();
        Assert.Contains("w50", editor.State!.CutWordIds);
        Assert.DoesNotContain("w12", editor.State.CutWordIds);
        editor.Undo();
        Assert.False(editor.CanUndo);
    }

    [Fact]
    public async Task TheLookAndSpeedChipsApplyAtOnceAndUndoGoesBackToBeforeTheRun()
    {
        var editor = Editor();
        var run = await RunAsync(editor, new Stub());
        var speed = run.Rows.Single(row => row.Change == MakeItChange.Speed);
        Assert.Equal(["0.75×", "1×", "1.25×", "1.5×", "2×"], speed.Options);
        editor.MakeItChangeRow(speed.Id, run);
        Assert.Equal(speed.Id, run.OpenChoice);
        Assert.True(editor.MakeItChoose("1.25×", speed.Id, run));
        Assert.Null(run.OpenChoice);
        Assert.Equal(1.25, ClipControlsProject.Controls("c1", editor.Project)!.Speed);
        Assert.Equal("Change speed", editor.UndoActionName);
        Assert.Equal("You chose 1.25× speed", run.Rows.Single(row => row.Id == speed.Id).Text);
        var look = run.Rows.Single(row => row.Change == MakeItChange.Look);
        // Looks spec §9.6: same-category looks, As filmed (its one name on both platforms) and the other amounts; no Picture tab yet.
        Assert.Equal(["Golden Hour", "Peach Tone", "As filmed", "50%", "70%", "85%"], look.Options);
        Assert.True(editor.MakeItChoose("70%", look.Id, run));
        Assert.Equal(("warm", 70), (ClipControlsProject.Controls("c1", editor.Project)!.ColorGrade?.Preset, ClipControlsProject.Controls("c1", editor.Project)!.ColorGrade?.Amount));
        Assert.Equal("You chose Warm at 70%", run.Rows.Single(row => row.Id == look.Id).Text);
        Assert.False(editor.MakeItChoose("Neon Dream", look.Id, run), "a look the library doesn't have is no choice");
        Assert.True(editor.MakeItChoose("Golden Hour", look.Id, run));
        Assert.Equal("goldenHour", ClipControlsProject.Controls("c1", editor.Project)!.ColorGrade?.Preset);
        Assert.Equal(["Warm", "Peach Tone", "As filmed", "50%", "70%", "85%"], run.Rows.Single(row => row.Id == look.Id).Options);
        Assert.True(editor.MakeItUndo(speed.Id, run));
        Assert.Equal(1, ClipControlsProject.Controls("c1", editor.Project)!.Speed);
        Assert.Equal("goldenHour", ClipControlsProject.Controls("c1", editor.Project)!.ColorGrade?.Preset);
        // The original look at 1× adds no row.
        var plain = Editor();
        var stub = new Stub { Series = _ => new([Plan() with { ClipLookChoice = ClipAutopilotPlan.Look.Original, SpeedChoice = new(1, "fine") }], [], []) };
        var quiet = await RunAsync(plain, stub);
        Assert.DoesNotContain(quiet.Rows, row => row.Change is MakeItChange.Look or MakeItChange.Speed);
    }

    /// <summary>Looks spec §9.6 and §11.6, the regression (twin of the Mac test): Claude's Warm Print at 70% with the Fix replaces the
    /// clip's whole colour state, the row names it with Claude's alternatives first under Change, and the row's Undo puts back the
    /// clip's look, fine-tuning and grade byte for byte. With no frames there is no measurement, so the clip's own Fix stays.</summary>
    [Fact]
    public async Task UndoAfterClaudesLookRestoresTheWholeColourState()
    {
        var editor = Editor();
        var tuned = ClipControlsProject.Controls("c1", editor.Project)! with
        {
            Look = ClipLook.Muted, ColorAdjustments = new(12, -8, 0, 20),
            ColorGrade = new() { Amount = 80, Exposure = 15, Temperature = -10, Highlights = -20, Vibrance = 30, Fade = 10 },
        };
        Assert.True(editor.ReplaceProject(ClipControlsProject.Setting(tuned, editor.Project), "Fine-tune"));
        var before = ClipColorState.Of(ClipControlsProject.Controls("c1", editor.Project)!);
        var saved = ProjectSerialization.Serialize(editor.Project);
        var stub = new Stub
        {
            PictureTab = true,
            Series = _ => new([Plan() with
            {
                ClipLookChoice = new("warmPrint", "Soft window light suits a memory") { Amount = 70, Fix = true, Alternatives = ["goldenHour", "bw"] },
            }], [], []),
        };
        var run = await RunAsync(editor, stub);
        var after = ClipControlsProject.Controls("c1", editor.Project)!;
        Assert.Equal(new ClipLookMatch(stub.Looks.Look("warmPrint")!, false), stub.Looks.Match(after));
        Assert.Equal(("warmPrint", 70), (after.ColorGrade?.Preset, after.ColorGrade?.Amount));
        Assert.Equal(new ClipColorFix(15, -10, 0), after.ColorGrade!.Fix);
        var row = run.Rows.Single(item => item.Change == MakeItChange.Look);
        Assert.Equal(("Claude chose Warm Print at 70%", "Soft window light suits a memory", true), (row.Text, row.Detail, row.Undoable));
        Assert.Equal(["✦ Golden Hour", "✦ B&W", "Vintage Fade"], row.Options.Take(3));
        Assert.Equal(MakeItController.AllLooks, row.Options[^1]);
        Assert.Contains("As filmed", row.Options);
        Assert.Contains("100%", row.Options);
        Assert.DoesNotContain("70%", row.Options);
        var ran = editor.Project;
        Assert.True(editor.MakeItUndo(row.Id, run));
        // Only the colour goes back, and it is the clip's colour before the run, byte for byte.
        var expected = ClipControlsProject.Setting(before.Applied(ClipControlsProject.Controls("c1", ran)!), ran) with { ModifiedAt = editor.Project.ModifiedAt };
        Assert.Equal(ProjectSerialization.Serialize(expected), ProjectSerialization.Serialize(editor.Project));
        var original = ClipControlsProject.Controls("c1", ProjectSerialization.Deserialize(saved))!;
        var restored = ClipControlsProject.Controls("c1", editor.Project)!;
        Assert.Equal(ClipColorState.Of(original), ClipColorState.Of(restored));
        Assert.Equal(before, ClipColorState.Of(restored));
        Assert.Equal(System.Text.Json.JsonSerializer.Serialize(original.ColorAdjustments), System.Text.Json.JsonSerializer.Serialize(restored.ColorAdjustments));
        Assert.Equal(System.Text.Json.JsonSerializer.Serialize(original.ColorGrade), System.Text.Json.JsonSerializer.Serialize(restored.ColorGrade));
    }

    /// <summary>Looks spec §9.4: a look this build doesn't have comes back as As filmed, and the row says so.</summary>
    [Fact]
    public async Task AnUnavailableLookIsKeptAsFilmedAndSaysSo()
    {
        var editor = Editor();
        var stub = new Stub
        {
            Series = _ => new([Plan() with
            {
                ClipLookChoice = ClipAutopilotPlan.Look.Original,
                Repairs = [new("lookUnavailable", false, "unknown look “Neon”; original")],
            }], [], []),
        };
        var run = await RunAsync(editor, stub);
        var row = run.Rows.Single(item => item.Change == MakeItChange.Look);
        Assert.Equal(("Claude's look wasn't available; kept as filmed", false), (row.Text, row.Undoable));
        Assert.Equal(new ClipColorState(), ClipColorState.Of(ClipControlsProject.Controls("c1", editor.Project)!));
    }

    [Fact]
    public async Task TheHookIsATitleCardWithInlineChangeAndUndo()
    {
        var editor = Editor();
        var run = await RunAsync(editor, new Stub());
        var hook = run.Rows.Single(row => row.Change == MakeItChange.Hook);
        Assert.Equal((MakeItRowKind.Choice, MakeItController.HookDetail, true), (hook.Kind, hook.Detail, hook.Undoable));
        editor.MakeItChangeRow(hook.Id, run);
        Assert.Equal(hook.Id, run.OpenChoice);
        Assert.True(editor.MakeItSetHook("  Coffee loses  ", hook.Id, run));
        Assert.Equal("Change hook", editor.UndoActionName);
        Assert.Equal("Coffee loses", ClipHookTitle.Existing("c1", editor.Project)!.Value.GetProperty("text").GetString());
        Assert.Equal("You chose the hook “Coffee loses”", run.Rows.Single(row => row.Id == hook.Id).Text);
        Assert.Equal("Coffee loses\n\nSleep first. #sleep", EditorViewModel.MakeItPostCopy(run));
        Assert.False(editor.MakeItSetHook("Coffee loses", hook.Id, run));
        Assert.True(editor.MakeItUndo(hook.Id, run));
        Assert.Null(ClipHookTitle.Existing("c1", editor.Project));
        Assert.Equal("Sleep first. #sleep", EditorViewModel.MakeItPostCopy(run));
    }

    [Fact]
    public async Task TheClipStyleDecidesWhatThePlannerMayChange()
    {
        var editor = Editor();
        var library = Library;
        editor.ChooseClipStyle(Style() with { Captions = "off", Rewording = "off", MaxLengthSec = 20, Shapes = ["1:1"] }, library, collapse: true);
        var style = editor.MakeItStyle;
        Assert.Equal((false, false, 20, "as-said"), (style.Captions, style.Rewrites, style.MaxSeconds, style.Tone));
        Assert.Equal([ExportAspect.Square], style.Shapes);
        var stub = new Stub { VoiceReady = true };
        var captions = editor.Project.Captions;
        var run = await RunAsync(editor, stub);
        Assert.Equal(captions.StyleId, editor.Project.Captions.StyleId);
        Assert.Empty(stub.Voiced);
        Assert.Equal(("Claude suggests “much clearer”", "This clip style keeps your words."),
            (run.Rows.Single(row => row.Change == MakeItChange.Phrase).Text, run.Rows.Single(row => row.Change == MakeItChange.Phrase).Detail));
        var request = stub.Requests.Single();
        Assert.Equal("Keep the finished clip at most 20 s. Never reword the speaker: no rewrites.", request.Note);
        Assert.IsType<ClipAutopilotTone.AsSaid>(request.Tone);
        Assert.Contains("⚠ Longer than this clip style's 20 s", editor.MakeItLengthNotes(run));
        Assert.Equal("Export · 1:1", editor.MakeItExportTitle);
        // A fixed caption style is the planner's styleId; a fixed tone is sent as that tone.
        var pinned = Editor();
        pinned.ChooseClipStyle(Style() with { Captions = "pill", Tone = "viral-youtuber" }, library, collapse: true);
        Assert.Equal("pill", pinned.MakeItStyle.CaptionPreference?.StyleId);
        pinned.MakeIt.Services = new Stub().Services();
        var tone = Assert.IsType<ClipAutopilotTone.Fixed>(pinned.MakeItRequest("c1")!.Tone);
        Assert.Equal("viral-youtuber", tone.Tone.Id);
    }

    private sealed class SeriesLookConnector(string winner, string other) : ILlmConnector
    {
        public ConnectorId Id => ConnectorId.Ollama;
        public Task<ConnectorStatus> GetStatusAsync(CancellationToken ct) => Task.FromResult<ConnectorStatus>(new ConnectorStatus.Ready());
        public Task<IReadOnlyList<LlmModel>> GetModelsAsync(bool refresh, CancellationToken ct) => Task.FromResult<IReadOnlyList<LlmModel>>([]);
        public Task<int?> GetContextTokensAsync(string model, CancellationToken ct) => Task.FromResult<int?>(128_000);
        public Task<RawCompletion> SendAsync(LlmRequest request, string model, CancellationToken ct)
        {
            if (request.SchemaName == "clip_listen_through")
                return Task.FromResult(new RawCompletion("""{"problems":[]}""", null, model, new StopKind.Complete(), null, null));
            var span = System.Text.RegularExpressions.Regex.Match(request.Instruction, @"from word (\d+) to word (\d+)");
            var start = int.Parse(span.Groups[1].Value, System.Globalization.CultureInfo.InvariantCulture);
            var end = int.Parse(span.Groups[2].Value, System.Globalization.CultureInfo.InvariantCulture);
            var middle = start == 20;
            var reply = $$"""
                {"parts":[{"startWord":{{start}},"endWord":{{end}}}],"kind":"stretch","not_in_take":"",
                 "title":"Series clip","hook":"","postText":"Series clip.","score":{{9 - start / 20}},"verdict":"post","scoreReason":"",
                 "captionStyle":"vox-bold","captionReason":"","captionFont":"Roboto","captionWeight":900,"captionCase":"upper","wordsPerCaption":3,
                 "look":"{{(middle ? other : winner)}}","lookAmount":{{(middle ? 85 : 80)}},"lookFix":false,
                 "lookReason":"{{(middle ? "The film look" : "The series light")}}","lookAlternatives":["airy"],
                 "corrections":[],"cuts":[],"pauseCuts":[],"rewrites":[],"tone":"none","toneSummary":"","lengthReason":"",
                 "speed":1,"speedReason":"","zooms":[],"music":[],"musicPick":0,"musicTrackId":"","questions":[],
                 "frames":{"blur":[],"cover":{"id":"","reason":""} } }
                """;
            return Task.FromResult(new RawCompletion(reply, null, model, new StopKind.Complete(), null, null));
        }
    }

    private sealed class NoSeriesKeys : IKeyProvider
    {
        public Task<string?> GetKeyAsync(string account, CancellationToken ct) => throw new InvalidOperationException("No key reads allowed");
    }

    [Theory]
    [InlineData("goldenHour", "Claude chose Golden Hour at 80%")]
    [InlineData("original", "Claude chose As filmed")]
    [InlineData("originalWithUnknown", "Claude chose As filmed")]
    public async Task StreamedSeriesUsesTheAssembledLookAndItsUndo(string choice, string label)
    {
        var winner = choice == "goldenHour" ? choice : "original";
        var source = RewriteAutoFixTests.Editor().Project;
        var ids = new[] { "s1", "s2", "s3" };
        var clips = new[] { 0, 20, 40 }.Select((start, index) =>
            new ClipRange(ids[index], "w" + start, "w" + (start + 9), null, ClipOrigin.Ai, "r1", index, false)).ToArray();
        var project = source with
        {
            Ai = new([Result(clips.Select((clip, index) => new AiClip("Clip", "", 9 - index, clip.StartWordId, clip.EndWordId)).ToArray())]),
            Edits = source.Edits with { Clips = clips },
        };
        var before = ids.Select((_, index) => new ClipColorState(ClipLook.Warm, new(0, 0, 0, 15 + index),
            new() { Preset = "warmPrint", Amount = 40 + index, Exposure = 12 + index })).ToArray();
        for (var index = 0; index < ids.Length; index++) project = before[index].SettingOn(ids[index], project);
        var editor = new EditorViewModel(project);
        var catalog = LlmCatalog.Load(Root);
        var connector = new SeriesLookConnector(winner, choice == "originalWithUnknown" ? "not-a-look" : "warmPrint");
        var planner = new ClipAutopilotService(new LlmRunner(new NoSeriesKeys(), catalog, new Redactor()), catalog, Root);
        var services = new Stub().Services();
        var finishPlanning = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        editor.MakeIt.Services = services with
        {
            Plan = async (request, progress, _, ct) =>
            {
                var result = await planner.PlanAsync(request, connector, "fixture", progress: progress.Report, ct: ct);
                await finishPlanning.Task.WaitAsync(ct);
                return result.Series;
            },
        };
        Assert.True(editor.MakeTopPostable(3));
        try
        {
            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
            while (editor.MakeIt.Run(ids[0])?.Phase != MakeItPhase.Ready) await Task.Delay(10, timeout.Token);
            Assert.True(editor.MakeIt.Run(ids[0])!.SeriesColourPending);
            var pending = Assert.Single(editor.MakeIt.AgentWorkers.Snapshot, worker => worker.Id == ids[0]);
            Assert.Equal(AgentChatActivity.WorkerState.Applying, pending.State);
            Assert.Null(pending.EndedAt);
        }
        finally { finishPlanning.TrySetResult(); }
        await editor.MakeIt.WaitForSeriesAsync();
        Assert.All(ids, id => Assert.Equal(MakeItPhase.Ready, editor.MakeIt.Run(id)?.Phase));
        Assert.All(editor.MakeIt.AgentWorkers.Snapshot, worker => Assert.Equal(AgentChatActivity.WorkerState.Done, worker.State));

        ClipColorState Colour(string id) => ClipColorState.Of(ClipControlsProject.Controls(id, editor.Project)!);
        var expected = ids.Select(id => ClipColorState.Of(ClipControlsProject.Controls(id, project)!.WithLook(services.Looks!.Look(winner)!, 80))).ToArray();
        Assert.Equal(expected, ids.Select(Colour));
        for (var index = 0; index < ids.Length; index++)
        {
            Assert.True(editor.SetScope(ids[index]) || editor.Picture.ClipId == ids[index]);
            Assert.Equal(winner, editor.Picture.Pick?.LookId);
            var run = editor.MakeIt.Run(ids[index])!;
            var row = Assert.Single(run.Rows, item => item.Change == MakeItChange.Look);
            Assert.Equal((label, "The series light", true), (row.Text, row.Detail, row.Undoable));
            Assert.NotEmpty(row.Options);
            Assert.Equal(winner != "original", row.Options.Contains("70%"));
            Assert.True(editor.MakeItUndo(row.Id, run));
            Assert.Equal(before[index], Colour(ids[index]));
        }
        foreach (var _ in ids) editor.Undo();
        Assert.Equal(expected, ids.Select(Colour));
        for (var count = ids.Length - 1; count >= 0; count--)
        {
            editor.Undo();
            Assert.Equal(count, ids.Select((id, index) => Colour(id) == expected[index]).Count(matches => matches));
        }
        Assert.Equal(before, ids.Select(Colour));
        Assert.False(editor.CanUndo);
    }

    [Fact]
    public void ASeriesSetupFailureDoesNotHoldTheProjectOpen()
    {
        var fixture = RewriteAutoFixTests.Editor().Project;
        var suggestion = new AiClip("One thought", "", 9, "w20", "w29");
        var project = fixture with
        {
            Ai = new([Result([suggestion])]),
            Edits = fixture.Edits with { Clips = [new("s1", "w20", "w29", null, ClipOrigin.Ai, "r1", 0, false)] },
        };
        var editor = new EditorViewModel(project);
        var setupError = new InvalidOperationException("Can't read voice availability.");
        editor.MakeIt.Services = new Stub().Services() with { VoiceAvailable = () => throw setupError };

        Assert.Same(setupError, Record.Exception(() => editor.MakeTopPostable(1)));
        Assert.False(editor.HasProjectWorkInFlight);
    }

    [Fact]
    public async Task MakeTopThreeIsOneClipsRequestAndOneStepPerClip()
    {
        var editor = RewriteAutoFixTests.Editor();
        AiClip Clip(int start, int score) => new("Clip " + start, "", score, "w" + start, "w" + (start + 9));
        var project = editor.Project with
        {
            Ai = new([Result([Clip(0, 5), Clip(20, 9), Clip(40, 7), Clip(60, 2)])]),
            Edits = editor.Project.Edits with
            {
                Clips = new[] { 0, 20, 40, 60 }.Select((start, index) => new ClipRange("s" + index, "w" + start, "w" + (start + 9), null, ClipOrigin.Ai, "r1", index, false)).ToArray()
            }
        };
        editor = new(project, now: () => new DateTimeOffset(2026, 11, 4, 0, 0, 0, TimeSpan.Zero));
        Assert.Equal(["s1", "s2", "s0", "s3"], editor.RankedSuggestions.Select(clip => clip.Id).ToArray());
        var stub = new Stub
        {
            Gate = new(),
            Series = request => new(((ClipAutopilotMode.Clips)request.Mode).Spans.Select(range => Plan(range.Start, range.End) with { Rewrites = [], Cuts = [new(range.Start + 1, range.Start + 1, ClipAutopilotCutKind.Filler, "um")], Corrections = [], Zooms = [], Questions = [] }).ToArray(), [], [])
        };
        var services = stub.Services();
        editor.MakeIt.Services = services with
        {
            Plan = async (request, progress, frames, cancellation) =>
            {
                progress.Report(new ClipAutopilotProgress.Planning(0, 3));
                progress.Report(new ClipAutopilotProgress.Planning(1, 3));
                var beforeRetry = DateTimeOffset.UtcNow.AddSeconds(2);
                progress.Report(new ClipAutopilotProgress.WaitingForRateLimit(0, 2));
                var workers = editor.MakeIt.AgentWorkers.Snapshot;
                Assert.Equal(new[] { 1, 2 }, workers.Select(worker => worker.ClipNumber));
                Assert.Equal(AgentChatActivity.WorkerState.WaitingForRateLimit, workers[0].State);
                Assert.InRange(workers[0].RetryAt!.Value, beforeRetry, DateTimeOffset.UtcNow.AddSeconds(2));
                Assert.Equal(AgentChatActivity.WorkerState.Planning, workers[1].State);
                progress.Report(new ClipAutopilotProgress.Planning(0, 3));
                progress.Report(new ClipAutopilotProgress.Checking(0));
                Assert.Equal(AgentChatActivity.WorkerState.Checking, editor.MakeIt.AgentWorkers.Snapshot[0].State);
                progress.Report(new ClipAutopilotProgress.Planning(2, 3));
                var series = await services.Plan(request, progress, frames, cancellation);
                for (var index = 0; index < series.Plans.Count; index++)
                    progress.Report(new ClipAutopilotProgress.Planned(index, series.Plans.Count));
                return series;
            },
        };
        Assert.True(editor.CanMakeTopPostable);
        Assert.True(editor.MakeTopPostable());
        var leave = new ProjectLeaveBoundary(editor);
        var refused = await Record.ExceptionAsync(() => leave.BeginAsync(() => Task.CompletedTask));
        leave.Resume();
        stub.Gate.SetResult();
        await editor.MakeIt.WaitForSeriesAsync();
        Assert.IsType<ProjectLeaveHeldException>(refused);
        var request = Assert.Single(stub.Requests);
        Assert.Equal([new WordSpan(20, 29), new WordSpan(40, 49), new WordSpan(0, 9)], ((ClipAutopilotMode.Clips)request.Mode).Spans);
        Assert.Equal(["s1", "s2", "s0"], editor.MakeIt.Series);
        Assert.Equal(3, editor.MakeIt.AgentWorkers.Snapshot.Count);
        Assert.All(editor.MakeIt.AgentWorkers.Snapshot, worker =>
        {
            Assert.Equal(AgentChatActivity.WorkerState.Done, worker.State);
            Assert.NotNull(worker.EndedAt);
        });
        Assert.All(editor.MakeIt.Series, id => Assert.Equal(MakeItPhase.Ready, editor.MakeIt.Run(id)!.Phase));
        Assert.Single(editor.SuggestedClips);
        // One step per clip: three undos take back the three runs, the clip kept with each.
        for (var index = 0; index < 3; index++) { Assert.Equal("Make it postable", editor.UndoActionName); editor.Undo(); }
        Assert.False(editor.CanUndo);
        Assert.Equal(4, editor.SuggestedClips.Count);
    }

    [Theory]
    [InlineData("same", 1)]
    [InlineData("two", 2)]
    [InlineData("saved", 0)]
    [InlineData("free", 1)]
    [InlineData("missing", 1)]
    [InlineData("deleted", 1)]
    [InlineData("legacy", 0)]
    [InlineData("wording", 1)]
    [InlineData("order", 2)]
    [InlineData("descriptor", 2)]
    public async Task SeriesSharesMusicByMood(string scenario, int expected)
    {
        var editor = RewriteAutoFixTests.Editor();
        var starts = new[] { 0, 20, 40 };
        var project = editor.Project with
        {
            Ai = new([Result(starts.Select(start => new AiClip("Clip " + start, "", 9 - start / 20, "w" + start, "w" + (start + 9))).ToArray())]),
            Edits = editor.Project.Edits with
            {
                Clips = starts.Select((start, index) => new ClipRange("s" + index, "w" + start, "w" + (start + 9), null, ClipOrigin.Ai, "r1", index, false,
                    Parts: index == 1 ? [new("part-1", "w" + (start + 7), "w" + (start + 9)), new("part-2", "w" + start, "w" + (start + 2))] : null,
                    Kind: index == 1 ? StoryClipKind.Story : null)).ToArray()
            }
        };
        editor = new(project);
        var data = Directory.CreateTempSubdirectory("voxclip-series-music-");
        try
        {
            var piano = new MusicCandidate("piano", MusicSource.Generated, "Calm piano", MusicLicense.Generated, "mp3")
            {
                Prompt = "Instrumental piano", Estimate = new("elevenlabs", "musicCompose", 10, "second", 0.10m, null, "catalog")
            };
            if (scenario == "free") piano = new("piano", MusicSource.Library, "Calm piano", MusicLicense.Cc0, "mp3")
            { SourceUrl = "https://example.com/piano" };
            var drums = piano with { Id = "drums", Title = "Light drums", Prompt = "Instrumental drums" };
            var fetched = new List<string>();
            Task<byte[]> Fetch(MusicCandidate candidate)
            {
                fetched.Add(candidate.Id);
                return Task.FromResult<byte[]>([1, 2, (byte)fetched.Count]);
            }
            editor.Music.Services = new(
                (brief, _, _) => Task.FromResult(new MusicSuggestionResult([brief.Mood.Contains("drums", StringComparison.OrdinalIgnoreCase) ? drums : piano], new Dictionary<MusicSource, string>())),
                (candidate, _) => Fetch(candidate),
                () => null, (path, _) => Path.GetFileName(path).StartsWith("music-unreadable-", StringComparison.Ordinal)
                    ? Task.FromException<double>(new InvalidDataException("Invalid audio")) : Task.FromResult(0.15), data.FullName)
            {
                Quote = candidate => new(Guid.NewGuid(), candidate.Prompt!, 10, candidate.Estimate!, DateTimeOffset.UnixEpoch),
                Compose = (quote, accepted, _) => { accepted(); return Fetch(quote.Prompt == drums.Prompt ? drums : piano); }
            };
            ProjectMusic? saved = null;
            if (scenario is "saved" or "missing" or "deleted" or "legacy")
            {
                await editor.Music.UseAsync(drums, forClipId: "s0");
                saved = Assert.Single(editor.Project.Music);
                editor.Undo();
                if (scenario is "missing" or "deleted" or "legacy") Assert.True(editor.SetMusic(saved with { ClipId = null }, null, "Save music"));
                if (scenario == "missing") File.Delete(MusicRenderInput.PathFor(saved.Asset, data.FullName));
                if (scenario == "legacy")
                {
                    File.Delete(MusicRenderInput.PathFor(saved.Asset, data.FullName) + ".generated.json");
                    var removed = new MusicCandidate("library-piano", MusicSource.Library, "Quiet piano", MusicLicense.By, "mp3")
                        { Creator = "Artist", Attribution = "Quiet piano by Artist (CC BY 3.0).", SourceUrl = "https://example.com/piano" };
                    await editor.Music.UseAsync(removed, forClipId: "s2");
                    editor.Undo();
                    MusicAssetStore.Store([4, 5, 6], "Another project", "mp3", Guid.NewGuid().ToString(), data.FullName);
                    MusicAssetStore.Store([7, 8, 9], "Unreadable", "mp3", project.Id, data.FullName);
                }
                fetched.Clear();
            }
            var stub = new Stub
            {
                StreamReadyPlans = true,
                Series = request =>
                {
                    if (scenario == "deleted" && saved is not null) File.Delete(MusicRenderInput.PathFor(saved.Asset, data.FullName));
                    var plans = ((ClipAutopilotMode.Clips)request.Mode).Spans.Select((span, index) =>
                    {
                        var mood = scenario switch
                        {
                            "wording" => new[] { "Warm piano", "A warm piano", " WARM,  PIANO! " }[index],
                            "order" => new[] { "Piano with light drums", "Piano with light drums", "Drums with light piano" }[index],
                            "descriptor" => new[] { "Warm piano", "Warm piano", "Warm and gentle piano" }[index],
                            _ => index == 2 ? scenario == "two" ? "Light drums" : " CALM PIANO " : "Calm piano"
                        };
                        return Plan(span.Start, span.End) with
                        {
                            Cuts = [], Rewrites = [], Corrections = [], Zooms = [], Questions = [],
                            MusicChoices = [new(mood, mood, "Instrumental cue " + index, "Under speech", 18)],
                            SavedMusicTrackId = saved?.Id,
                            OrderedParts = request.Moments[index].OrderedParts
                        };
                    }).ToArray();
                    return new(plans, [], []);
                }
            };
            editor.MakeIt.Services = stub.Services();
            var budget = new MakeItBudget(scenario == "free" ? 0 : 2);
            Assert.True(editor.MakeTopPostable(3, budget));
            await editor.MakeIt.WaitForSeriesAsync();

            if (saved is not null && scenario == "missing")
                Assert.DoesNotContain(saved.Id, Assert.Single(stub.Requests).MusicTracks.Keys);
            else if (saved is not null && scenario == "legacy")
                Assert.Equal(new KeyValuePair<string, string>(saved.Id, $"{saved.Title} · 0.15 s · Mood: {saved.Title}"),
                    Assert.Single(Assert.Single(stub.Requests).MusicTracks));
            else if (saved is not null)
            {
                Assert.True(Assert.Single(stub.Requests).MusicTracks.TryGetValue(saved.Id, out var description));
                Assert.Contains(saved.Title, description);
                Assert.Contains("0.15", description);
            }
            Assert.Equal(expected, fetched.Count);
            Assert.Equal(scenario == "free" ? 0 : expected / 10m, budget.Spent);
            var beds = editor.MakeIt.Series.Select(id => Assert.Single(editor.Project.Music, track => track.ClipId == id)).ToArray();
            Assert.Equal(beds[0].Asset.Sha256, beds[1].Asset.Sha256);
            Assert.Equal(scenario is "two" or "order" or "descriptor", beds[0].Asset.Sha256 != beds[2].Asset.Sha256);
            if (saved is not null && scenario is "saved" or "legacy") Assert.All(beds, bed => Assert.Equal(saved.Asset.Sha256, bed.Asset.Sha256));
            if (scenario == "same") Assert.Equal("Music: “Calm piano” for 3 clips", editor.MakeItMusicSummary(editor.MakeIt.Series));
            var story = beds[1];
            Assert.Null(story.Segments);
            const int rate = 48_000;
            var pieces = MusicMix.LoopPieces((long)(story.Asset.DurationSeconds * rate), 0,
                (long)(editor.MakeItRenderedSeconds(story.ClipId!) * rate), (long)(MusicMix.LoopCrossfadeSeconds * rate));
            Assert.Contains(pieces.Skip(1), piece => piece.FadeIn > 0);
        }
        finally { data.Delete(true); }
    }

    [Theory]
    [InlineData("story")]
    [InlineData("showreel")]
    public async Task StandaloneStoryMusicUsesAWholeBed(string kind)
    {
        var editor = Editor();
        var data = Directory.CreateTempSubdirectory("voxclip-story-bed-");
        try
        {
            var candidate = new MusicCandidate("piano", MusicSource.Library, "Calm piano", MusicLicense.Cc0, "mp3")
            { SourceUrl = "https://example.com/piano" };
            editor.Music.Services = new(
                (_, _, _) => Task.FromResult(new MusicSuggestionResult([candidate], new Dictionary<MusicSource, string>())),
                (_, _) => Task.FromResult<byte[]>([1, 2, 3]), () => null, (_, _) => Task.FromResult(120.0), data.FullName);
            var plan = Plan() with { Shape = kind, Cuts = [], Rewrites = [], Questions = [] };
            var json = plan.ToJson();
            json["music"]![0]!["segments"] = System.Text.Json.Nodes.JsonNode.Parse("""
                [{"startWord":30,"endWord":35}]
                """);
            plan = ClipAutopilotPlan.FromJson(json);
            await RunAsync(editor, new Stub { Series = _ => new([plan], [], []) });
            Assert.Null(Assert.Single(editor.Project.Music).Segments);
        }
        finally { data.Delete(true); }
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ShowreelWithAMissingSavedPickTriesOnlyFreeMusic(bool hasFreeTrack)
    {
        var editor = Editor();
        var data = Directory.CreateTempSubdirectory("voxclip-showreel-music-");
        try
        {
            var savedCandidate = new MusicCandidate("saved", MusicSource.Library, "Saved", MusicLicense.Cc0, "mp3")
                { SourceUrl = "https://example.com/saved" };
            var free = savedCandidate with { Id = "free", Title = "Free" };
            var paid = new MusicCandidate("paid", MusicSource.Generated, "Paid", MusicLicense.Generated, "mp3")
                { Prompt = "Instrumental", Estimate = new("elevenlabs", "musicCompose", 10, "second", 0.10m, null, "catalog") };
            var fetched = new List<string>();
            var moods = new List<string>();
            editor.Music.Services = new(
                (brief, _, _) =>
                {
                    moods.Add(brief.Mood);
                    return Task.FromResult(new MusicSuggestionResult(hasFreeTrack ? [paid, free] : [paid], new Dictionary<MusicSource, string>()));
                },
                (candidate, _) => { fetched.Add(candidate.Id); return Task.FromResult<byte[]>([1, 2, (byte)fetched.Count]); },
                () => null, (_, _) => Task.FromResult(120.0), data.FullName);
            await editor.Music.UseAsync(savedCandidate, forClipId: "c1");
            var saved = Assert.Single(editor.Project.Music);
            editor.Undo();
            Assert.True(editor.SetMusic(saved with { ClipId = null }, null, "Save music"));
            fetched.Clear();
            var plan = Plan() with { Shape = "showreel", Cuts = [], Rewrites = [], Questions = [], MusicChoices = [], MusicPick = null, SavedMusicTrackId = saved.Id };
            editor.MakeIt.Services = new Stub
            {
                Series = _ =>
                {
                    File.Delete(MusicRenderInput.PathFor(saved.Asset, data.FullName));
                    return new([plan], [], []);
                }
            }.Services();

            await editor.BuyMakeItPostableAsync("c1", 2, CancellationToken.None);

            Assert.Equal(["soft instrumental background"], moods);
            Assert.Equal(hasFreeTrack ? ["free"] : [], fetched);
            Assert.Equal(hasFreeTrack ? "Free" : null, MusicProject.Entry("c1", editor.Project)?.Title);
        }
        finally { data.Delete(true); }
    }

    [Theory]
    [InlineData("success")]
    [InlineData("failure")]
    [InlineData("cancel")]
    [InlineData("acceptedInvalid")]
    public async Task AutomaticMusicHoldsTheVideoCap(string outcome)
    {
        var editor = Editor(suggested: true, score: 9);
        var budget = new MakeItBudget(1m);
        var data = Directory.CreateTempSubdirectory("voxclip-music-cap-");
        try
        {
            var candidate = new MusicCandidate("piano", MusicSource.Generated, "Calm piano", MusicLicense.Generated, "mp3")
            {
                Prompt = "Instrumental piano", Estimate = new("elevenlabs", "musicCompose", 10, "second", 0.60m, null, "catalog")
            };
            decimal? chatRemaining = null;
            bool? chatCouldBuy = null;
            editor.Music.Services = new(
                (_, _, _) => Task.FromResult(new MusicSuggestionResult([candidate], new Dictionary<MusicSource, string>())),
                (_, _) =>
                {
                    chatRemaining = budget.Remaining;
                    using var chat = budget.ReservePurchase(0.60m);
                    chatCouldBuy = chat is not null;
                    return outcome switch
                    {
                        "failure" => Task.FromException<byte[]>(new IOException("Provider failed")),
                        "cancel" => Task.FromCanceled<byte[]>(new CancellationToken(true)),
                        "acceptedInvalid" => Task.FromResult(Array.Empty<byte>()),
                        _ => Task.FromResult<byte[]>([1, 2, 3])
                    };
                }, () => null, (_, _) => Task.FromResult(0.15), data.FullName)
            {
                Quote = _ => new(Guid.NewGuid(), candidate.Prompt!, 10, candidate.Estimate!, DateTimeOffset.UnixEpoch),
                Compose = (_, accepted, _) =>
                {
                    chatRemaining = budget.Remaining;
                    using var chat = budget.ReservePurchase(0.60m);
                    chatCouldBuy = chat is not null;
                    if (outcome is "success" or "acceptedInvalid") accepted();
                    return outcome switch
                    {
                        "failure" => Task.FromException<byte[]>(new IOException("Provider failed")),
                        "cancel" => Task.FromCanceled<byte[]>(new CancellationToken(true)),
                        "acceptedInvalid" => Task.FromResult(Array.Empty<byte>()),
                        _ => Task.FromResult<byte[]>([1, 2, 3])
                    };
                }
            };
            editor.MakeIt.Services = new Stub { Series = _ => new([Plan() with { Rewrites = [] }], [], []) }.Services();
            Assert.True(editor.MakeTopPostable(1, budget));
            await editor.MakeIt.WaitForSeriesAsync();
            Assert.Equal(0.40m, chatRemaining);
            Assert.False(chatCouldBuy);
            Assert.Equal(outcome is "success" or "acceptedInvalid" ? 0.40m : 1m, budget.Remaining);
        }
        finally { data.Delete(true); }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void ReplacingAProjectKeepsLateSpendWithTheOriginal(bool claudeActive)
    {
        var editor = Editor();
        var oldBudget = editor.VideoSpendBudget;
        if (claudeActive) editor.ClaudeMode.Budget = oldBudget;
        oldBudget.Charge(0.20m);
        using var purchase = oldBudget.ReservePurchase(0.60m)!;
        Assert.NotNull(purchase);

        Assert.True(editor.ReplaceProject(editor.Project with { Id = Guid.NewGuid().ToString() }, "Replace project"));

        Assert.Null(editor.ClaudeMode.Budget);
        var newBudget = editor.VideoSpendBudget;
        Assert.Equal(newBudget.Approved, newBudget.Remaining);
        purchase.Settle(0.50m);
        Assert.Equal(0.70m, oldBudget.Spent);
        Assert.Equal(0m, newBudget.Spent);
        Assert.Equal(newBudget.Approved, newBudget.Remaining);
    }

    [Fact]
    public async Task ClaudeModesPoolWaitsAtTheCapForExactlyTheShortfall()
    {
        var budget = new MakeItBudget(0.10m);
        var calls = 0;
        var stub = new Stub
        {
            VoiceReady = true,
            Voice = request => ++calls == 1 ? new(new MakeItRewriteResult.OverCap(0.234m)) : new(new MakeItRewriteResult.Voiced(["s1"]), 0.234m),
            Series = _ => new([Plan() with { Rewrites = [new(20, 21, "much clearer", "a")] }], [], [])
        };
        // Claude mode runs through Make top 3: c1 is a suggestion.
        var editor = Editor(suggested: true, score: 9);
        editor.MakeIt.Services = stub.Services();
        budget.Changed += (_, _) => { if (budget.Needed is not null) budget.ApproveNeeded(); };
        Assert.True(editor.MakeTopPostable(3, budget));
        await editor.MakeIt.WaitForSeriesAsync();
        var run = editor.MakeIt.Run("c1")!;
        Assert.Equal(0.10m, run.Cap);
        Assert.Equal([0.10m, 0.24m], stub.Voiced.Select(request => request.Budget).ToArray());
        Assert.Equal(0.24m, budget.Approved);
        Assert.Equal(0.234m, budget.Spent);
        Assert.Contains("Needs about $0.14 more…", run.Lines);
        Assert.Equal("Voiced “much clearer” in your voice", run.Rows.Single(row => row.Change == MakeItChange.Phrase).Text);
        // Stop at the cap keeps the words; a $0 pool sends no voice at all.
        var declined = new MakeItBudget(0.10m);
        Assert.False(await AskThenDeclineAsync(declined));
        var free = Editor(suggested: true, score: 9);
        var none = new Stub { VoiceReady = true, Series = stub.Series };
        free.MakeIt.Services = none.Services();
        Assert.True(free.MakeTopPostable(3, new MakeItBudget(0)));
        await free.MakeIt.WaitForSeriesAsync();
        Assert.Empty(none.Voiced);
        Assert.Equal("Spend is $0 per video, so your words stay. Change voices it in Rewrite.", free.MakeIt.Run("c1")!.Rows.Single(row => row.Change == MakeItChange.Phrase).Detail);
    }

    private static async Task<bool> AskThenDeclineAsync(MakeItBudget budget)
    {
        var asking = budget.AskAsync(0.05m);
        Assert.Equal(0.05m, budget.Needed);
        budget.Decline();
        var approved = await asking;
        Assert.Equal(0.10m, budget.Approved);
        return approved;
    }

    [Fact]
    public async Task CopyAndExportPutThePostTextOnTheClipboardAndBesideEachFile()
    {
        var editor = Editor();
        var stub = new Stub();
        var run = await RunAsync(editor, stub);
        Assert.Equal("Next: Export. The post text is copied with it.", EditorViewModel.MakeItNextStep(run));
        Assert.True(editor.CopyMakeItPostText(run));
        Assert.Equal("Sleep beats coffee\n\nSleep first. #sleep", stub.Copied);
        Assert.Equal("Export · 16:9 + 9:16", editor.MakeItExportTitle);
        var leave = new ProjectLeaveBoundary(editor);
        Exception? refused = null;
        var services = editor.MakeIt.Services!;
        editor.MakeIt.Services = services with
        {
            Export = async (clip, shapes, ct) =>
            {
                var files = await services.Export!(clip, shapes, ct);
                refused = await Record.ExceptionAsync(() => leave.BeginAsync(() => Task.CompletedTask));
                leave.Resume();
                return files;
            }
        };
        try
        {
            Assert.True(await editor.MakeItExportAsync(run));
            Assert.IsType<ProjectLeaveHeldException>(refused);
            var export = Assert.Single(stub.Exports);
            Assert.Equal("c1", export.Clip);
            Assert.Equal([ExportAspect.Landscape, ExportAspect.Portrait], export.Shapes);
            Assert.Equal(2, run.Exported.Count);
            Assert.All(run.Exported, file => Assert.Equal("Sleep beats coffee\n\nSleep first. #sleep", File.ReadAllText(Path.ChangeExtension(file, ".txt"))));
            Assert.Equal("Next: paste the post text where you post.", EditorViewModel.MakeItNextStep(run));
        }
        finally { if (Directory.Exists(stub.ExportFolder)) Directory.Delete(stub.ExportFolder, true); }
    }

    [Fact]
    public async Task APlannerFailureChangesNothingAndSaysWhy()
    {
        var editor = Editor();
        var stub = new Stub { Series = _ => throw new InvalidOperationException("The model declined to plan this clip.") };
        var run = await RunAsync(editor, stub);
        Assert.Equal(MakeItPhase.Failed, run.Phase);
        Assert.Equal("Nothing was changed", editor.MakeItHeadline(run));
        Assert.False(editor.CanUndo);
        Assert.NotEmpty(run.Failure);
        Assert.True(editor.CanMakeItPostable("c1"));
    }

    /// <summary>Mac smoke S-make-it-long (MK1, ADR-R42): a planned rewrite longer than its time in the video keeps the speaker's words with no
    /// click; nothing is priced or spent, the Rewrite ends and the clip is ready to export.</summary>
    [Fact]
    public async Task TheDriverKeepsALineTooLongForItsSlotAsRecordedWithNoClick()
    {
        const string Long = "a much much longer phrasing than this little slot could ever hold in its time";
        RewriteSession? opened = null;
        var editor = RewriteAutoFixTests.Editor();
        var before = ProjectSerialization.Serialize(editor.Project);
        var driver = new MakeItRewriteDriver(editor, new(10, 12, Long + " word11 word12", "c1", 5m), request =>
        {
            opened = RewriteAutoFixTests.Session(new(RewriteAutoFixTests.Reply, (_, ordinals) => RewriteAutoFixTests.Rows(ordinals, "x")), request.First, request.Last, editor: editor);
            RewriteAutoFixTests.Configure(opened, new((_, _) => (RewriteAutoFixTests.Fit, RewriteAutoFixTests.Passed)));
            return Task.FromResult<RewriteSession?>(opened);
        }, _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
        var outcome = await driver.RunAsync(CancellationToken.None);
        var kept = Assert.IsType<MakeItRewriteResult.KeptAsRecorded>(outcome.Result);
        Assert.Equal("Change 1 keeps your original words: still longer than its time in the video after a fit.", kept.Reason);
        Assert.Equal(0m, outcome.Spent);
        Assert.Contains("Keep My Words", driver.Pressed);
        Assert.DoesNotContain(driver.Pressed, step => step.StartsWith("Make takes", StringComparison.Ordinal));
        Assert.False(opened!.HasPaidTakes);
        Assert.False(opened.IsOpen);
        Assert.Equal(before, ProjectSerialization.Serialize(editor.Project));
    }

    /// <summary>The driver prices the takes from Rewrite's own windows and makes them only within its budget; it never discards a paid
    /// take. Use publishes takes through Media's scratch audio, which this headless test has none of, so a made take ends as "needs you"
    /// with its session handed to the page.</summary>
    [Fact]
    public async Task TheDriverPressesOnlyPricedStepsWithinItsBudgetAndNeverGivesUpATake()
    {
        RewriteSession? opened = null;
        RewriteSession Open(MakeItRewriteRequest request, EditorViewModel editor)
        {
            opened = RewriteAutoFixTests.Session(new(RewriteAutoFixTests.Reply, (_, ordinals) => RewriteAutoFixTests.Rows(ordinals, "x")), request.First, request.Last, editor: editor);
            RewriteAutoFixTests.Configure(opened, new((_, _) => (RewriteAutoFixTests.Fit, RewriteAutoFixTests.Passed)));
            return opened;
        }
        static Task<VoiceLabMonthlyCap?> NoCap(CancellationToken _) => Task.FromResult<VoiceLabMonthlyCap?>(null);
        var poor = RewriteAutoFixTests.Editor();
        var low = new MakeItRewriteDriver(poor, new(10, 12, RewriteAutoFixTests.Reply, "c1", 0.0001m), request => Task.FromResult<RewriteSession?>(Open(request, poor)), NoCap);
        var refused = await low.RunAsync(CancellationToken.None);
        var over = Assert.IsType<MakeItRewriteResult.OverCap>(refused.Result);
        Assert.True(over.NextUsd > 0.0001m);
        Assert.False(opened!.HasPaidTakes);
        Assert.False(opened.IsOpen);
        Assert.Equal(0m, refused.Spent);
        var rich = RewriteAutoFixTests.Editor();
        RewriteSession? handed = null;
        var driver = new MakeItRewriteDriver(rich, new(10, 12, RewriteAutoFixTests.Reply, "c1", 5m), request => Task.FromResult<RewriteSession?>(Open(request, rich)), NoCap, session => handed = session);
        var outcome = await driver.RunAsync(CancellationToken.None);
        Assert.Contains(driver.Pressed, step => step.StartsWith("Make takes · $", StringComparison.Ordinal));
        Assert.DoesNotContain(driver.Pressed, step => step.Contains("Discard", StringComparison.Ordinal) || step.Contains("Keep original", StringComparison.Ordinal));
        Assert.True(outcome.Spent > 0 && outcome.Spent <= 5m);
        Assert.Equal(5m - over.NextUsd!.Value, opened!.AutoFixCeiling);
        if (outcome.Result is not MakeItRewriteResult.Voiced)
        {
            Assert.IsType<MakeItRewriteResult.NeedsYou>(outcome.Result);
            Assert.Same(opened, handed);
            Assert.True(handed!.HasPaidTakes);
            handed.Dispose();
        }
    }

    [Fact]
    public void ClipBarReviewRevealsAndFocusesTheExistingPostableJob()
    {
        var app = Path.Combine(Path.GetDirectoryName(Root)!, "apps", "windows", "src", "VoxClip.WinUI");
        var page = File.ReadAllText(Path.Combine(app, "Pages", "EditorPage.MakeIt.cs"));
        var column = File.ReadAllText(Path.Combine(app, "Controls", "RightColumn.cs"));
        Assert.Contains("ShowMakeItPanel(reveal: true)", page);
        Assert.Contains("RightColumn.RevealJob(ViewModel, makeItPanel)", page);
        Assert.Contains("ReferenceEquals(host.job, panel) && host.Select(panel.JobLabel)", column);
        Assert.Contains("panel.FocusTarget.Focus(FocusState.Programmatic)", column);
    }

    [Fact]
    public void TheClipRowsMenuBarAndPaletteOfferMakeItPostable()
    {
        var app = Path.Combine(Path.GetDirectoryName(Root)!, "apps", "windows", "src", "VoxClip.WinUI");
        var window = File.ReadAllText(Path.Combine(app, "MainWindow.xaml"));
        foreach (var key in new[] { "ClipRow", "SuggestionRow" })
        {
            var template = window.Split($"x:Key=\"{key}\"")[1].Split("</DataTemplate>")[0];
            Assert.Contains("<ContentControl.ContextFlyout>", template);
            var menu = template.Split("</MenuFlyout>")[0];
            Assert.Contains("Text=\"{x:Bind MakeItName, Mode=OneWay}\" Tag=\"{x:Bind ClipId}\" Click=\"MakeItClipClicked\"", menu);
            Assert.Contains("Click=\"RewriteClipClicked\"", menu);
        }
        var header = window.Split("x:Key=\"SuggestedHeaderRow\"")[1].Split("</DataTemplate>")[0];
        Assert.Contains("Click=\"MakeTopPostableClicked\"", header);
        var page = File.ReadAllText(Path.Combine(app, "Pages", "EditorPage.xaml"));
        Assert.Contains("x:Name=\"MakeItCommand\"", page);
        var shell = File.ReadAllText(Path.Combine(app, "Pages", "EditorPage.Shell.cs"));
        Assert.Contains("\"clip.makeIt\"", shell);
        Assert.Contains("\"clips.makeTop\"", shell);
    }
}
#endif
