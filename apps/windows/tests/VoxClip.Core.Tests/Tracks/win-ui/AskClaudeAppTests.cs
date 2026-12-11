#if WIN_UI_TESTS
using System.Text.Json.Nodes;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.VoiceLab;
using VoxClip.Core.Tests.Tracks.WinAi;
using Xunit;
using static VoxClip.Core.Tests.Tracks.WinUi.MakeItPostableTests;

namespace VoxClip.Core.Tests.Tracks.WinUi;

/// <summary>✦ Ask Claude entry points, face detection/tracking, timeline FX requests and viewer adjust box geometry (design §6.8),
/// twin of the Mac <c>AskClaudeAppTests</c>. All ✦ Ask Claude entries focus Agent Chat and set its aim; the legacy panel is retired.</summary>
public sealed class AskClaudeAppTests
{
    /// <summary>A Claude Code fake on a plan that answers scripted chat requests.</summary>
    internal sealed class Fake : ILlmConnector
    {
        internal string Reply { get; set; } = "{\"say\":\"\",\"calls\":[],\"done\":true}";
        internal JsonNode? StructuredReply { get; set; }
        internal List<LlmRequest> Requests { get; } = [];
        public ConnectorId Id => ConnectorId.ClaudeCode;
        public string? KnownCliAuthMethod => "claude.ai";
        public Task<ConnectorStatus> GetStatusAsync(CancellationToken ct) => Task.FromResult<ConnectorStatus>(new ConnectorStatus.Ready());
        public Task<IReadOnlyList<LlmModel>> GetModelsAsync(bool refresh, CancellationToken ct) => Task.FromResult<IReadOnlyList<LlmModel>>([]);
        public Task<int?> GetContextTokensAsync(string model, CancellationToken ct) => Task.FromResult<int?>(200_000);
        public Task<RawCompletion> SendAsync(LlmRequest request, string model, CancellationToken ct)
        {
            Requests.Add(request);
            return Task.FromResult(new RawCompletion(StructuredReply is null ? Reply : null, StructuredReply, model, new StopKind.Complete(), null, null));
        }
    }

    /// <summary>A scripted on-screen observer: <paramref name="frame"/> answers every sampled time.</summary>
    internal sealed class Vision(Func<double, AskClaudeFrameFindings> frame) : IAskClaudeVision
    {
        public Task<AskClaudeFrameFindings> ObserveAsync(double time, bool text, CancellationToken ct) => Task.FromResult(frame(time));
    }

    /// <summary>The 80-word editor with clip c1 on words 10–40, optional vision observer, and Voice Lab prices.</summary>
    internal static (EditorViewModel Editor, Fake Fake) Open(string? reply = null, IAskClaudeVision? vision = null, bool available = true)
    {
        var editor = Editor();
        var fake = new Fake();
        if (reply is not null) fake.Reply = reply;
        editor.EffectVision = vision;
        editor.EffectPrices = VoiceLabPrices.Load(Root);
        if (available) editor.OpenAskClaudeInChat = _ => true;
        return (editor, fake);
    }

    private static void Select(EditorViewModel editor, int first, int last) { editor.Select(first); editor.Select(last, extend: true); }

    private static Project AimProject() => ProjectSerialization.Deserialize(
        JsonNode.Parse(File.ReadAllText(Path.Combine(Root, "fixtures/agent-chat/replays/aim-range.json")))!["project"]!.ToJsonString());

    [Fact]
    public void RemovingTheAimedWordsReturnsTheComposerToTheClip()
    {
        var project = AimProject();
        var chat = new AgentChatViewModel(() => project, (_, _) => true);
        chat.SetAim(Assert.IsType<AgentAim>(chat.WordAim(["w2"])));
        var transcript = project.Transcript!;
        project = project with { Transcript = transcript with { Words = transcript.Words.Where(word => word.Id != "w2").ToArray() } };
        chat.UpdateProject();
        Assert.Equal(AgentAim.Clip("clip-aim"), chat.CurrentAim);
        Assert.Equal("The words you pointed at are gone. Aiming at the clip.", chat.Notice?.Text);
    }

    [Fact]
    public void TrimmingPastTheMarkedFrameReturnsTheComposerToTheClip()
    {
        var project = AimProject();
        var chat = new AgentChatViewModel(() => project, (_, _) => true);
        chat.SetAim(Assert.IsType<AgentAim>(AgentAim.Mark("clip-aim", 0.5, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), project)));
        project = project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip with { StartWordId = "w2" }).ToArray() } };
        chat.UpdateProject();
        Assert.Equal(AgentAim.Clip("clip-aim"), chat.CurrentAim);
        Assert.Equal("The marked frame was cut. Mark it again.", chat.Notice?.Text);
    }

    [Theory]
    [InlineData(true, "Continue")]
    [InlineData(false, "Try Again")]
    public async Task AimResetDoesNotHideTheSessionActionAndClearsOnSend(bool budget, string action)
    {
        var project = AimProject();
        var done = new JsonObject { ["say"] = "Done.", ["done"] = true, ["calls"] = new JsonArray() };
        JsonNode?[] replies = budget
            ? [new JsonObject { ["say"] = "Working.", ["done"] = false, ["calls"] = new JsonArray() }, done]
            : [null, null, done];
        var session = new AgentChatSession(project, Root, new ScriptedConnector(replies), "fixture", stepBudget: 1);
        var chat = new AgentChatViewModel(() => project, (after, _) => { project = after; return true; });
        chat.AttachSession(session);
        var staleAim = Assert.IsType<AgentAim>(chat.WordAim(["w2"]));
        chat.SetAim(staleAim);
        var transcript = project.Transcript!;
        project = project with { Transcript = transcript with { Words = transcript.Words.Where(word => word.Id != "w2").ToArray() } };
        chat.UpdateProject();
        await chat.SendAsync("Review the clip.", TestContext.Current.CancellationToken);
        var actionAfterSend = chat.Notice?.Action;
        chat.SetAim(staleAim);
        var actionAfterReset = chat.Notice?.Action;
        await chat.SendAsync("Review it now.", TestContext.Current.CancellationToken);
        Assert.Multiple(
            () => Assert.Equal(action, actionAfterSend),
            () => Assert.Equal(action, actionAfterReset),
            () => Assert.Null(chat.Notice));
    }

    [Fact]
    public void CrossRecordingWordsKeepAskClaudeVisibleWithAReason()
    {
        var path = Path.Combine(Root, "fixtures/recordings/two-recordings.voxclip");
        var editor = new EditorViewModel(ProjectSerialization.Deserialize(File.ReadAllText(path)));
        editor.SetScope(null);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        editor.OpenAskClaudeInChat = chat.PointAt;
        var ids = editor.Words.Select(word => word.Id).ToList();
        Select(editor, ids.IndexOf("w2"), ids.IndexOf("r2.w1"));
        Assert.True(editor.CanAskClaude);
        Assert.NotNull(editor.AskClaudeWordSelection);
        Assert.Equal("Select words from one recording", editor.TimelineAskClaudeReason);
        Assert.False(editor.OpenAskClaudeOnSelection());
    }

    [Fact]
    public void AskAgainRestoresTheSavedAimWithoutOldAttachments()
    {
        var seed = AimProject();
        var project = seed;
        var chat = new AgentChatViewModel(() => project, (_, _) => true);
        var current = new AgentContext(AgentContextKind.Panel, Panel: "captions");
        chat.Attach(current);
        var words = Assert.IsType<AgentAim>(chat.WordAim(["w2"]));
        var aims = new[] { AgentAim.Range("clip-aim", 42, 51), words, AgentAim.Moment("clip-aim", 47), AgentAim.Change("t1", "t1-c1") };
        AgentAim? focusedAim = null;
        chat.ComposerFocusRequested += () => focusedAim = chat.CurrentAim;
        foreach (var aim in aims)
        {
            chat.SetAim(null);
            var turn = new AgentTurn("t1", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch,
                new("Edit this", [new(AgentContextKind.Clip, "clip-aim")], aim),
                "claude-code", "fixture", "Changed the edit", [], AgentTurnState.Pending, [], [], []);
            project = AgentTurns.Record(turn, seed, "thread");
            chat.AskAgainForTurn(turn.Id);
            Assert.Equal(aim, focusedAim);
            Assert.Equal(current, Assert.Single(chat.Attachments));
        }
    }

    [Fact]
    public void AskAboutSelectedWordsChangesTheComposerPlaceholder()
    {
        var (editor, _) = Open();
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        editor.OpenAskClaudeInChat = chat.PointAt;
        Select(editor, 2, 5);
        Assert.True(editor.OpenAskClaudeOnSelection());
        Assert.Equal("Say this more simply…", chat.Placeholder);
    }

    [Fact]
    public void ATimelineRangeAndAClipRowOpenChatWithContext()
    {
        var (editor, _) = Open();
        var routed = new List<AskClaudeSelection>();
        editor.OpenAskClaudeInChat = selection => { routed.Add(selection); return true; };
        var words = editor.Words;
        editor.SetAskClaudeTimeRange((words[1].Start, words[6].End));
        Assert.Equal("✦ Ask Claude · 0:02–0:07", editor.AskClaudeTimeRangeTitle);
        Assert.True(editor.OpenAskClaudeOnTimeRange());
        var time = Assert.IsType<AskClaudeSelection.Scope.Time>(routed[^1].Kind);
        Assert.Equal((words[1].Start, words[6].End), (time.Start, time.End));
        // A short drag marks no range; a click anywhere clears it.
        editor.SetAskClaudeTimeRange((1, 1.01));
        Assert.Null(editor.AskClaudeTimeRangeTitle);
        editor.SetAskClaudeTimeRange(null);
        Assert.Null(editor.AskClaudeTimeRange);
        Assert.True(editor.OpenAskClaudeOnClip("c1"));
        Assert.Equal(new AskClaudeSelection(new AskClaudeSelection.Scope.Clip("c1"), "c1"), routed[^1]);
    }

    [Fact]
    public void AnEditorWithoutChatWiringOffersNoAskClaudeWhileReadOnlyStillOpensChat()
    {
        var (editor, _) = Open(available: false);
        Select(editor, 2, 5);
        Assert.False(editor.CanAskClaude);
        Assert.False(editor.OpenAskClaudeOnSelection());
        Assert.Equal("Chat isn't available here.", editor.TimelineAskClaudeReason);
        var (offline, _) = Open();
        offline.SetMediaUnavailable(true);
        Select(offline, 2, 5);
        Assert.True(offline.CanAskClaude);
        Assert.True(offline.OpenAskClaudeOnSelection());
    }

    [Fact]
    public async Task ConcurrentRetrackCancelsEarlierTaskAndKeepsLatestChoice()
    {
        var firstEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var face1 = new ClipEffectRect(0.2, 0.2, 0.2, 0.3);
        var face2 = new ClipEffectRect(0.6, 0.2, 0.2, 0.3);
        var calls = 0;
        var vision = new AsyncVision(async (time, ct) =>
        {
            var n = Interlocked.Increment(ref calls);
            if (n == 1)
            {
                firstEntered.TrySetResult();
                await releaseFirst.Task.WaitAsync(ct);
                return new([face1], []);
            }
            return new([face2], []);
        });
        var (editor, fake) = Open(vision: vision);
        fake.StructuredReply = new JsonObject
        {
            ["say"] = "Blurred the face.", ["done"] = true,
            ["calls"] = new JsonArray(new JsonObject
            {
                ["tool"] = "propose_timeline",
                ["args"] = new JsonObject
                {
                    ["clipId"] = "c1", ["reason"] = "Blur the face.",
                    ["effects"] = new JsonArray(new JsonObject
                    {
                        ["kind"] = "blur", ["startWord"] = 12, ["endWord"] = 14, ["reason"] = "Blur",
                        ["rect"] = new JsonObject { ["x"] = 0.1, ["y"] = 0.2, ["width"] = 0.2, ["height"] = 0.3 }
                    })
                }
            })
        };
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, Root, fake, "fixture"));
        await chat.SendAsync("blur", TestContext.Current.CancellationToken);
        var card = Assert.Single(Assert.Single(chat.Turns).EffectCards);
        chat.BeginEffectAdjustment(card, [
            new AskClaudeDetection("D1", AskClaudeDetectionKind.Face, card.Start, card.End, face1),
            new AskClaudeDetection("D2", AskClaudeDetectionKind.Face, card.Start, card.End, face2)]);

        var first = chat.ChooseEffectTargetAsync("D1", TestContext.Current.CancellationToken);
        await firstEntered.Task.WaitAsync(TimeSpan.FromSeconds(5), TestContext.Current.CancellationToken);
        Assert.Equal("Following what moves", Assert.Single(chat.Turns).EffectTrackingProgress);

        var second = chat.ChooseEffectTargetAsync("D2", TestContext.Current.CancellationToken);
        Assert.True(await second);
        releaseFirst.TrySetResult();
        Assert.False(await first);

        var live = ClipEffect.Parse(Assert.Single(editor.Project.ClipEffects));
        Assert.Equal(face2, live.Rect);
        Assert.Equal("face", live.Tracking);
        Assert.Null(editor.EffectTrackingProgress);
        Assert.Null(Assert.Single(chat.Turns).EffectTrackingProgress);
    }

    private sealed class AsyncVision(Func<double, CancellationToken, Task<AskClaudeFrameFindings>> observe) : IAskClaudeVision
    {
        public Task<AskClaudeFrameFindings> ObserveAsync(double time, bool text, CancellationToken ct) => observe(time, ct);
    }

    [Fact]
    public async Task FaceTrackingFollowsFacesWhileSaliencyHoldsStill()
    {
        var face = new ClipEffectRect(0.4, 0.2, 0.2, 0.3);
        var vision = new Vision(time => new([face with { X = 0.4 + time / 1000 }], []));
        var (editor, fake) = Open(vision: vision);
        fake.StructuredReply = new JsonObject
        {
            ["say"] = "Blurred the face.",
            ["done"] = true,
            ["calls"] = new JsonArray(new JsonObject
            {
                ["tool"] = "propose_timeline",
                ["args"] = new JsonObject
                {
                    ["clipId"] = "c1",
                    ["reason"] = "Blur the face.",
                    ["effects"] = new JsonArray(new JsonObject
                    {
                        ["kind"] = "blur",
                        ["startWord"] = 12,
                        ["endWord"] = 16,
                        ["reason"] = "Blur the face",
                        ["rect"] = new JsonObject { ["x"] = 0.4, ["y"] = 0.2, ["width"] = 0.2, ["height"] = 0.3 }
                    })
                }
            })
        };
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, Root, fake, "fixture"));
        await chat.SendAsync("blur the face", TestContext.Current.CancellationToken);
        var card = Assert.Single(Assert.Single(chat.Turns).EffectCards);
        var detected = await AskClaudeVision.DetectAsync(vision, card.Start, card.End, TestContext.Current.CancellationToken);
        chat.BeginEffectAdjustment(card, detected);
        Assert.True(await chat.SetEffectTrackingAsync("face", TestContext.Current.CancellationToken));
        var traced = chat.AdjustingEffectCard!.Effect!;
        Assert.NotEmpty(traced.Track);
        Assert.Equal(traced.Start, traced.Track[0].T);
        Assert.Null(EditorViewModel.AskClaudeFollowNote(traced));
        Assert.Equal("Track the blur", editor.UndoActionName);

        Assert.True(await chat.SetEffectTrackingAsync("saliency", TestContext.Current.CancellationToken));
        var held = chat.AdjustingEffectCard!.Effect!;
        Assert.Empty(held.Track);
        Assert.Equal("Windows follows faces only, so this box holds still where Claude put it.", EditorViewModel.AskClaudeFollowNote(held));

        Assert.True(await chat.SetEffectTrackingAsync("none", TestContext.Current.CancellationToken));
        Assert.Empty(chat.AdjustingEffectCard!.Effect!.Track);
        Assert.Equal("Hold the blur still", editor.UndoActionName);
    }

    /// <summary>Adjust on a flipped or turned clip (design §6.8, §6.9): the viewer's box maps through the clip's flip and quarter turns, so
    /// it sits where the render draws the blur, and a drag maps back to the rect as filmed; dragging the box moves it by exactly the drag.</summary>
    [Theory]
    [InlineData(true, 0)]
    [InlineData(true, 90)]
    [InlineData(false, 270)]
    public void TheAdjustBoxFollowsAFlippedOrTurnedClipBothWays(bool flip, int degrees)
    {
        var editor = Editor();
        var project = editor.Project with { Export = editor.Project.Export with { Aspect = ExportAspect.Landscape } };
        project = ClipControlsProject.Setting(ClipControlsProject.Controls("c1", project)! with { FlipHorizontal = flip, RotationDegrees = degrees }, project);
        project = project with { Edits = project.Edits with { ActiveClipId = "c1" } };
        const double width = 320, height = 180;
        var filmed = new ClipEffectRect(0.3, 0.35, 0.1, 0.1);
        var shown = ClipControlsProject.Controls("c1", project).MapRect(filmed);
        var scale = AskClaudeRectGeometry.PictureScale(project, width, height);
        var frame = AskClaudeRectGeometry.Frame(filmed, project, width, height)!.Value;
        Assert.Equal(width / 2 + (shown.X + shown.Width / 2 - 0.5) * scale.Width, frame.X + frame.Width / 2, 6);
        Assert.Equal(height / 2 + (shown.Y + shown.Height / 2 - 0.5) * scale.Height, frame.Y + frame.Height / 2, 6);
        if (flip && degrees == 0) Assert.Equal(160 + 0.15 * 320, frame.X + frame.Width / 2, 6);
        var moved = AskClaudeRectGeometry.Dragged(filmed, 12, -8, project, width, height);
        var after = AskClaudeRectGeometry.Frame(moved, project, width, height)!.Value;
        Assert.Equal(frame.X + 12, after.X, 6);
        Assert.Equal(frame.Y - 8, after.Y, 6);
        Assert.Equal((filmed.Width, filmed.Height), (Math.Round(moved.Width, 9), Math.Round(moved.Height, 9)));
        // Unflipped, the same drag would have moved the stored rect the other way (or across) on the source.
        var naive = filmed with { X = filmed.X + 12 / scale.Width, Y = filmed.Y - 8 / scale.Height };
        Assert.True(Math.Abs(naive.X - moved.X) > 1e-3 || Math.Abs(naive.Y - moved.Y) > 1e-3);
        // Mapping there and back is the identity.
        var controls = ClipControlsProject.Controls("c1", project);
        Assert.Equal(filmed, Round(controls.UnmapRect(controls.MapRect(filmed))));
    }

    private static ClipEffectRect Round(ClipEffectRect rect) => new(Math.Round(rect.X, 9), Math.Round(rect.Y, 9), Math.Round(rect.Width, 9), Math.Round(rect.Height, 9));

    [Fact]
    public void TheConsentNamesWhatAskClaudeSends()
    {
        Assert.Equal("Ask Claude sends your request and these 4 words, with what is detected on screen (no audio or video), to Anthropic using your API key.",
            ConnectorConsent.Text(ConnectorConsentAction.AskClaude, ConnectorId.Anthropic, "Anthropic", 4, null));
        var plan = ConnectorConsent.Text(ConnectorConsentAction.AskClaude, ConnectorId.ClaudeCode, "Claude Code", 4, new CliDetectionInfo("claude", "1.0", "claude.ai", false));
        Assert.Equal("VoxClip will run your installed Claude Code with your own sign-in. Your request and these words are sent to Anthropic and count toward your Claude plan's usage.", plan);
    }

    [Fact]
    public void TheEntryPointsAreWiredWhereTheCreatorAsks()
    {
        var app = Path.Combine(Path.GetDirectoryName(Root)!, "apps", "windows", "src", "VoxClip.WinUI");
        var flyout = File.ReadAllText(Path.Combine(app, "Controls", "SelectionFlyout.cs"));
        // ✦ Ask Claude is the flyout's first command, with a divider after it.
        Assert.True(flyout.IndexOf("flyout.PrimaryCommands.Add(askClaude);", StringComparison.Ordinal) < flyout.IndexOf("flyout.PrimaryCommands.Add(make);", StringComparison.Ordinal));
        Assert.Contains("flyout.PrimaryCommands.Add(askSeparator);", flyout);
        var transcript = File.ReadAllText(Path.Combine(app, "Controls", "TranscriptView.cs"));
        Assert.Contains("selectionFlyout.AskClaude = () => model?.OpenAskClaudeOnSelection();", transcript);
        var window = File.ReadAllText(Path.Combine(app, "MainWindow.xaml"));
        Assert.Contains("AutomationProperties.AutomationId=\"Clip.AskClaude\"", window.Split("x:Key=\"ClipRow\"")[1].Split("</MenuFlyout>")[0]);
        var timeline = File.ReadAllText(Path.Combine(app, "Controls", "TimelineView.cs"));
        Assert.Contains("model?.OpenAskClaudeOnTimeRange()", timeline);
        Assert.Contains("HitItem(args.GetPosition(track)) is { } hit) { OpenItem(hit.Item)", timeline);
        var items = File.ReadAllText(Path.Combine(app, "Controls", "TimelineView.Items.cs"));
        Assert.Contains("case TimelineItemEditor.Effect: model?.RequestTimelineEffectOpen(item.Id.Value)", items);
        var page = File.ReadAllText(Path.Combine(app, "Pages", "EditorPage.xaml"));
        Assert.Contains("<controls:AskClaudeBoxOverlay x:Name=\"AskClaudeBox\"/>", page);
        var makeIt = File.ReadAllText(Path.Combine(app, "Pages", "EditorPage.MakeIt.cs"));
        Assert.Contains("new WindowsAskClaudeVision(", makeIt);
        var chatPage = File.ReadAllText(Path.Combine(app, "Pages", "EditorPage.AgentChat.cs"));
        Assert.Contains("ViewModel.OpenAskClaudeInChat = AskInChat;", chatPage);
        Assert.Contains("ViewModel.TimelineEffectOpenRequested +=", chatPage);
        Assert.False(File.Exists(Path.Combine(app, "Controls", "AskClaudePanel.cs")));
        Assert.False(File.Exists(Path.Combine(app, "Pages", "EditorPage.AskClaude.cs")));
    }
}
#endif
