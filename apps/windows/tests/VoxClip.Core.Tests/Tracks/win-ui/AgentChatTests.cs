#if WIN_UI_TESTS
using System.Text.Json;
using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.Text.Json.Nodes;
using VoxClip.App.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Process;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using VoxClip.Core.Tests.Tracks.WinAi;
using VoxClip.Core.Tests.Tracks.WinUi;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests;

public sealed class AgentChatTests
{
    [Fact]
    public async Task KeptClaudeRevisionShowsItsVersion()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot,
            new ScriptedConnector(replay["replies"]!.AsArray().Concat([replay["aimedRevisionReply"]])), "fixture", defaultMode: AgentMode.Claude);
        var cancellation = TestContext.Current.CancellationToken;
        await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), cancellation);
        var original = session.Project.AgentThread!.Turns.Last();
        var selected = original.Changes.Last();
        await session.SendAsync(new("Reconsider this word.", [], Aim: AgentAim.Change(original.Id, selected.Id)), cancellation);
        project = AgentTurns.KeepChange(session.Project, original.Id, selected.Id);
        var chat = new AgentChatViewModel(() => project, (_, _) => false);
        var row = Assert.Single(chat.ReviewRows, row => row.Change.Id == selected.Id);
        Assert.Equal(2, row.Change.ReviewVersion);
        Assert.Equal("Kept · v2", chat.ReviewRowDetails(row).Marker);
    }

    [Fact]
    public void DeletedOverlayChangePlaysWhereTheOverlayWas()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/deleted-item-preview.json"))!;
        var source = ProjectSerialization.Deserialize(FixtureLoader.ReadText(vector["project"]!.GetValue<string>()));
        var prior = VoxClip.Core.Domain.ContextDemo.ContextDemoProject.UpgradeToV4(source) with
            { ClipEffects = [JsonSerializer.SerializeToElement(vector["effect"])] };
        var change = Assert.IsType<AgentChange>(AgentTurns.Change(prior, prior with { ClipEffects = [] }, "t1-c1", "Remove title", "Remove title"));
        var turn = new AgentTurn("t1", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Remove the title.", []), "fixture", "fixture",
            "Removed the title.", [], AgentTurnState.Pending, [change], [], []);
        var project = prior with { SchemaVersion = 8, ClipEffects = [], AgentThread = new("thread", AgentMode.Propose, [turn]) };
        var chat = new AgentChatViewModel(() => project, (_, _) => false);
        var at = vector["at"]!.GetValue<double>();
        var within = vector["within"]!.GetValue<double>();
        foreach (var before in new[] { true, false })
        {
            chat.SetBefore(before);
            Assert.Equal(before, chat.ComparingBefore);
            var timeline = RenderCallerInputs.Timeline(before ? prior : project, null);
            var (start, end) = chat.ChangePreviewSpan(new(turn, change), timeline, null);
            var mapped = timeline.MapTime(at);
            Assert.True(start <= mapped && mapped <= end && start >= mapped - within, $"{before} {start}-{end}");
        }
    }

    [Fact]
    public void OlderChangeRowWithoutOneOwningClipDisablesReviseWithAReason()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/change-owner-cases.json"))!;
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        foreach (var item in vector["cases"]!.AsArray())
        {
            var wire = replay["project"]!.DeepClone();
            var clips = wire["edits"]!["clips"]!.AsArray();
            clips.Add(vector["clip"]!.DeepClone());
            foreach (var removed in item!["remove"]?.AsArray().Select(id => id!.GetValue<string>()) ?? [])
                clips.Remove(clips.Single(clip => clip!["id"]!.GetValue<string>() == removed));
            wire["edits"]!["cutWordIds"] = item["cut"]!.DeepClone();
            var turn = vector["turn"]!.DeepClone();
            turn["changes"] = new JsonArray(new JsonObject
            {
                ["id"] = "t1-c1", ["label"] = "Cut a word.", ["undoName"] = "Cut", ["state"] = "applied",
                ["patch"] = new JsonArray(new JsonObject { ["path"] = "/edits/cutWordIds", ["before"] = new JsonArray(), ["after"] = item["cut"]!.DeepClone() }),
            });
            wire["agentThread"] = new JsonObject { ["id"] = "thread", ["mode"] = "propose", ["turns"] = new JsonArray(turn) };
            wire["schemaVersion"] = 8;
            var project = ProjectSerialization.Deserialize(wire.ToJsonString());
            var chat = new AgentChatViewModel(() => project, (_, _) => false) { ShowChanges = true };
            var row = Assert.Single(chat.ReviewRows, row => row.Change.Id == "t1-c1");
            var expected = item["owner"] is null ? vector["reason"]!.GetValue<string>() : null;
            Assert.True(expected == chat.ReviseCardReason(row), item["name"]!.GetValue<string>());
        }
    }

    /// <summary>A provider that always gives this connector, as a page with one chosen agent does.</summary>
    private static Func<AgentChatProvision> Fixed(ILlmConnector connector) =>
        () => new AgentChatProvision.Bound(new(connector.Id, "fixture"), connector);

    [Fact]
    public async Task MarkedFrameGoesOnlyToTheChosenConnector()
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (_, _) => false);
        JsonObject Done(string say) => new() { ["say"] = say, ["calls"] = new JsonArray(), ["done"] = true };
        var chosen = new VoxClip.Core.Tests.Tracks.WinAi.ScriptedConnector([Done("Blurred it.")]) { SupportsImages = true };
        var unchosen = new VoxClip.Core.Tests.Tracks.WinAi.ScriptedConnector([Done("Not chosen.")], ConnectorId.Codex) { SupportsImages = true };
        // Both are registered, so a Send that picked the wrong one would reach it.
        var registered = new Dictionary<ConnectorId, ILlmConnector> { [ConnectorId.ClaudeCode] = chosen, [ConnectorId.Codex] = unchosen };
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        var session = chat.NewSession(project, FixtureLoader.SharedRoot, Fixed(registered[ConnectorId.ClaudeCode]),
            recapture: (_, _) => Task.FromResult<LlmImage?>(image));
        var mark = Assert.IsType<AgentAim>(AgentAim.Mark(project.Edits.ActiveClipId, 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), project));
        await session.SendAsync(new("Blur this.", [], mark), TestContext.Current.CancellationToken);
        Assert.Same(image, Assert.Single(Assert.Single(chosen.Requests).Images));
        Assert.Empty(unchosen.Requests);
    }

    /// <summary>A chat whose page readers record every read made after <paramref name="closed"/> says the page went (r23 C4).</summary>
    private static AgentChatViewModel Watched(Project project, Func<bool> closed, List<string> touched)
    {
        void Note(string what) { if (closed()) lock (touched) touched.Add(what); }
        return new AgentChatViewModel(() => { Note("project"); return project; }, (next, _) => { Note("replace"); project = next; return true; })
        {
            ReadLiveContext = () => { Note("context"); return new(); },
            ReadReviewLevel = () => { Note("review level"); return AgentReviewLevel.Balanced; },
        };
    }

    /// <summary>r23 C4 (EE4): the page closes while a Send waits for its marked picture. When the picture comes back, the
    /// stopped run builds nothing: it never reads the page's project, context or review level again, and sends nothing.</summary>
    [Fact]
    public async Task ClosingWhileASendAwaitsItsPictureNeverReadsThePageAgain()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = Basis();
        var closed = false;
        var touched = new List<string>();
        var chat = Watched(project, () => Volatile.Read(ref closed), touched);
        var connector = new VoxClip.Core.Tests.Tracks.WinAi.ScriptedConnector(
            [new JsonObject { ["say"] = "Blurred it.", ["calls"] = new JsonArray(), ["done"] = true }]) { SupportsImages = true };
        var capturing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        chat.AttachSession(chat.NewSession(project, FixtureLoader.SharedRoot, Fixed(connector), recapture: async (_, _) =>
        {
            capturing.TrySetResult();
            await release.Task;
            return image;
        }));
        var mark = Assert.IsType<AgentAim>(AgentAim.Mark(project.Edits.ActiveClipId, 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), project));
        var sending = chat.SendAsync(new AgentRequest("Blur this.", [], mark), ct: ct);
        await capturing.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);

        chat.CloseSession();
        Volatile.Write(ref closed, true);
        release.TrySetResult();
        try { await sending.WaitAsync(TimeSpan.FromSeconds(5), ct); } catch (OperationCanceledException) { }
        Assert.Empty(touched);
        Assert.Empty(connector.Requests);
    }

    /// <summary>r23 C4: the page closes during a run while its Send is still outstanding. The reply that comes back afterwards
    /// is dropped without reading the page, and nothing else is sent.</summary>
    [Fact]
    public async Task ClosingDuringARunNeverReadsThePageAgain()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = Basis();
        var closed = false;
        var touched = new List<string>();
        var chat = Watched(project, () => Volatile.Read(ref closed), touched);
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var read = new JsonObject { ["say"] = "Reading the clip.", ["done"] = false,
            ["calls"] = new JsonArray(new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() }) };
        var connector = new VoxClip.Core.Tests.Tracks.WinAi.ScriptedConnector(new VoxClip.Core.Tests.Tracks.WinAi.ScriptedConnector.Reply[]
        {
            async (_, model, _) =>
            {
                entered.TrySetResult();
                await release.Task;
                return new(null, read, model, new StopKind.Complete(), null, null);
            },
            (_, model, _) => Task.FromResult(new RawCompletion(null, new JsonObject { ["say"] = "Done.", ["calls"] = new JsonArray(), ["done"] = true },
                model, new StopKind.Complete(), null, null)),
        });
        chat.AttachSession(chat.NewSession(project, FixtureLoader.SharedRoot, Fixed(connector)));
        var sending = chat.SendAsync(new AgentRequest("Tidy this clip.", []), ct: ct);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);

        chat.CloseSession();
        Volatile.Write(ref closed, true);
        release.TrySetResult();
        try { await sending.WaitAsync(TimeSpan.FromSeconds(5), ct); } catch (OperationCanceledException) { }
        Assert.Empty(touched);
        Assert.Single(connector.Requests);
    }

    /// <summary>#114 H1: a steer whose marked frame was cut goes out with its clip, and the line says so about that queued
    /// message. It doesn't follow the composer: pointing at another mark, clearing it or restoring it leaves the line.</summary>
    [Fact]
    public async Task SteerWhoseMarkedFrameWasCutSaysItWentWithItsClip()
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        JsonObject Step(string say, bool done) => new() { ["say"] = say, ["done"] = done, ["calls"] = done ? new JsonArray()
            : new JsonArray(new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() }) };
        RawCompletion Completion(JsonNode reply, string model) => new(null, reply, model, new StopKind.Complete(), null, null);
        var connector = new VoxClip.Core.Tests.Tracks.WinAi.ScriptedConnector(new VoxClip.Core.Tests.Tracks.WinAi.ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(Step("Reading the clip.", false), model)),
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Step("Reading the clip.", false), model);
            },
            (_, model, _) => Task.FromResult(Completion(Step("Which part should I blur?", true), model)),
        });
        var session = chat.NewSession(project, FixtureLoader.SharedRoot, Fixed(connector));
        chat.AttachSession(session);
        var clipId = project.Edits.ActiveClipId!;
        var mark = Assert.IsType<AgentAim>(AgentAim.Mark(clipId, 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), project));
        var cancellation = TestContext.Current.CancellationToken;
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(clipId)), cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await session.SteerAsync(new("Blur this.", [], mark), cancellation);
            var later = project.Transcript!.Words.First(word => word.Start > mark.SourceSeconds!.Value + 0.5);
            project = project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                ? clip with { StartWordId = later.Id } : clip).ToArray() } };
            chat.UpdateProject();
            Assert.Null(chat.Notice);
        }
        finally
        {
            // The creator points at a mark that survives the trim before the steer goes out.
            chat.SetAim(AgentAim.Mark(clipId, 1, FrameMark.Box(new(0.1, 0.1, 0.2, 0.2)), project));
            release.SetResult();
        }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(3, connector.Requests.Count);
        var surviving = Assert.IsType<AgentAim>(chat.Aim);
        Assert.False(surviving.IsSameMark(mark));
        var said = AgentChatViewModel.MarkCutRequestNotice(AgentAim.Clip(clipId));
        Assert.Equal("A message’s marked frame was cut, so it went out with its clip.", said);
        Assert.Equal(said, chat.Notice?.Text);
        chat.SetAim(null);
        Assert.Equal(said, chat.Notice?.Text);
        chat.SetAim(surviving);
        Assert.Equal(said, chat.Notice?.Text);
    }

    [Fact]
    public async Task MoreMarkedSteersThanPicturesSaySoInTheComposer()
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        JsonObject Step(string say, bool done) => new() { ["say"] = say, ["done"] = done, ["calls"] = done ? new JsonArray()
            : new JsonArray(new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() }) };
        RawCompletion Completion(JsonNode reply, string model) => new(null, reply, model, new StopKind.Complete(), null, null);
        var connector = new VoxClip.Core.Tests.Tracks.WinAi.ScriptedConnector(new VoxClip.Core.Tests.Tracks.WinAi.ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(Step("Reading the clip.", false), model)),
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Step("Reading the clip.", false), model);
            },
            (_, model, _) => Task.FromResult(Completion(Step("Blurred the marked parts.", true), model)),
        }) { SupportsImages = true };
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        var session = chat.NewSession(project, FixtureLoader.SharedRoot, Fixed(connector),
            recapture: (_, _) => Task.FromResult<LlmImage?>(image));
        chat.AttachSession(session);
        var clipId = project.Edits.ActiveClipId!;
        var cancellation = TestContext.Current.CancellationToken;
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(clipId)), cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            for (var index = 1; index <= AgentChatSession.MaxMarkPictures + 1; index++)
            {
                var mark = Assert.IsType<AgentAim>(AgentAim.Mark(clipId, 1, FrameMark.Box(new(0.1 * index, 0.25, 0.2, 0.25)), project));
                await session.SteerAsync(new("And this one.", [], mark), cancellation);
            }
        }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(AgentChatSession.MaxMarkPictures, connector.Requests[^1].Images.Count);
        Assert.Equal(AgentChatViewModel.PicturesCappedNotice(3, 1), chat.Notice?.Text);
        Assert.Equal("3 pictures went with those messages, so Claude gets the other mark’s position.", chat.Notice?.Text);
    }

    [Fact]
    public async Task RestoredMarkPicturesComeOnlyFromThePausedViewerOnItsClip()
    {
        var project = Basis();
        var clip = project.Edits.ActiveClipId!;
        var other = project.Edits.Clips.First(entry => entry.Id != clip).Id;
        var shape = FrameMark.Box(new(0.25, 0.25, 0.5, 0.5));
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        var ct = TestContext.Current.CancellationToken;
        var chat = new AgentChatViewModel(() => project, (_, _) => false);
        var composer = new FrameMarkComposer();
        var calls = new List<string>();
        Task<LlmImage?> Viewer(double seconds, FrameMark _, CancellationToken __) { calls.Add($"viewer {seconds:0.###}"); return Task.FromResult<LlmImage?>(image); }
        Task<LlmImage?> Send(AgentAim mark, bool paused = true, bool after = true) => chat.MarkedImageAsync(mark, composer,
            (aim, token) => AgentChatViewModel.RecaptureMarkAsync(aim, project, clip, paused, after, Viewer, token), ct);
        // Ask again on a mark from another clip: the viewer shows the active clip, so Claude gets the mark's position. The
        // recording's raw frame would skip the clip's crop, blur and look, so it is never read (ADR-R48).
        var offClip = Assert.IsType<AgentAim>(AgentAim.Mark(other, 1, shape, project));
        // The session says so once the request goes out, not while the picture is taken (#114 ZW1, I4).
        Assert.Null(await Send(offClip));
        Assert.Empty(calls);
        Assert.Null(chat.Notice);
        // On the mark's clip while playing, or while Before shows: text too.
        var onClip = Assert.IsType<AgentAim>(AgentAim.Mark(clip, 1, shape, project));
        Assert.Null(await Send(onClip, paused: false));
        Assert.Null(await Send(onClip, after: false));
        Assert.Empty(calls);
        // Paused on the mark's clip in the After state: the viewer's still at the mapped edited time.
        Assert.Same(image, await Send(onClip));
        Assert.Equal($"viewer {onClip.FrameTime(project)!.Value.Edited:0.###}", Assert.Single(calls));
    }

    /// <summary>#114 QW1: the running turn's own mark, cut between its steps, goes out with its clip on the next step, and the
    /// line says a message went with its clip without calling it queued.</summary>
    [Fact]
    public async Task ATurnsOwnMarkCutBetweenStepsSaysAMessageWentWithItsClip()
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        JsonObject Step(string say, bool done) => new() { ["say"] = say, ["done"] = done, ["calls"] = done ? new JsonArray()
            : new JsonArray(new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() }) };
        var connector = new VoxClip.Core.Tests.Tracks.WinAi.ScriptedConnector(new VoxClip.Core.Tests.Tracks.WinAi.ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Step("Reading the clip.", false), model);
            },
            (_, model, _) => Task.FromResult(Completion(Step("Blurred it.", true), model)),
        });
        var session = chat.NewSession(project, FixtureLoader.SharedRoot, Fixed(connector));
        chat.AttachSession(session);
        var clipId = project.Edits.ActiveClipId!;
        var mark = Assert.IsType<AgentAim>(AgentAim.Mark(clipId, 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), project));
        var cancellation = TestContext.Current.CancellationToken;
        var sending = session.SendAsync(new("Blur this.", [], mark), cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            var later = project.Transcript!.Words.First(word => word.Start > mark.SourceSeconds!.Value + 0.5);
            project = project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                ? clip with { StartWordId = later.Id } : clip).ToArray() } };
            chat.UpdateProject();
        }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Equal("A message’s marked frame was cut, so it went out with its clip.", chat.Notice?.Text);
    }

    public enum Decision { ClipKeep, KeepAll, KeepAllAndExport, TurnKeep, SidebarKeep, ClipUndo, Dismiss, RowAction, Mode, KeptClipUndo, FindClipsKeep }

    /// <summary>#114 I5, J4: every successful decision retires the request notice posted before it: a clip card's Keep and
    /// Undo, Keep All, Keep All and Export, a turn's Keep, the sidebar's Keep and Dismiss on the chat clip, and a mode change.
    /// A row's Rewrite, Export or Make it postable keeps only a Find Clips suggestion first; a chat clip is already a kept
    /// row, so a row action on it decides nothing and the line stays. #114 K4, OM1: a clip card's Undo on a clip already
    /// kept, and Keep on a Find Clips card in the chat, are decisions too. Every decision keeps the quote.</summary>
    [Theory]
    [InlineData(Decision.ClipKeep)]
    [InlineData(Decision.KeepAll)]
    [InlineData(Decision.KeepAllAndExport)]
    [InlineData(Decision.TurnKeep)]
    [InlineData(Decision.SidebarKeep)]
    [InlineData(Decision.ClipUndo)]
    [InlineData(Decision.Dismiss)]
    [InlineData(Decision.RowAction)]
    [InlineData(Decision.Mode)]
    [InlineData(Decision.KeptClipUndo)]
    [InlineData(Decision.FindClipsKeep)]
    public async Task EveryDecisionRetiresTheRequestNoticeBeforeIt(Decision decision)
    {
        var editor = new EditorViewModel(Basis());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        editor.Chat = chat;
        editor.Changed += (_, _) => chat.UpdateProject();
        static JsonObject Proposal(string title, int start) => new() { ["tool"] = "propose_timeline",
            ["args"] = new JsonObject { ["newClip"] = new JsonObject { ["kind"] = "stretch", ["title"] = title },
                ["parts"] = new JsonArray(new JsonObject { ["startWord"] = start, ["endWord"] = start + 2 }), ["reason"] = title } };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(new RawCompletion(null,
            new JsonObject { ["say"] = "Two clips", ["done"] = true, ["calls"] = new JsonArray(Proposal("Copper", 14), Proposal("Lantern", 9)) },
            model, new StopKind.Complete(), null, null)));
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture");
        chat.AttachSession(session);
        await chat.SendAsync("Make two clips", TestContext.Current.CancellationToken);
        var turn = Assert.Single(chat.Turns);
        Assert.True(turn.Turn.IsPending);
        var clip = turn.ClipCards[0].Id;
        if (decision == Decision.KeptClipUndo)
        {
            chat.KeepClip(clip);
            Assert.EndsWith("Kept", chat.Turns[0].ClipCards[0].Meta);
        }
        if (decision == Decision.FindClipsKeep)
        {
            var words = editor.Project.Transcript!.Words;
            clip = Assert.Single(editor.AddAiResult(new("lantern-run", editor.Project.ModifiedAt, "fixture", "fixture", ClipPreset.Best, null,
                editor.Project.Transcript.Language, new string('a', 64), [new AiClip("Lantern keeper", "One short story", 8, words[20].Id, words[24].Id)])));
            Assert.Contains(chat.Turns.SelectMany(row => row.ClipCards), card => card.Id == clip);
        }
        // A message with a position-only mark went out before the decision, and an earlier message wasn't sent.
        session.PictureUnavailable!(AgentAim.Clip(editor.Project.Edits.ActiveClipId));
        HandBack(chat, "Make it shorter.");
        var quoted = AgentChatSession.NotSentNotice(["Make it shorter."]);
        Assert.Equal(AgentChatViewModel.PictureUnavailableNotice, chat.Notice?.Text);
        Assert.Equal(quoted, QuoteText(chat));
        switch (decision)
        {
            case Decision.KeptClipUndo:
                chat.UndoClip(clip);
                Assert.DoesNotContain(editor.Project.Edits.Clips, item => item.Id == clip);
                Assert.Null(chat.Notice);
                Assert.Equal(quoted, QuoteText(chat));
                // One undo step: undoing it brings the kept clip back.
                editor.Undo();
                Assert.Contains(editor.Project.Edits.Clips, item => item.Id == clip);
                editor.Redo();
                break;
            case Decision.FindClipsKeep:
                chat.KeepClip(clip);
                Assert.Contains(editor.Project.Edits.Clips, item => item.Id == clip && item.Selected);
                break;
            case Decision.ClipKeep: chat.KeepClip(clip); break;
            case Decision.SidebarKeep: Assert.True(editor.Keep(clip)); break;
            case Decision.RowAction:
                Assert.True(editor.KeepForRowAction(clip));
                Assert.EndsWith("Pending", Assert.Single(chat.Turns).ClipCards[0].Meta);
                Assert.Equal(AgentChatViewModel.PictureUnavailableNotice, chat.Notice?.Text);
                return;
            case Decision.ClipUndo: chat.UndoClip(clip); break;
            case Decision.Dismiss: Assert.True(editor.Dismiss(clip)); break;
            case Decision.Mode: Assert.True(chat.SetMode(AgentMode.Claude)); break;
            case Decision.KeepAll: chat.KeepAll(); break;
            case Decision.TurnKeep: chat.Keep(turn.Turn.Id); break;
            default:
                Assert.True(await editor.TryStartVideoExportAsync([new ExportTarget.FullEdit()], [ExportAspect.Landscape], () => Task.CompletedTask));
                break;
        }
        if (decision is Decision.ClipKeep or Decision.SidebarKeep)
            Assert.EndsWith("Kept", Assert.Single(chat.Turns).ClipCards[0].Meta);
        else if (decision is Decision.ClipUndo or Decision.Dismiss) Assert.DoesNotContain(editor.Project.Edits.Clips, item => item.Id == clip);
        else if (decision == Decision.Mode) Assert.Equal(AgentMode.Claude, chat.Mode);
        else if (decision is not (Decision.KeptClipUndo or Decision.FindClipsKeep)) Assert.False(Assert.Single(chat.Turns).Turn.IsPending);
        Assert.Null(chat.Notice);
        Assert.Equal(quoted, QuoteText(chat));
    }

    /// <summary>#114 K5: Remove and Dismiss on a clip the chat still proposes are the chat's decisions, so they wait while a
    /// turn can publish: refused during the next request's check and while it runs, saying why (#114 NW2), and the clip
    /// stays. Once the turn ends they work, and retire the line from before them.</summary>
    [Fact]
    public async Task RemovingAPendingChatClipWaitsForTheTurn()
    {
        var editor = new EditorViewModel(Basis());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        editor.Chat = chat;
        editor.Changed += (_, _) => chat.UpdateProject();
        static JsonObject Proposal(string title, int start) => new() { ["tool"] = "propose_timeline",
            ["args"] = new JsonObject { ["newClip"] = new JsonObject { ["kind"] = "stretch", ["title"] = title },
                ["parts"] = new JsonArray(new JsonObject { ["startWord"] = start, ["endWord"] = start + 2 }), ["reason"] = title } };
        static RawCompletion Answer(JsonObject reply, string model) => new(null, reply, model, new StopKind.Complete(), null, null);
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checkedIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var running = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var ran = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Answer(new JsonObject { ["say"] = "Two clips", ["done"] = true,
                ["calls"] = new JsonArray(Proposal("Copper", 14), Proposal("Lantern", 9)) }, model)),
            async (_, model, cancellationToken) =>
            {
                running.SetResult();
                await ran.Task.WaitAsync(cancellationToken);
                return Answer(new JsonObject { ["say"] = "Read it.", ["done"] = true, ["calls"] = new JsonArray() }, model);
            },
        })
        {
            StatusProbe = async (call, ct) =>
            {
                if (call == 2)
                {
                    checking.SetResult();
                    await checkedIn.Task.WaitAsync(ct);
                }
                return new ConnectorStatus.Ready();
            },
        };
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture");
        chat.AttachSession(session);
        var cancellation = TestContext.Current.CancellationToken;
        await chat.SendAsync("Make two clips", cancellation);
        var cards = Assert.Single(chat.Turns).ClipCards;
        var (first, second) = (cards[0].Id, cards[1].Id);
        var said = new List<string>();
        editor.Announcement += (_, text) => said.Add(text);
        void Refused()
        {
            const string reason = "Stop the running turn to change this proposal.";
            Assert.Equal(reason, editor.ChatDecisionReason(first));
            said.Clear();
            Assert.False(editor.Remove(first));
            Assert.False(editor.Dismiss(second));
            Assert.False(editor.Keep(second));
            Assert.Equal([reason, reason, reason], said);
            Assert.Contains(editor.Project.Edits.Clips, item => item.Id == first);
            Assert.Contains(editor.Project.Edits.Clips, item => item.Id == second);
        }
        var sending = chat.SendAsync("Read the clips", cancellation);
        await checking.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try { Refused(); }
        finally { checkedIn.SetResult(); }
        await running.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try { Refused(); }
        finally { ran.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Null(editor.ChatDecisionReason(first));
        session.PictureUnavailable!(AgentAim.Clip(editor.Project.Edits.ActiveClipId));
        Assert.True(editor.Remove(first));
        Assert.Null(chat.Notice);
        session.PictureUnavailable!(AgentAim.Clip(editor.Project.Edits.ActiveClipId));
        Assert.True(editor.Dismiss(second));
        Assert.Null(chat.Notice);
        Assert.DoesNotContain(editor.Project.Edits.Clips, item => item.Id == first || item.Id == second);
    }

    [Fact]
    public void MarkOverlayFollowsTheViewerMapping()
    {
        var project = Basis();
        var clip = project.Edits.ActiveClipId;
        var mark = Assert.IsType<AgentAim>(AgentAim.Mark(clip, 2, FrameMark.Box(new(0.1, 0.4, 0.2, 0.2)), project));
        var time = mark.Seconds!.Value;
        var whole = new ClipEffectRect(0, 0, 1, 1);
        Assert.Equal(0.1, FrameMarkComposer.Shown(mark, clip, time, (null, whole))!.Region()!.Value.X, 9);
        var flipped = new ProjectClipControls(clip!, 1, ClipShape.Square, ClipLook.Original, 0, 0, 0, false, true, 0);
        Assert.Equal(0.7, FrameMarkComposer.Shown(mark, clip, time, (flipped, whole))!.Region()!.Value.X, 9);
        Assert.Null(FrameMarkComposer.Shown(mark, clip, time + 1, (flipped, whole)));
    }

    [Fact]
    public async Task RestoredMarkWithoutAPictureSendsItsPositionAndUndoes()
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (_, _) => false);
        var composer = new FrameMarkComposer();
        // As after Ask again or a reopened project: the mark has no capture from this session.
        var restored = Assert.IsType<AgentAim>(AgentAim.Mark(project.Edits.ActiveClipId, 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), project));
        chat.SetAim(restored);
        var recaptures = 0;
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        Assert.Same(image, await chat.MarkedImageAsync(restored, composer, (_, _) => { recaptures++; return Task.FromResult<LlmImage?>(image); },
            TestContext.Current.CancellationToken));
        Assert.Null(await chat.MarkedImageAsync(restored, composer, (_, _) => { recaptures++; return Task.FromResult<LlmImage?>(null); },
            TestContext.Current.CancellationToken));
        Assert.Equal(2, recaptures);
        Assert.Null(chat.Notice);
        // The session says so when that request goes out (#114 I4).
        chat.PictureUnavailable(restored);
        Assert.Equal("Picture not available for that message, so Claude gets the mark’s position.", chat.Notice?.Text);
        Assert.True(chat.UndoMark(composer));
        Assert.Equal(AgentAimKind.Clip, chat.CurrentAim.Kind);
    }

    [Fact]
    public void PictureMarkPausesMovesResizesAndClearsInComposer()
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (_, _) => false);
        Assert.True(FrameMarkComposer.ShowsTool(false, true));
        Assert.False(FrameMarkComposer.ShowsTool(true, true));
        Assert.False(FrameMarkComposer.ShowsTool(false, false));
        var moved = FrameMarkComposer.Nudge(FrameMarkComposer.KeyboardBox, 0.02, 0, resize: false);
        var resized = FrameMarkComposer.Nudge(moved, 0.02, 0, resize: true);
        var source = resized.Region()!.Value;
        Assert.Equal(0.395, source.X, 9);
        Assert.Equal(0.27, source.Width, 9);
        var clip = project.Edits.ActiveClipId;
        var mark = Assert.IsType<AgentAim>(AgentAim.Mark(clip, 2, resized, project));
        var previous = new AgentAim(AgentAimKind.Moment, ClipId: clip, Seconds: 2);
        var composer = new FrameMarkComposer();
        composer.Remember(new(mark, previous, new("Mark", "image/jpeg", [], 320, 180)));
        chat.SetAim(mark);
        Assert.StartsWith("Mark at 0:02 · ", chat.AimLabel(chat.CurrentAim));
        chat.SetAim(composer.Undo(chat.Aim)!.Previous);
        Assert.Equal(previous, chat.CurrentAim);
        chat.SetAim(mark);
        chat.SetAim(null);
        Assert.Equal(AgentAimKind.Clip, chat.CurrentAim.Kind);
    }

    [Fact]
    public async Task PaidSkillCancellationAtTheWindowsLaunchLockReleasesTheHold()
    {
        if (!OperatingSystem.IsWindows()) Assert.Skip("Windows process-create lock.");
        var root = Directory.CreateTempSubdirectory();
        try
        {
            using var cancellation = new CancellationTokenSource();
            var budget = new MakeItBudget(1m);
            var launchLock = typeof(System.Diagnostics.Process).GetField("s_createProcessLock",
                System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Static)!.GetValue(null)!;
            var result = new TaskCompletionSource<Task<ProcessResult>>(TaskCreationOptions.RunContinuationsAsynchronously);
            var request = new ProcessRequest(Path.Combine(Environment.SystemDirectory, "cmd.exe"),
                ["/d", "/c", "echo started>started.txt"], root.FullName, null, TimeSpan.FromSeconds(15));
            bool waitedForLock;
            AgentSkillDraft.Dispatch dispatch;
            using (var hold = Assert.IsType<MakeItBudget.Purchase>(budget.ReservePurchase(0.03m)))
            {
                dispatch = new AgentSkillDraft.Dispatch(() => hold.Capture(0.03m));
                var worker = new Thread(() => result.SetResult(new ProcessRunner().RunAsync(
                    request with { SkillDraftDispatch = dispatch }, null, cancellation.Token)));
                lock (launchLock)
                {
                    worker.Start();
                    waitedForLock = SpinWait.SpinUntil(() => (worker.ThreadState & ThreadState.WaitSleepJoin) != 0,
                        TimeSpan.FromSeconds(5));
                    cancellation.Cancel();
                }
                var running = await result.Task.WaitAsync(TimeSpan.FromSeconds(10), TestContext.Current.CancellationToken);
                await Assert.ThrowsAnyAsync<OperationCanceledException>(() => running);
            }
            Assert.True(waitedForLock);
            Assert.False(dispatch.WasSent);
            Assert.False(File.Exists(Path.Combine(root.FullName, "started.txt")));
            Assert.Equal(0m, budget.Spent);
            Assert.Equal(1m, budget.Remaining);
        }
        finally { root.Delete(recursive: true); }
    }

    [Fact]
    public async Task SaveAsSkillOpensAnUnsavedRecipeOnlyForAFinishedTurn()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/save-as-skill.json"))!;
        string Text(string key) => fixture[key]!.GetValue<string>();
        var connector = new ScriptedConnector(new JsonNode?[] { new JsonObject { ["markdown"] = Text("recipe") } });
        var running = Turn() with { Id = "running", State = AgentTurnState.Running };
        var finished = Turn() with { Request = new(Text("message"), []), Summary = Text("reply"), CompletedAt = DateTimeOffset.UnixEpoch };
        var project = Basis() with { AgentThread = new("thread", AgentMode.Propose, [running, finished]) };
        var directory = Directory.CreateTempSubdirectory();
        try
        {
            var settings = new SkillsSettingsModel();
            var store = new SkillEditorStore(FixtureLoader.SharedRoot, directory.FullName);
            settings.Load(store);
            var chat = new AgentChatViewModel(() => project, (_, _) => false)
            {
                Provider = new(ConnectorId.ClaudeCode, "Claude Code", "on your plan", UsesApiKey: false),
                // The picker offers both, as the page's does: a turn's draft is about its own connector (#112).
                Agents = [new(ConnectorId.ClaudeCode, "Claude Code", "on your plan", UsesApiKey: false),
                    new(ConnectorId.Codex, "Codex", "billed to your key", UsesApiKey: true)],
                PrepareSkill = (turn, ct) => AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, connector, ct),
                OpenSkill = settings.OpenDraft,
            };
            chat.Refresh();
            var runningRow = chat.Turns.Single(row => row.Turn.Id == running.Id);
            var finishedRow = chat.Turns.Single(row => row.Turn.Id == finished.Id);
            Assert.NotNull(runningRow.SkillDraft?.Reason);
            Assert.Null(Assert.IsType<AgentSkillDraftRow>(finishedRow.SkillDraft).Reason);
            var cancellation = TestContext.Current.CancellationToken;
            await chat.PrepareSkillAsync(running, cancellation);
            Assert.Empty(connector.Requests);
            chat.Provider = new(ConnectorId.Codex, "Codex", "billed to your key", UsesApiKey: true);
            chat.Refresh();
            Assert.Null(Assert.IsType<AgentSkillDraftRow>(chat.Turns.Single(row => row.Turn.Id == finished.Id).SkillDraft).Reason);
            await chat.PrepareSkillAsync(finished, cancellation);
            Assert.Single(connector.Requests);
            Assert.True(settings.IsEditing && settings.HasUnsaved);
            Assert.Equal(Text("recipe"), settings.Markdown);
            Assert.Null(settings.Selected);
            Assert.False(Directory.Exists(Path.Combine(directory.FullName, "skills")));
            var editor = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI/Pages/EditorPage.AgentChat.cs"));
            Assert.Contains("OpenSkill = OpenSkillDraft", editor);
            Assert.Contains("SettingsWindow.ShowSkillDraft(store, markdown, paid);", editor);
            var window = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI/SettingsWindow.xaml.cs"));
            Assert.Contains("skills.OpenDraft(markdown, paid);", window);
            Assert.Contains("ShowSection(\"Skills\");", window);
        }
        finally { directory.Delete(recursive: true); }
    }

    [Fact]
    public async Task AnApprovalClickWhileAnotherClipsCheckIsSuspendedAppliesAtOnce()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/parallel-clips.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText(fixture["project"]!.GetValue<string>()));
        var clip1 = fixture["clip1"]!.GetValue<string>();
        var clip2 = fixture["clip2"]!.GetValue<string>();
        var firstChecking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.Anthropic, (_, model, _) => Task.FromResult(new RawCompletion(null,
            new JsonObject { ["say"] = "Done.", ["done"] = true, ["calls"] = new JsonArray() }, model, new StopKind.Complete(), null, null)))
        {
            StatusProbe = async (callIndex, ct) =>
            {
                if (callIndex == 1)
                {
                    firstChecking.TrySetResult();
                    await releaseFirst.Task.WaitAsync(ct);
                }
                return new ConnectorStatus.Ready();
            }
        };
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        chat.AttachSession(new(project, FixtureLoader.SharedRoot, connector, "fixture"));
        var cancellation = TestContext.Current.CancellationToken;

        // Clip 1's dispatch waits on its suspended check; Clip 2 goes straight to the session and shows the card.
        var first = chat.SendAsync(new AgentRequest("Tighten clip one", [], AgentAim.Clip(clip1)), ct: cancellation);
        await firstChecking.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await chat.SendAsync(new AgentRequest("Tighten clip two", [], AgentAim.Clip(clip2)), ct: cancellation);
        var deadline = DateTimeOffset.UtcNow.AddSeconds(5);
        while (chat.Approval is null && DateTimeOffset.UtcNow < deadline) await Task.Delay(10, cancellation);
        var approval = Assert.IsType<AgentChatApproval>(chat.Approval);

        await chat.RespondAsync(approval, true, cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.True(chat.Session!.IsApproved(chat.Session.Binding!));
        Assert.Null(chat.Approval);

        releaseFirst.SetResult();
        await first.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        // Both clips reached the connector, and neither asked again.
        Assert.Equal(2, connector.Requests.Count);
        Assert.Null(chat.Approval);
    }

    [Fact]
    public async Task DeclinedKeyKeepsTheReopenedSkillDraftDisabled()
    {
        var connector = new ScriptedConnector(new JsonNode?[]
        {
            new JsonObject { ["say"] = "Kept the first invented beat.", ["done"] = true, ["calls"] = new JsonArray() },
            new JsonObject { ["say"] = "Kept the next invented beat.", ["done"] = true, ["calls"] = new JsonArray() },
        }, ConnectorId.Anthropic);
        var finished = Turn() with { Connector = "anthropic", CompletedAt = DateTimeOffset.UnixEpoch };
        var project = Basis() with { AgentThread = new("thread", AgentMode.Propose, [finished]) };
        var budget = new MakeItBudget(2m);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; }, cap: () => budget)
        {
            PrepareSkill = (turn, ct) => AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, connector, ct),
            OpenSkill = (_, _) => throw new InvalidOperationException("No skill request should start."),
            // While idle, approval reads the binding the page would start on (#112).
            CurrentBinding = () => (new AgentChatBinding(connector.Id, "fixture"), "Anthropic"),
        };
        chat.AttachSession(new(project, FixtureLoader.SharedRoot, connector, "fixture"));
        var cancellation = TestContext.Current.CancellationToken;
        await chat.SendAsync("Keep the first invented beat.", cancellation);
        var approval = Assert.IsType<AgentChatApproval>(chat.Approval);
        AgentSkillDraftRow Row() => Assert.IsType<AgentSkillDraftRow>(chat.Turns.Single(row => row.Turn.Id == finished.Id).SkillDraft);
        Assert.NotNull(Row().Reason);
        await chat.PrepareSkillAsync(finished, cancellation);
        Assert.Empty(connector.Requests);
        await chat.RespondAsync(approval, false, cancellation);
        var reason = Row().Reason;
        await chat.PrepareSkillAsync(finished, cancellation);
        var quote = Row().Price;
        await chat.ConfirmSkillAsync(cancellation);
        Assert.Equal("Approve this key for the thread to draft a skill.", reason);
        Assert.Null(quote);
        Assert.Empty(connector.Requests);
        // Not Now ends the hold and drops nothing (#112): the queue waits for Run on, and a request sent now is saved behind
        // it. Run on checks again: the banner asks, and Allow runs the queue.
        Assert.Null(chat.Approval);
        Assert.NotNull(chat.QueueRunOn);
        await chat.SendAsync("Keep the next invented beat.", cancellation);
        Assert.Null(chat.Approval);
        Assert.Equal(2, chat.QueuedBubbles.Count);
        await chat.ResumeQueuedAsync(chat.QueueRunOn?.Binding, cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        var again = Assert.IsType<AgentChatApproval>(chat.Approval);
        await chat.RespondAsync(again, true, cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await chat.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Null(Row().Reason);
        Assert.Equal(2, connector.Requests.Count);
    }

    [Fact]
    public void ChangesViewKeepsItsSelectionAndKeepsOnlySafeRows()
    {
        var fixture = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/agent-chat/pending-turn.voxclip"));
        var project = fixture with { AgentThread = null };
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        Assert.False(chat.ShowChanges);
        Assert.Empty(chat.ReviewRows);
        chat.ShowChanges = true;

        var thread = fixture.AgentThread!;
        var turn = Assert.Single(thread.Turns);
        var safe = Assert.Single(turn.Changes);
        // A current row names its clip; an older row in this clipless project could not be revised (OlderRevisionReason).
        var flagged = safe with { Id = "flagged", Check = "Listen for a rough join.", Review = AgentReviewState.NeedsYou, ClipId = "clip-flagged" };
        project = fixture with { AgentThread = thread with { Turns = [turn with { Changes = [safe, flagged] }] } };
        Assert.True(chat.ShowChanges);
        var row = Assert.Single(chat.ReviewRows, row => row.State == AgentReviewState.NeedsYou);
        AgentProposalChange? revealed = null;
        chat.ReviewRequested += (entry, _) => revealed = entry;
        chat.OpenReviewRow(row);
        Assert.Equal(flagged.Id, revealed?.Change.Id);
        Assert.Equal(flagged.Id, chat.OpenChange?.Change.Id);
        Assert.True(chat.HandleChangeKey("down"));
        Assert.Equal(safe.Id, chat.OpenChange?.Change.Id);
        Assert.True(chat.HandleChangeKey("up"));
        Assert.Equal(flagged.Id, chat.OpenChange?.Change.Id);
        var composer = new Microsoft.UI.Xaml.Controls.TextBox();
        var composerFocus = new Microsoft.UI.Xaml.DependencyObject { Parent = composer };
        Assert.False(chat.HandleChangeKey("r", focusedElement: composerFocus));
        Assert.True(chat.HandleChangeKey("r"));
        Assert.Equal(AgentAim.Change(turn.Id, flagged.Id), chat.CurrentAim);
        var saved = project;
        Assert.True(chat.HandleChangeKey("\\"));
        Assert.True(chat.ComparingBefore);
        Assert.Same(saved, project);
        Assert.True(chat.HandleChangeKey("\\"));
        Assert.False(chat.ComparingBefore);
        Assert.True(chat.HandleChangeKey("escape"));
        Assert.Null(chat.OpenChange);
        chat.OpenChangeCard(row.Entry, AgentChatViewModel.ChangeCardSource.Turn);
        Assert.True(chat.HandleChangeKey("up"));
        Assert.Equal(safe.Id, chat.OpenChange?.Change.Id);
        Assert.True(chat.HandleChangeKey("down"));
        Assert.Equal(flagged.Id, chat.OpenChange?.Change.Id);
        chat.KeepSafeReviewRows();
        Assert.Equal([AgentReviewState.Kept, AgentReviewState.NeedsYou], chat.ReviewRows.Select(row => row.State));
        Assert.True(chat.HandleChangeKey("k"));
        Assert.Null(chat.OpenChange);
        Assert.Equal([AgentReviewState.Kept, AgentReviewState.Kept], chat.ReviewRows.Select(row => row.State));
    }

    [Fact]
    public void TimelineMarkerInvokesTheChangeCardCommand()
    {
        var basis = TimelineBasis("full");
        var proposed = basis with { Edits = basis.Edits with { Corrections = new Dictionary<string, string> { ["w3"] = "agent" } } };
        var (_, chat) = OpenReview(basis, proposed);
        var row = Assert.Single(chat.ReviewRows);
        chat.OpenTimelineChangeCard("missing");
        Assert.Null(chat.OpenChange);
        chat.OpenTimelineChangeCard(row.Change.Id);
        Assert.Equal(row.Change.Id, chat.OpenChange?.Change.Id);
    }

    [Fact]
    public void ChangesConfirmationUsesTheDisplayedUndoPlan()
    {
        var basis = TimelineBasis("full");
        var proposed = basis with { Edits = basis.Edits with { Corrections = new Dictionary<string, string> { ["w3"] = "agent" } } };
        var (editor, chat) = OpenReview(basis, proposed);
        Assert.True(editor.Apply(new EditOperation.Correct("w3", "first hand edit")));
        var row = Assert.Single(chat.ReviewRows);
        chat.OpenChangeCard(row.Entry, AgentChatViewModel.ChangeCardSource.Timeline);
        Assert.Equal(row.Change.Id, chat.OpenChange?.Change.Id);
        Assert.True(chat.HandleChangeKey("x"));
        var displayed = Assert.IsType<AgentTurns.UndoPlan>(chat.ChangeUndoConfirmation);
        Assert.True(displayed.RequiresConfirmation);
        Assert.True(editor.Apply(new EditOperation.Correct("w3", "second hand edit")));

        chat.ResolveChangeUndo(true);

        Assert.Equal("second hand edit", editor.Project.Edits.Corrections["w3"]);
        var refreshed = Assert.IsType<AgentTurns.UndoPlan>(chat.ChangeUndoConfirmation);
        Assert.True(refreshed.RequiresConfirmation);
        Assert.False(refreshed.Matches(displayed));
    }

    [Theory]
    [InlineData("cut", "0:02")]
    [InlineData("title", "0:01")]
    [InlineData("zoom", "0:01")]
    public void ChangesRowsShowTheEditedTimeOfTheirRevealAnchor(string kind, string expected)
    {
        var basis = TimelineBasis("full");
        basis = basis with { Edits = basis.Edits with { CutWordIds = ["w2", "w3"] } };
        var changed = kind switch
        {
            "cut" => basis with { Edits = basis.Edits with { CutWordIds = ["w2", "w3", "w7"] } },
            "title" => basis with { ClipEffects = TimelineBasis(kind).ClipEffects },
            _ => basis with { MotionCues = TimelineBasis(kind).MotionCues },
        };
        var (_, chat) = OpenReview(basis, changed);

        Assert.Equal(expected, chat.ReviewRowDetails(Assert.Single(chat.ReviewRows)).Time);
    }

    [Fact]
    public void ChangesRowsUseTheFirstCutInStoryPlaybackOrder()
    {
        var basis = TimelineBasis("story");
        var clip = Assert.Single(basis.Edits.Clips);
        basis = basis with { Edits = basis.Edits with { Clips = [clip with { Parts = clip.PlayParts.Reverse().ToArray() }] } };
        var changed = basis with { Edits = basis.Edits with { CutWordIds = ["w4", "w11"] } };
        var (_, chat) = OpenReview(basis, changed);

        Assert.Equal("0:01", chat.ReviewRowDetails(Assert.Single(chat.ReviewRows)).Time);
    }

    [Fact]
    public void ChangesRowsAnnounceStateSeparatelyFromTheMarker()
    {
        var change = new AgentChange("zoom", "Move closer", "Zoom", AgentChangeState.Applied, []);
        var applied = new AgentChatViewModel.ReviewRow(new(Turn(), change), AgentReviewState.Applied);
        Assert.Equal("0:02, Move closer, Applied, Zoom", applied.AccessibilityName("0:02", "Zoom"));

        var waiting = new AgentChatViewModel.ReviewRow(new(Turn(), change with { Check = "Check the framing." }), AgentReviewState.NeedsYou);
        Assert.Equal("0:02, Move closer, Needs you, Zoom, Check the framing.", waiting.AccessibilityName("0:02", "Zoom"));
    }

    private sealed class ChipControl(AgentSuggestions.Chip chip)
    {
        internal AgentSuggestions.Chip Chip { get; set; } = chip;
    }

    [Fact]
    public void MalformedKitImportExplainsTheFieldInline()
    {
        var replay = JsonNode.Parse(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "fixtures/agent-chat/replays/style-kit-request.json")))!;
        var scenario = replay["importErrorReplay"]!;
        var kit = replay["request"]!["styleKit"]!;
        kit["clipStyle"]!["maxLengthSec"] = scenario["maxLengthSec"]!.DeepClone();
        var directory = Directory.CreateTempSubdirectory();
        try
        {
            var file = Path.Combine(directory.FullName, "test.voxclipkit");
            File.WriteAllText(file, kit.ToJsonString());
            var library = new StyleKitLibrary(directory.FullName);
            var error = Assert.Throws<VoxClipException>(() => library.ImportFile(file, TestContext.Current.CancellationToken));
            Assert.Equal(scenario["expected"]!.GetValue<string>(), StyleKitSettingsModel.ImportErrorMessage(error));
        }
        finally { directory.Delete(recursive: true); }
    }

    [Fact]
    public void SettingsDescribeSavedEffects()
    {
        var kit = new StyleKit("weekend", "Weekend", 1, new ClipStyle("auto", "auto", "auto", 30, ["9:16"], "off", new Dictionary<string, ClipCaptionPick>()),
            EffectTemplates: new Dictionary<string, JsonElement>
            {
                ["overlay-text"] = JsonSerializer.SerializeToElement(new { text = "Copper lantern", position = "bottom", animation = "fade" }),
                ["look"] = JsonSerializer.SerializeToElement(new { look = "softSkin", amount = 65 })
            });
        Assert.Equal(new[] { ("Look", "Look: softSkin · Amount: 65%"), ("Overlay text", "Copper lantern · Position: bottom · Animation: fade") },
            StyleKitSettingsModel.SavedEffects(kit));
    }

    [Fact]
    public void StaleStyleKitSaveReloadsAndKeepsTheTypedName()
    {
        var directory = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        try
        {
            var library = new StyleKitLibrary(directory);
            var loaded = new StyleKit("weekend", "Weekend", 1, new ClipStyle("auto", "auto", "auto", 30, ["9:16"], "off", new Dictionary<string, ClipCaptionPick>()));
            library.Save(loaded);
            var latest = library.Update(loaded with { MusicTaste = "Soft bells" });
            var result = StyleKitSettingsModel.Save(library, loaded, "  Evening  ", "");
            Assert.Equal(latest.Version, result.Kit.Version);
            Assert.Equal("  Evening  ", result.Name);
            Assert.Equal("This kit changed elsewhere. Reloaded it.", result.Notice);
            var saved = StyleKitSettingsModel.Save(library, result.Kit, result.Name, result.Kit.MusicTaste!);
            Assert.Equal("Evening", saved.Kit.Name);
            Assert.Equal("Soft bells", saved.Kit.MusicTaste);
            Assert.Equal(latest.Version + 1, saved.Kit.Version);
        }
        finally { if (Directory.Exists(directory)) Directory.Delete(directory, recursive: true); }
    }

    [Fact]
    public void StyleKitMentionSelectsAndSendsTheSavedVersion()
    {
        var (editor, _) = AskClaudeAppTests.Open();
        var directory = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        try
        {
            var library = new StyleKitLibrary(directory);
            library.Migrate(new ClipStyle("mine", "off", "auto", 30, ["9:16"], "off", new Dictionary<string, ClipCaptionPick>()));
            var chat = new AgentChatViewModel(() => editor.Project, (_, _) => false) { OpenStyleKits = () => library };
            var original = library.Kit(StyleKit.MigrationId)!;
            library.Import((original with { Id = "weekend", Name = "Weekend" }).Data());
            chat.Draft = "Edit @";
            var kits = chat.StyleKitMatches("");
            Assert.Equal(2, kits.Count);
            var spoken = new List<string>();
            chat.Announced += (_, message) => spoken.Add(message.Text);
            chat.MoveStyleKitHighlight(1);
            Assert.Equal(kits[1].Id, chat.HighlightedStyleKit?.Id);
            Assert.Equal($"Weekend, Not current, {kits[1].Summary()}", Assert.Single(spoken));
            chat.MoveStyleKitHighlight(-1);
            Assert.Equal(kits[0].Id, chat.HighlightedStyleKit?.Id);
            Assert.Equal($"{kits[0].Name}, Current kit, {kits[0].Summary()}", chat.StyleKitAccessibilityName(kits[0]));
            Assert.Equal(chat.StyleKitAccessibilityName(kits[0]), spoken.Last());
            spoken.Clear();
            chat.Draft = "Edit @Week";
            Assert.Equal(kits[1].Id, chat.HighlightedStyleKit?.Id);
            Assert.Equal(chat.StyleKitAccessibilityName(kits[1]), Assert.Single(spoken));
            chat.Draft = "Edit @Weeke";
            Assert.Single(spoken);
            var kit = chat.HighlightedStyleKit!;
            chat.PickStyleKit(kit);
            Assert.Equal("Edit ", chat.Draft);
            Assert.Equal(kits[1].Id, chat.ChosenStyleKit?.Id);
            var request = Assert.IsType<AgentRequest>(chat.TakeDraft());
            Assert.Equal("Edit", request.Text);
            Assert.Equal(kit.Version, request.StyleKit?.Version);
            Assert.Null(chat.ChosenStyleKit);
            chat.Draft = "Edit @";
            Assert.True(chat.DismissMentions());
            Assert.Null(chat.MentionQuery);
            Assert.Equal("Edit @", chat.Draft);
        }
        finally { if (Directory.Exists(directory)) Directory.Delete(directory, recursive: true); }
    }

    [Fact]
    public void SlashDraftSendsUnchangedAfterDismissingSkillPicker()
    {
        var (editor, _) = AskClaudeAppTests.Open();
        var chat = new AgentChatViewModel(() => editor.Project, (_, _) => false);
        const string text = "/usr/bin/ffmpeg appears in the transcript ";
        chat.Draft = text;
        Assert.True(chat.SkillPickerOpen);
        Assert.Null(chat.TakeDraft());
        chat.DismissSkills();
        Assert.Equal(text, Assert.IsType<AgentRequest>(chat.TakeDraft()).Text);
    }

    [Fact]
    public void RefreshingChipLabelsAndOrderKeepsTheFocusedControlAttached()
    {
        var filler = AgentSuggestions.CutFillers.Chip(null);
        var tighten = AgentSuggestions.TightenPauses.Chip(null);
        var find = AgentSuggestions.FindClips.Chip(null);
        var focused = new ChipControl(tighten);
        ObservableCollection<ChipControl> controls = [new(filler), focused, new(find)];
        controls.CollectionChanged += (_, change) =>
        {
            Assert.NotEqual(NotifyCollectionChangedAction.Reset, change.Action);
            Assert.False(change.OldItems?.Contains(focused) == true);
        };

        var target = UpdateChips(controls, [tighten with { Label = "Tighten these pauses" }, find, filler], focused);

        Assert.Same(focused, target);
        Assert.Same(focused, controls[0]);
        Assert.Equal("Tighten these pauses", focused.Chip.Label);
        Assert.Equal(new[] { tighten.Id, find.Id, filler.Id }, controls.Select(control => control.Chip.Id));
    }

    [Fact]
    public void DisablingOrRemovingAFocusedChipMovesForwardOrBackToTheComposer()
    {
        var filler = AgentSuggestions.CutFillers.Chip(null);
        var tighten = AgentSuggestions.TightenPauses.Chip("No pauses to tighten here.");
        var find = AgentSuggestions.FindClips.Chip(null);
        var next = new ChipControl(find);
        ObservableCollection<ChipControl> controls = [new(filler), new(tighten), next];

        Assert.Same(next, UpdateChips(controls, [filler with { Enabled = false }, tighten, find], controls[0]));
        Assert.Same(next, UpdateChips(controls, [tighten, find], controls[0]));
        Assert.Null(UpdateChips(controls, [tighten], next));
    }

    private static ChipControl? UpdateChips(ObservableCollection<ChipControl> controls, IReadOnlyList<AgentSuggestions.Chip> chips, ChipControl focused) =>
        ChatChipStrip.Reconcile(controls, chips, control => control.Chip.Id, chip => new(chip), (control, chip) => control.Chip = chip, focused);

    [Fact]
    public void TheChipStripUpdatesExistingControlsAndFallsBackToTheComposer()
    {
        var path = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI/Controls/AgentChatView.xaml.cs"));
        var source = File.ReadAllText(path);

        Assert.DoesNotContain("SuggestionChips.Children.Clear()", source);
        Assert.Contains("ChatChipStrip.Reconcile", source);
        Assert.Contains("WorkspaceFocusTarget.Focus(focusState)", source);
    }

    [Fact]
    public void FindClipsChipOpensTheMenuFlowWithoutBlockingThinTranscripts()
    {
        var pages = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI/Pages"));
        var chat = File.ReadAllText(Path.Combine(pages, "EditorPage.AgentChat.cs"));
        var shell = File.ReadAllText(Path.Combine(pages, "EditorPage.Shell.cs"));

        Assert.DoesNotContain("HasThinTranscript", chat);
        Assert.Contains("OpenShellJobAsync(ShellJob.FindClips)", chat);
        Assert.Contains("OpenShellJobAsync(ShellJob.FindClips)", shell);
    }

    [Fact]
    public async Task ShapeIdeasSendChatNotesAndStayVisibleWhenDisabled()
    {
        using var data = new ShapeSkillData();
        var (editor, _) = AskClaudeAppTests.Open();
        var project = editor.Project;
        string? sendReason = "Choose an AI in Settings to chat.";
        var chat = new AgentChatViewModel(() => project, (_, _) => false, sendReason: () => sendReason, data: data.Locations);
        var catalog = JsonNode.Parse(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "data/agent-shape-chips.json")))!;
        var ideas = catalog["ideas"]!.AsArray();
        chat.Refresh();
        var chips = chat.Chips.Where(chip => chip.Id.StartsWith("shape-", StringComparison.Ordinal)).ToArray();
        Assert.Equal(ideas.Select(idea => idea!["id"]!.GetValue<string>()), chips.Select(chip => chip.Id));
        Assert.Equal("Story · story-clip", Assert.Single(chips, chip => chip.Id == "shape-story").Label);
        Assert.Equal("Showreel · showreel", Assert.Single(chips, chip => chip.Id == "shape-showreel").Label);
        Assert.Equal("Single stretch · single-stretch", Assert.Single(chips, chip => chip.Id == "shape-single").Label);
        Assert.All(chips, chip => { Assert.False(chip.Enabled); Assert.Equal(sendReason, chip.Reason); });

        sendReason = null;
        chat.Refresh();
        var story = Assert.Single(chat.Chips, chip => chip.Id == "shape-story");
        Assert.True(story.Enabled);
        AgentRequest? sent = null;
        await chat.UseChipAsync(story, (request, _) => { sent = request; return Task.CompletedTask; });
        Assert.Equal("Make a story from the whole take", sent?.Text);
        Assert.Equal("story-clip", sent?.Skill?.Name);
        Assert.Contains("Use a transition only where time or place changes between parts.", sent?.Skill?.Text);

        project = project with { Transcript = project.Transcript! with { Words = [] } };
        chat.Refresh();
        var disabled = chat.Chips.Where(chip => chip.Id.StartsWith("shape-", StringComparison.Ordinal)).ToArray();
        Assert.Equal(chips.Select(chip => chip.Id), disabled.Select(chip => chip.Id));
        Assert.All(disabled, chip => { Assert.False(chip.Enabled); Assert.Equal(catalog["noWordsReason"]!.GetValue<string>(), chip.Reason); });
    }

    private sealed class ShapeSkillData : IDisposable
    {
        private readonly DirectoryInfo directory = Directory.CreateTempSubdirectory("voxclip-shape-chips-");
        internal DataLocations Locations => DataLocations.Resolve(directory.FullName, directory.FullName, testing: true);
        public void Dispose() => directory.Delete(recursive: true);
    }

    [Fact]
    public void PickedSkillSendsTheTextSavedAfterItWasPicked()
    {
        using var data = new ShapeSkillData();
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (_, _) => false, data: data.Locations);
        chat.Draft = "/stakes";
        chat.PickHighlightedSkill();
        Assert.Equal("hook", chat.ChosenSkill?.Name);
        var shipped = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "skills", "hook", "SKILL.md"));
        var header = shipped.IndexOf("\n---\n", 1, StringComparison.Ordinal) + "\n---\n".Length;
        const string body = "Open on the invented crash, then the fix.";
        new SkillEditorStore(FixtureLoader.SharedRoot, data.Locations.Root).Save(shipped[..header] + body + "\n", "hook");
        var request = Assert.IsType<AgentRequest>(chat.TakeDraft());
        Assert.Equal("hook", request.Skill?.Name);
        Assert.Equal(body, request.Skill?.Text);
    }

    [Fact]
    public void WorkspaceActionsStayFindableWithoutAnAgent()
    {
        var (editor, _) = AskClaudeAppTests.Open();
        var chat = new AgentChatViewModel(() => editor.Project, (_, _) => false) { WorkspaceEditor = editor };
        chat.Refresh();
        var expected = JsonNode.Parse(File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot,
            "fixtures/agent-chat/workspace-actions.json")))!.AsArray();
        Assert.Equal(expected.Where(action => action!["selection"]!.GetValue<bool>()).Select(action => action!["id"]!.GetValue<string>()),
            AgentSuggestions.WorkspaceActions.Where(action => action.Edit is not null).Select(action => action.Id));
        foreach (var action in expected)
        {
            var chip = Assert.Single(chat.Chips, item => item.Id == action!["id"]!.GetValue<string>());
            Assert.Equal(action!["label"]!.GetValue<string>(), chip.Label);
            if (!chip.Enabled) Assert.False(string.IsNullOrWhiteSpace(chip.Reason));
        }
    }

    [Fact]
    public void OpenClipsWithManyFillersHaveOneLocalCutFillersChip()
    {
        var editor = new EditorViewModel(Basis());
        for (var number = 10; number <= 13; number++)
            Assert.True(editor.Apply(new EditOperation.Correct($"w{number}", "um")));
        var chat = new AgentChatViewModel(() => editor.Project, (_, _) => false) { WorkspaceEditor = editor };
        chat.Refresh();

        var chip = Assert.Single(chat.Chips, item => item.Id == "cut-fillers");
        Assert.Equal("Cut Fillers", chip.Label);
        Assert.Empty(chip.Prompt);
    }

    [Fact]
    public async Task ALocalChipAndSelectionEditsKeepOrdinaryUndoWithoutSending()
    {
        var (editor, _) = AskClaudeAppTests.Open();
        var selected = editor.Words[10].Id;
        var outside = editor.Words[14].Id;
        Assert.True(editor.Apply(new EditOperation.Correct(selected, "um")));
        Assert.True(editor.Apply(new EditOperation.Correct(outside, "um")));
        editor.Select(10);
        var before = editor.Project.Edits;
        var chat = new AgentChatViewModel(() => editor.Project, (_, _) => false) { WorkspaceEditor = editor };
        chat.Refresh();
        var chip = Assert.Single(chat.Chips, item => item.Id == "cut-fillers");
        Assert.Null(chat.ChipReason(chip));
        await chat.UseChipAsync(chip, (_, _) => throw new InvalidOperationException("Local actions never send chat requests."));
        Assert.Contains(selected, editor.Project.Edits.CutWordIds);
        Assert.Contains(outside, editor.Project.Edits.CutWordIds);
        Assert.Empty(chat.Turns);
        editor.Undo();
        Assert.Equal(before.CutWordIds, editor.Project.Edits.CutWordIds);
        editor.Select(10);
        Assert.True(editor.RunWorkspaceEdit(AgentSuggestions.CutFillers, selection: true));
        Assert.Equal(before.CutWordIds.Append(selected).ToHashSet(), editor.Project.Edits.CutWordIds.ToHashSet());
        Assert.True(editor.RunWorkspaceEdit(AgentSuggestions.RestoreCuts, selection: true));
        Assert.Equal(before.CutWordIds, editor.Project.Edits.CutWordIds);
        Assert.Equal(before.Corrections, editor.Project.Edits.Corrections);
    }

    [Fact]
    public async Task ProjectGroupSuggestionIsPrivateUnmeteredAndOptIn()
    {
        var ct = TestContext.Current.CancellationToken;
        var shared = FixtureLoader.SharedRoot;
        var runner = new LlmRunner(new GroupSuggestionTestKeys(), LlmCatalog.Load(shared), new Redactor());
        var unmetered = new ScriptedConnector(new[] { JsonNode.Parse("""{"group":"Product tips"}""") });
        var metered = new ScriptedConnector(Array.Empty<JsonNode?>(), authMethod: "api_key");
        const string title = "Desk notes";
        var opening = Enumerable.Range(1, 24).Select(number => $"word{number}").ToArray();
        var words = opening.Append("never send these words").ToArray();
        Assert.Null(await ProjectGroupSuggestion.SuggestAsync(shared, runner, null, "fixture", title, words, ct));
        Assert.Null(await ProjectGroupSuggestion.SuggestAsync(shared, runner, metered, "fixture", title, words, ct));
        Assert.Empty(metered.Requests);
        var name = await ProjectGroupSuggestion.SuggestAsync(shared, runner, unmetered, "fixture", title, words, ct);
        Assert.Equal("Product tips", name);
        var request = Assert.Single(unmetered.Requests);
        Assert.Null(request.CachedBlock);
        Assert.Empty(request.Images);
        var payload = JsonSerializer.Deserialize<Dictionary<string, string>>(request.Instruction)!;
        Assert.Equal(2, payload.Count);
        Assert.Equal(title, payload["title"]);
        Assert.Equal(string.Join(' ', opening), payload["firstWords"]);
        var groups = ProjectGroups.Read(new AppSettings("voxclip-settings/1"));
        var id = groups.Create("product tips");
        Assert.Empty(Assert.Single(groups.Entries).Projects);
        Assert.True(groups.AcceptSuggestion(name!, new("desk", null)));
        Assert.Equal(id, Assert.Single(groups.Entries).Id);
        Assert.Equal("desk", Assert.Single(Assert.Single(groups.Entries).Projects).Id);
    }

    private sealed class GroupSuggestionTestKeys : IKeyProvider
    {
        public Task<string?> GetKeyAsync(string account, CancellationToken ct) => Task.FromResult<string?>(null);
    }

    [Fact]
    public async Task RewriteRetryQuotesAndBuysOnlyTheUnfinishedPhrase()
    {
        var basis = Basis();
        var offer = new AgentOffer("voice", AgentOfferKind.Revoice, "Voice offer in Rewrite", "0.01", AgentOfferState.Offered,
            Target: basis.Edits.Clips[0].Id);
        var project = AgentTurns.Record(Turn() with { Offers = [offer] }, basis, "thread");
        var reply = string.Join(" ", Enumerable.Range(10, 17).Select(index => RewriteSmokeTests.LongRunWords.Contains(index)
            ? "a much clearer phrasing" : "word" + index));
        var connector = new RewriteAutoFixTests.Connector(reply, (_, _) => new JsonArray());
        using var session = RewriteAutoFixTests.Session(connector, last: 26);
        var runners = Enumerable.Range(0, 3).Select(index => new RewriteAutoFixTests.Runner((_, _) =>
        {
            session.RecordChatVoiceAsset("take-" + index);
            return (0, RewriteAutoFixTests.Passed);
        })
        {
            Fails = (send, _) =>
            {
                session.RecordChatVoiceCharge(Guid.NewGuid(), 0.01m);
                return index == 2 && send == 1 ? (new VoiceLabException(VoiceLabErrorKind.InvalidAudio), true) : null;
            }
        }).ToArray();
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session));
        RewriteOwnTakeTests.ConfigureWithSource(session, index => runners[index]);
        Assert.Equal(3, session.GenerationWindows.Count);
        var budget = new MakeItBudget(0.50m);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; },
            cap: () => budget, openOffer: (_, _) => Task.CompletedTask);
        session.ConfigureChatOffer(offer, chat);

        decimal remainingAtApproval = 0;
        async Task<VoiceLabTakeRunParts> QuoteAndGenerate()
        {
            await session.DiscoverWindowsAsync();
            var quote = Assert.IsType<VoiceLabTakeRunParts>(session.PreparedBatch);
            session.MarkBatchEstimateShown(quote);
            await session.GenerateWindowsAsync((_, _, _, _) => { remainingAtApproval = budget.Remaining; return Task.FromResult(true); },
                _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
            return quote;
        }

        var first = await QuoteAndGenerate();
        Assert.Equal(3, first.Windows.Count);
        var firstTake = Assert.Single(session.GenerationWindows[0].Rows, row => row.Selectable).Id;
        var secondTake = Assert.Single(session.GenerationWindows[1].Rows, row => row.Selectable).Id;
        Assert.DoesNotContain(session.GenerationWindows[2].Rows, row => row.Selectable);
        var firstPrepareCount = runners[0].Prepares;
        var secondPrepareCount = runners[1].Prepares;
        var retryTitle = session.GetPriceTitle;

        var retry = await QuoteAndGenerate();

        Assert.Equal((Phrases: 1, Quote: 0.06m, RemainingDuringApproval: 0.41m, Spent: 0.04m,
                Sends: (1, 1, 2), RepricedFinished: false, Kept: (true, true), FinishedRetry: true),
            (Phrases: retry.Windows.Count, Quote: retry.Estimate.Usd!.Value, RemainingDuringApproval: remainingAtApproval, Spent: AgentOffers.Spent(project),
                Sends: (runners[0].Sends, runners[1].Sends, runners[2].Sends),
                RepricedFinished: runners[0].Prepares != firstPrepareCount || runners[1].Prepares != secondPrepareCount,
                Kept: (session.GenerationWindows[0].Rows.Any(row => row.Id == firstTake && row.Selectable),
                    session.GenerationWindows[1].Rows.Any(row => row.Id == secondTake && row.Selectable)),
                FinishedRetry: session.GenerationWindows[2].Rows.Any(row => row.Selectable)));
        Assert.Multiple(
            () => Assert.Equal("Get Price · 1 phrase", retryTitle),
            () => Assert.False(session.HasPhrasesToPrice));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task RewriteRetryQuotesAndBuysBothPhrasesAfterVoiceChange(bool replacementPasses)
    {
        var reply = string.Join(" ", Enumerable.Range(10, 12).Select(index => RewriteSmokeTests.LongRunWords.Contains(index)
            ? "a much clearer phrasing" : "word" + index));
        var connector = new RewriteAutoFixTests.Connector(reply, (_, _) => new JsonArray());
        using var session = RewriteAutoFixTests.Session(connector, last: 21);
        var voicesSent = new List<string>[] { [], [] };
        var runners = Enumerable.Range(0, 2).Select(index => new RewriteAutoFixTests.Runner((_, _) => (0, RewriteAutoFixTests.Passed))
        {
            Score = send => send == 1 ? 1 : .9,
            Fails = (send, input) =>
            {
                voicesSent[index].Add(input.RecordId);
                if (index == 1 && send == 1) return (new VoiceLabException(VoiceLabErrorKind.InvalidAudio), true);
                return index == 0 && send == 2 && !replacementPasses
                    ? (new VoiceLabException(VoiceLabErrorKind.InvalidAudio), false) : null;
            }
        }).ToArray();
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session));
        session.ConfigureGenerationFactory(index => new(runners[index],
            _ => Task.FromResult(new RewriteGenerationChoices([new("record-a", "Voice A"), new("record-b", "Voice B")],
                [new("eleven_v4", "Eleven v4", ["en"], true, false, 5000, 1)])),
            (voice, model, seed, ct) => session.GenerationInputAsync(voice, model, seed, true,
                (_, _) => Task.FromResult((RewriteOwnTakeTests.Source, session.Envelope!)), ct, index),
            _ => Task.FromResult(true), _ => Task.FromResult<decimal?>(null), () => session.GenerationIsCurrent));
        Assert.Equal(2, session.GenerationWindows.Count);

        async Task<VoiceLabTakeRunParts> QuoteAndGenerate()
        {
            await session.DiscoverWindowsAsync();
            var quote = Assert.IsType<VoiceLabTakeRunParts>(session.PreparedBatch);
            session.MarkBatchEstimateShown(quote);
            await session.GenerateWindowsAsync((_, _, _, _) => Task.FromResult(true), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
            return quote;
        }

        var first = await QuoteAndGenerate();
        Assert.Equal(2, first.Windows.Count);
        var firstWindow = session.GenerationWindows[0];
        var firstTake = Assert.Single(firstWindow.Rows, row => row.Receipt is not null && row.Audio is not null);
        Assert.DoesNotContain(session.GenerationWindows[1].Rows, row => row.Selectable);
        Assert.True(firstWindow.ReviewedInputsCurrent);
        await session.ChooseVoiceForWindowsAsync("record-b");
        Assert.False(firstWindow.ReviewedInputsCurrent);

        var retry = await QuoteAndGenerate();

        Assert.Equal((Phrases: 2, Price: first.Estimate.Usd, FirstVoiceHistory: "record-a,record-b",
                SecondVoiceHistory: "record-a,record-b", KeptAudio: true),
            (Phrases: retry.Windows.Count, Price: retry.Estimate.Usd, FirstVoiceHistory: string.Join(",", voicesSent[0]),
                SecondVoiceHistory: string.Join(",", voicesSent[1]),
                KeptAudio: ReferenceEquals(firstWindow.Rows.SingleOrDefault(row => row.Id == firstTake.Id)?.Audio, firstTake.Audio)));
        var replacement = firstWindow.Rows.SingleOrDefault(row => row.Selectable && firstWindow.InputFor(row.Id)?.RecordId == "record-b");
        if (replacementPasses) Assert.NotNull(replacement);
        else Assert.Null(replacement);
        Assert.Multiple(
            () => Assert.Equal(replacement?.Id, firstWindow.SelectedTakeId),
            () => Assert.Equal(replacement?.Id, firstWindow.AutomaticTake()?.Id),
            () => Assert.Equal(replacementPasses, firstWindow.HasUsablePaidTake),
            () => Assert.Equal(!replacementPasses, session.HasPhrasesToPrice));
    }

    [Fact]
    public async Task BilledRewriteWithoutATakeCanRetryWithFreshCapApproval()
    {
        var basis = Basis();
        var offer = new AgentOffer("voice", AgentOfferKind.Revoice, "Voice offer in Rewrite", "0.01", AgentOfferState.Offered,
            Target: basis.Edits.Clips[0].Id);
        var project = AgentTurns.Record(Turn() with { Offers = [offer] }, basis, "thread");
        var connector = new RewriteAutoFixTests.Connector(RewriteAutoFixTests.Reply, (_, _) => new JsonArray());
        using var session = RewriteAutoFixTests.Session(connector);
        var firstRequest = Guid.NewGuid();
        var nextRequest = Guid.NewGuid();
        var runner = new RewriteAutoFixTests.Runner((_, _) =>
        {
            session.RecordChatVoiceCharge(firstRequest, 0.02m);
            session.RecordChatVoiceCharge(nextRequest, 0.03m);
            session.RecordChatVoiceAsset("saved-take");
            return (0, RewriteAutoFixTests.Passed);
        })
        {
            Price = _ => 0.05m,
            Fails = (send, _) =>
            {
                if (send != 1) return null;
                session.RecordChatVoiceCharge(firstRequest, 0.02m);
                return (new VoiceLabException(VoiceLabErrorKind.InvalidAudio), true);
            }
        };
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session));
        RewriteAutoFixTests.Configure(session, runner);
        await session.DiscoverWindowsAsync();
        var first = Assert.IsType<VoiceLabTakeRunParts>(session.PreparedBatch);
        var budget = new MakeItBudget(1m);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; },
            cap: () => budget, openOffer: (_, _) => Task.CompletedTask);
        session.ConfigureChatOffer(offer, chat);
        AgentOffer CurrentOffer() => Assert.Single(Assert.Single(project.AgentThread!.Turns).Offers);
        var approvals = 0;
        Task Generate() => session.GenerateWindowsAsync((_, _, _, _) => { approvals++; return Task.FromResult(true); },
            _ => Task.FromResult<VoiceLabMonthlyCap?>(null));

        session.MarkBatchEstimateShown(first);
        await Generate();
        Assert.Equal(0.02m, AgentOffers.Spent(project));
        Assert.Null(CurrentOffer().AssetId);
        Assert.Equal(AgentOfferState.Offered, CurrentOffer().State);

        await session.DiscoverWindowsAsync();
        session.MarkBatchEstimateShown(Assert.IsType<VoiceLabTakeRunParts>(session.PreparedBatch));
        Assert.True(session.CanGenerateAll);
        using (budget.ReservePurchase(budget.Remaining))
        {
            await Generate();
            Assert.Equal(1, runner.Sends);
            Assert.Equal(AgentChatViewModel.PurchaseCapRefusalCopy, session.Problem);
        }
        await Generate();
        Assert.Equal(2, approvals);
        Assert.Equal(2, runner.Sends);
        Assert.Equal(0.05m, AgentOffers.Spent(project));
        Assert.Equal(0.95m, budget.Remaining);
        Assert.Equal(AgentOfferState.Bought, CurrentOffer().State);
        Assert.Equal("saved-take", CurrentOffer().AssetId);
    }

    [Theory]
    [InlineData(true, AgentOfferKind.Revoice)]
    [InlineData(false, AgentOfferKind.Revoice)]
    [InlineData(false, AgentOfferKind.LipSync)]
    public async Task RewriteOfferChecksTheBatchAgainstTheRemainingCap(bool fitsCap, AgentOfferKind kind)
    {
        var basis = Basis();
        var offer = new AgentOffer("voice", kind, "Voice offer in Rewrite", "0.01", AgentOfferState.Offered,
            Target: basis.Edits.Clips[0].Id);
        var project = AgentTurns.Record(Turn() with { Offers = [offer] }, basis, "thread");
        RewriteSession? rewrite = null;
        var runner = new RewriteAutoFixTests.Runner((_, _) =>
        {
            rewrite!.RecordChatVoiceCharge(Guid.Parse("57aab2ac-6116-4552-8d0e-4f569ced5d67"), 0.02m);
            return (0, RewriteAutoFixTests.Passed);
        }) { Price = _ => 0.05m };
        var connector = new RewriteAutoFixTests.Connector(RewriteAutoFixTests.Reply, (_, _) => new JsonArray());
        using var session = rewrite = RewriteAutoFixTests.Session(connector);
        Assert.True(await RewriteAutoFixTests.ProposeAsync(session));
        RewriteAutoFixTests.Configure(session, runner);
        await session.DiscoverWindowsAsync();
        var batch = session.PreparedBatch!;
        session.MarkBatchEstimateShown(batch);
        var exactPrice = batch.Estimate.Usd!.Value;
        Assert.True(exactPrice > 0.01m);
        var budget = new MakeItBudget(exactPrice);
        using var hold = fitsCap ? null : budget.ReservePurchase(0.01m);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; },
            cap: () => budget, openOffer: (_, _) => Task.CompletedTask);
        session.ConfigureChatOffer(offer, chat);
        var confirmations = 0;
        var leave = new ProjectLeaveBoundary(session.Editor);
        var heldAtUpdate = new List<bool>();
        chat.Changed += (_, _) => heldAtUpdate.Add(leave.HasBusyWork);

        await session.GenerateWindowsAsync((review, _, _, _) =>
        {
            Assert.Equal(exactPrice, Assert.IsType<VoiceLabTakeRunParts>(review).Estimate.Usd);
            confirmations++;
            return Task.FromResult(true);
        }, _ => Task.FromResult<VoiceLabMonthlyCap?>(null));

        Assert.Equal(fitsCap ? 1 : 0, confirmations);
        Assert.Equal(fitsCap ? 1 : 0, runner.Sends);
        Assert.Equal(fitsCap ? 0.02m : 0m, AgentOffers.Spent(project));
        if (fitsCap)
        {
            Assert.NotEmpty(heldAtUpdate);
            Assert.All(heldAtUpdate, held => Assert.True(held));
        }
        if (!fitsCap) Assert.Equal("The price or remaining cap changed. Nothing was bought.", chat.Notice?.Text);
        if (!fitsCap && kind == AgentOfferKind.LipSync)
        {
            Assert.Equal("The price or remaining cap changed. Nothing was bought.", session.Problem);
            Assert.True(session.CanGenerateAll);
            Assert.Equal(AgentOfferState.Offered, Assert.Single(Assert.Single(project.AgentThread!.Turns).Offers).State);
            hold!.Dispose();
            await session.GenerateWindowsAsync((_, _, _, _) => Task.FromResult(true), _ => Task.FromResult<VoiceLabMonthlyCap?>(null));
            Assert.Equal(1, runner.Sends);
            Assert.Equal("", session.Problem);
        }
    }

    [Fact]
    public async Task ComposerQueuesAndSteersTheSameSessionWhileAnotherTabIsSelected()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = Basis();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellation) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellation);
                return Completion(model, done: false);
            },
            (_, model, _) => Task.FromResult(Completion(model)),
            (_, model, _) => Task.FromResult(Completion(model)),
        });
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        var progress = new List<string>();
        chat.Announced += (_, line) => { if (line.Activity == "chat.progress") progress.Add(line.Text); };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        chat.AttachSession(session);
        var tabs = new RightColumnTabs();
        Assert.Equal("Tell VoxClip what to make…", chat.Placeholder);
        chat.Draft = "Start";
        var sending = chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            tabs.Open("Rewrite");
            Assert.Equal("Queue a follow-up…", chat.Placeholder);
            Assert.True(chat.IsRunning);
            Assert.Null(chat.SendReason);
            Assert.False(chat.SetMode(AgentMode.Claude));
            chat.Draft = "Queue this";
            var context = new AgentContext(AgentContextKind.Panel, Panel: "music");
            chat.Attach(context);
            await chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct);
            chat.Draft = "Steer this";
            await chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), steer: true, ct: ct);
            Assert.Empty(chat.Attachments);
            Assert.Equal("", chat.Draft);
            Assert.True(tabs.Select(RightColumnTabs.Captions));
            Assert.Contains("Rewrite", tabs.Available);
            Assert.Same(session, chat.Session);
        }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Contains("Steer this", connector.Requests[1].Instruction);
        Assert.DoesNotContain("Queue this", connector.Requests[1].Instruction);
        Assert.Equal(["Start", "Queue this"], chat.Turns.Select(row => row.Turn.Request.Text));
        Assert.Equal("music", Assert.Single(chat.Turns[1].Turn.Request.Context).Panel);
        Assert.Equal("Tell VoxClip what to change…", chat.Placeholder);
        Assert.Equal(["Claude is working, step 1.", "Claude is working, step 2.", "Claude finished.", "Claude is working, step 1.", "Claude finished."], progress);
    }

    [Fact]
    public async Task AFullChatRefusalDuringPreflightIsQuotedWithItsText()
    {
        var ct = TestContext.Current.CancellationToken;
        var basis = FiveQuestions();
        var at = DateTimeOffset.FromUnixTimeSeconds(1_795_790_000);
        var earlier = Enumerable.Range(1, 199).Select(index => new AgentTurn($"t{index}", AgentTurnKind.Agent, at, new($"Earlier request {index}", []),
            "claude-code", "fixture", "", [], AgentTurnState.Pending, [], [], [])).ToArray();
        var project = basis with { AgentThread = new AgentThread($"agent-{basis.Id}", AgentMode.Propose, earlier) };
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = new List<string>();
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, cancellation) =>
        {
            lock (calls) calls.Add(request.Instruction);
            entered.TrySetResult();
            await release.Task.WaitAsync(cancellation);
            return Completion(model);
        }) { AuthMethod = "plan" };
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        var announcements = new List<string>();
        chat.Announced += (_, line) => announcements.Add(line.Text);
        chat.AttachSession(new(project, FixtureLoader.SharedRoot, connector, "fixture"));
        const string Refusal = AgentChatSession.ChatFullReason;

        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        var sending = chat.SendAsync("Start on Clip 1", ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            // The CLI switches to a key: Clip 2 is admitted, then its preflight can't save it to wait for approval.
            connector.AuthMethod = "api_key";
            chat.SetAim(AgentAim.Clip("fq-clip-2"));
            chat.Draft = "Tighten Clip 2";
            await chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => chat.QuoteRows.Count == 1, ct);
            // Refused after the chat accepted it, so it is quoted with its reason, never pushed into the composer (#112).
            var entry = Assert.Single(chat.QuoteRows).Entry;
            Assert.Equal(("Tighten Clip 2", Refusal), (entry.Request.Text, entry.Reason));
            Assert.Equal(AgentChatViewModel.QuoteAnnouncement(entry), announcements[^1]);
            Assert.Equal("", chat.Draft);
        }
        finally { release.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct);
        // Clip 1's finish doesn't clear the quote.
        Assert.Equal(["Tighten Clip 2"], QuoteTexts(chat));
        lock (calls) Assert.DoesNotContain(calls, call => call.Contains("Tighten Clip 2", StringComparison.Ordinal));
        Assert.DoesNotContain(project.AgentThread!.Turns, turn => turn.Request.Text == "Tighten Clip 2");
    }

    // A chat whose 200 rows are all pending, on a CLI billed to a key: a request's preflight asks for spending approval,
    // can't save the request to wait, and refuses it. Connector checks wait at the gate once it is armed.
    // With lastRowQueued, the last row is a saved queued request: the chat opens waiting for Resume, and a new send is
    // refused at admission, before anything is sent.
    private static (AgentChatViewModel Chat, List<string> Calls, Action Arm, TaskCompletionSource Release) FullChatOnAKey(bool lastRowQueued = false,
        bool onPlan = false)
    {
        var basis = FiveQuestions();
        var at = DateTimeOffset.FromUnixTimeSeconds(1_795_790_000);
        var earlier = Enumerable.Range(1, 200).Select(index => new AgentTurn($"t{index}", AgentTurnKind.Agent, at, new($"Earlier request {index}", []),
            "claude-code", "fixture", "", [], lastRowQueued && index == 200 ? AgentTurnState.Queued : AgentTurnState.Pending, [], [], [])).ToArray();
        var project = basis with { AgentThread = new AgentThread($"agent-{basis.Id}", AgentMode.Propose, earlier) };
        var calls = new List<string>();
        var armed = 0;
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, _) =>
        {
            lock (calls) calls.Add(request.Instruction);
            return Task.FromResult(Completion(model));
        })
        {
            AuthMethod = onPlan ? "plan" : "api_key",
            StatusProbe = async (_, ct) =>
            {
                if (Volatile.Read(ref armed) == 1) await release.Task.WaitAsync(ct);
                return new ConnectorStatus.Ready();
            }
        };
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        chat.AttachSession(new(project, FixtureLoader.SharedRoot, connector, "fixture"));
        return (chat, calls, () => Volatile.Write(ref armed, 1), release);
    }

    [Fact]
    public async Task AnImmediateRefusalGoesBackIntoAnEmptyComposerWhole()
    {
        var ct = TestContext.Current.CancellationToken;
        var (chat, calls, _, _) = FullChatOnAKey(lastRowQueued: true);
        var captions = new AgentContext(AgentContextKind.Panel, Panel: "captions");
        chat.Draft = "Tighten the open clip";
        chat.Attach(captions);
        var aim = chat.CurrentAim;
        await chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);

        // Refused before the chat accepted it (#112): the reason shows on the line and the whole request is back.
        Assert.Equal(AgentChatSession.ChatFullReason, chat.Notice?.Text);
        Assert.Empty(chat.QuoteRows);
        Assert.Equal("Tighten the open clip", chat.Draft);
        Assert.Equal([captions], chat.Attachments);
        Assert.Equal(aim, chat.Aim);
        lock (calls) Assert.Empty(calls);
    }

    [Fact]
    public async Task AnAnswerButtonsWordsStayTheModelsWhenTheyComeBackIntoTheComposer()
    {
        // Review 3c: an answer button sends the model's option, not the creator's words (WrittenByCreator false). Refused or
        // quoted and then edited back, it is still the model's when sent from the composer, also with text added, until the
        // composer has been emptied once; so the history never carries its address as the creator's.
        var ct = TestContext.Current.CancellationToken;
        const string answer = "Use https://example.org/chart";
        foreach (var onPlan in new[] { false, true })
        {
            var (chat, calls, _, _) = FullChatOnAKey(lastRowQueued: !onPlan, onPlan: onPlan);
            async Task Refused(AgentRequest request)
            {
                await chat.SendAsync(request, ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
                if (!onPlan) return;
                await WaitUntilAsync(() => chat.QuoteRows.Count == 1, ct);
                Assert.True(chat.EditQuoted(chat.QuoteRows[0].Entry.Key));
            }
            await Refused(new AgentRequest(answer, [], chat.CurrentAim));
            Assert.Equal(answer, chat.Draft);
            Assert.True(chat.DraftIsNotCreators);
            chat.Draft += " please";
            var sent = Assert.IsType<AgentRequest>(chat.TakeDraft());
            Assert.Equal(answer + " please", sent.Text);
            Assert.False(sent.WrittenByCreator);
            // Back again, still the model's.
            await Refused(sent);
            Assert.True(chat.DraftIsNotCreators);
            // Emptied once, what the creator writes next is theirs.
            chat.Draft = "";
            Assert.False(chat.DraftIsNotCreators);
            chat.Draft = answer;
            Assert.True(Assert.IsType<AgentRequest>(chat.TakeDraft()).WrittenByCreator);
            lock (calls) Assert.Empty(calls);
        }
    }

    [Fact]
    public async Task AFullChatQuotesTheRequestEvenWithAFreeSlotAndEditBringsItBackWhole()
    {
        // On the plan nothing waits for approval: the request starts at once, and the chat can't hold its row.
        var ct = TestContext.Current.CancellationToken;
        var (chat, calls, _, _) = FullChatOnAKey(onPlan: true);
        var captions = new AgentContext(AgentContextKind.Panel, Panel: "captions");
        chat.Draft = "Tighten the open clip";
        chat.Attach(captions);
        var aim = chat.CurrentAim;
        await chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await WaitUntilAsync(() => chat.QuoteRows.Count == 1, ct);

        var entry = Assert.Single(chat.QuoteRows).Entry;
        Assert.Equal(AgentChatSession.ChatFullReason, entry.Reason);
        Assert.Equal("", chat.Draft);
        Assert.True(chat.EditQuoted(entry.Key));
        Assert.Empty(chat.QuoteRows);
        Assert.Equal("Tighten the open clip", chat.Draft);
        Assert.Equal([captions], chat.Attachments);
        Assert.Equal(aim, chat.Aim);
        lock (calls) Assert.Empty(calls);
    }

    [Fact]
    public async Task NotNowEndsTheHoldAndTheSavedQueueWaitsForRunOn()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var connector = new ScriptedConnector(Array.Empty<JsonNode?>(), ConnectorId.Anthropic);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        new Choice(connector, "Anthropic").Wire(chat, () => project);
        await chat.SendAsync("First attempt", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        // The waiting request is an ordinary queued row; the banner carries the approval.
        var approval = Assert.IsType<AgentChatApproval>(chat.Approval);
        Assert.Null(chat.QueueRunOn);
        var waiting = Assert.Single(chat.QueuedBubbles);
        Assert.Equal("Up next", waiting.StatusLabel);
        Assert.Equal($"Queued · {waiting.ScopeLabel}", waiting.WorkingRowLabel);

        // Not Now ends the hold (#112): the banner goes, and the saved queue's header names where Run on would run it.
        await chat.RespondAsync(approval, false, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Null(chat.Approval);
        Assert.Equal("Waiting for you to run these on Anthropic", chat.QueueRunOn?.Header);
        Assert.Equal("Run on Anthropic", chat.QueueRunOn?.Action);
        Assert.Equal(["First attempt"], chat.QueuedBubbles.Select(item => item.Text));

        Assert.True(chat.RemoveQueued(waiting.Id));
        Assert.Null(chat.QueueRunOn);
        Assert.Empty(chat.QueuedBubbles);
        Assert.Empty(connector.Requests);
    }

    /// <summary>The page's provider and the binding the Run on header names (#112), as EditorPage wires them. The test
    /// changes the choice as Settings would.</summary>
    private sealed class Choice(ILlmConnector current, string name, string billing = "")
    {
        internal ILlmConnector Current { get; set; } = current;
        internal string Name { get; set; } = name;
        internal string Billing { get; set; } = billing;
        internal string Model { get; set; } = "fixture";
        private Func<AgentMode> mode = () => AgentMode.Propose;
        internal AgentChatBinding Binding => new(Current.Id, Model, Billing: Billing, DefaultMode: mode());

        internal void Wire(AgentChatViewModel chat, Func<Project> project)
        {
            mode = () => chat.Mode;
            chat.CurrentBinding = () => (Binding, Name);
            chat.AttachSession(chat.NewSession(project(), FixtureLoader.SharedRoot, () => new AgentChatProvision.Bound(Binding, Current)));
        }
    }

    /// <summary>r16: a question ends its turn (#114), so it keeps no agent. A Settings change while it is open applies at
    /// once, and the answer goes to the new agent carrying the question.</summary>
    [Fact]
    public async Task ASettingsChangeWhileAQuestionIsOpenSendsItsAnswerToTheNewAgent()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var old = new ScriptedConnector([
            JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}"""),
        ]);
        var fresh = new ScriptedConnector([JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}"""),
            JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")], ConnectorId.Codex);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        var choice = new Choice(old, "Claude Code");
        choice.Wire(chat, () => project);
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var question = Assert.Single(chat.OpenQuestions);

        choice.Current = fresh;
        choice.Name = "Codex";
        Assert.Null(chat.PinnedBinding);
        await chat.AnswerQuestionAsync(question.Turn, "Crisp", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Single(old.Requests);
        Assert.Contains("You asked: \u201CPick a tone\u201D My answer: Crisp", Assert.Single(fresh.Requests).Instruction, StringComparison.Ordinal);
        Assert.Empty(chat.OpenQuestions);

        await chat.SendAsync("Trim the pause", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(2, fresh.Requests.Count);
        Assert.Single(old.Requests);
    }

    [Fact]
    public async Task ASettingsChangeWhileBusyAppliesAtTheNextIdleEdge()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = 0;
        var old = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, token) =>
        {
            if (Interlocked.Increment(ref calls) == 1) await release.Task.WaitAsync(token);
            return new RawCompletion(null, JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}"""), model, new StopKind.Complete(), null, null);
        });
        var fresh = new ScriptedConnector([JsonNode.Parse("""{"say":"Trimmed.","calls":[],"done":true}""")], ConnectorId.Codex);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        AgentChatAgent claude = new(ConnectorId.ClaudeCode, "Claude Code", "on your plan"), codex = new(ConnectorId.Codex, "Codex", "on your ChatGPT plan");
        chat.Agents = [claude, codex];
        chat.Provider = claude;
        var choice = new Choice(old, "Claude Code", "on your plan");
        choice.Wire(chat, () => project);
        var running = chat.SendAsync("Tighten the open clip", ct);
        var deadline = DateTime.UtcNow.AddSeconds(10);
        while (old.Requests.Count == 0 && DateTime.UtcNow < deadline) await Task.Delay(2, ct);
        Assert.True(chat.IsRunning && chat.Busy);

        // While busy the picker waits, and the labels and gates read the pinned agent, whatever Settings says now.
        Assert.Equal(AgentChatViewModel.AgentRunningReason, chat.ProviderReason);
        choice.Current = fresh;
        choice.Name = "Codex";
        choice.Billing = "on your ChatGPT plan";
        chat.Provider = codex;
        Assert.Equal(claude, chat.ShownAgent);
        Assert.Null(chat.SendReason);
        // A follow-up sent now joins the busy period on the agent it began with.
        await chat.SendAsync("Trim the pause", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        release.TrySetResult();
        await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(2, old.Requests.Count);
        Assert.Empty(fresh.Requests);

        // Idle: the labels and the next request read Settings.
        Assert.False(chat.Busy);
        Assert.Null(chat.ProviderReason);
        Assert.Equal(codex, chat.ShownAgent);
        await chat.SendAsync("Cut the intro", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Single(fresh.Requests);
        Assert.All(project.AgentThread!.Turns, turn => Assert.Equal(AgentTurnState.Kept, turn.State));
    }

    /// <summary>M1 (#112): Run on, through the page's step path, while the composer's Stop is still unwinding a request it
    /// caught in its check. The first click reaches the chat: the caught request starts again once, the one queued behind it
    /// runs once, and nothing waits for a second click.</summary>
    [Fact]
    public async Task RunOnWhileAStoppedCheckUnwindsReachesTheChatOnTheFirstClick()
    {
        var ct = TestContext.Current.CancellationToken;
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checks = 0;
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""");
        var connector = new ScriptedConnector([done, done])
        {
            StatusProbe = async (_, _) =>
            {
                if (Interlocked.Increment(ref checks) == 1) await checking.Task;
                return new ConnectorStatus.Ready();
            },
        };
        var project = FiveQuestions();
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        chat.AttachSession(new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture"));
        try
        {
            chat.SetAim(AgentAim.Clip("fq-clip-1"));
            var sending = chat.SendStepAsync(new AgentRequest("Tighten clip one", [], chat.CurrentAim), steer: false, ct);
            await WaitUntilAsync(() => Volatile.Read(ref checks) >= 1, ct);
            await chat.SendStepAsync(new AgentRequest("Then trim clip one", [], chat.CurrentAim), steer: false, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.StopFromComposer();
            var runOn = Assert.IsType<AgentQueueRunOn>(chat.QueueRunOn);
            Assert.True(chat.StepRunning);

            // Nothing says the caught request stopped once Run on has started it again (TW4).
            var spoken = new List<string>();
            chat.Announced += (_, line) => { lock (spoken) spoken.Add(line.Text); };
            await chat.RunQueueStepAsync(runOn.Binding, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            checking.SetResult();
            await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => connector.Requests.Count == 2, ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Null(chat.QueueRunOn);
            Assert.Equal(2, connector.Requests.Count);
            Assert.Empty(chat.QuoteRows);
            Assert.False(chat.StepRunning);
            lock (spoken) Assert.DoesNotContain(spoken, line => line.EndsWith(" stopped.", StringComparison.Ordinal));
        }
        finally { checking.TrySetResult(); }
    }

    /// <summary>N1 (#112): Run on joined while the stopped request still unwinds releases newly authorized work, so the
    /// composer's Stop reaches it again: B stays held behind the stopped request, and C stops.</summary>
    [Fact]
    public async Task ARunOnJoinedWhileStoppedWorkUnwindsReArmsStop()
    {
        var ct = TestContext.Current.CancellationToken;
        var releaseA = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseC = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        static RawCompletion Working(string model) =>
            new(null, JsonNode.Parse("""{"say":"Working","calls":[],"done":false}"""), model, new StopKind.Complete(), null, null);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, _) => { await releaseA.Task; return Working(model); },
            async (_, model, _) => { await releaseC.Task; return Working(model); },
        });
        var project = FiveQuestions();
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        chat.AttachSession(new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture"));
        try
        {
            chat.SetAim(AgentAim.Clip("fq-clip-1"));
            var sendingA = chat.SendStepAsync(new AgentRequest("Polish Clip 1", [], chat.CurrentAim), steer: false, ct);
            await WaitUntilAsync(() => connector.Requests.Count == 1, ct);
            await chat.SendStepAsync(new AgentRequest("Then trim Clip 1", [], chat.CurrentAim), steer: false, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.StopFromComposer();
            chat.SetAim(AgentAim.Clip("fq-clip-2"));
            await chat.SendStepAsync(new AgentRequest("Polish Clip 2", [], chat.CurrentAim), steer: false, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);

            // Run on while A still unwinds: C starts, B waits for A, and Stop can reach C.
            await chat.RunQueueStepAsync(Assert.IsType<AgentQueueRunOn>(chat.QueueRunOn).Binding, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => connector.Requests.Count == 2, ct);
            Assert.True(chat.CanStop);
            chat.StopFromComposer();
            releaseC.SetResult();
            releaseA.SetResult();
            await sendingA.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);

            Assert.Equal(2, connector.Requests.Count);
            Assert.NotNull(chat.QueueRunOn);
            var turns = project.AgentThread!.Turns;
            Assert.Equal(AgentTurnState.Queued, turns.Single(turn => turn.Request.Text == "Then trim Clip 1").State);
            Assert.Equal(AgentTurnState.Stopped, turns.Single(turn => turn.Request.Text == "Polish Clip 2").State);
        }
        finally { releaseA.TrySetResult(); releaseC.TrySetResult(); }
    }

    [Fact]
    public async Task ASettingsChangeBeforeAllowRefusesTheOldAgentsAllow()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var keyed = new ScriptedConnector([JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")], ConnectorId.Anthropic);
        var seat = new ScriptedConnector([JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")], ConnectorId.Codex);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        var choice = new Choice(keyed, "Anthropic");
        choice.Wire(chat, () => project);
        await chat.SendAsync("First attempt", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var approval = Assert.IsType<AgentChatApproval>(chat.Approval);

        // The default changes in Settings before Allow: the banner's Allow is refused and the queue waits for the new agent.
        choice.Current = seat;
        choice.Name = "Codex";
        await chat.RespondAsync(approval, true, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(AgentChatSession.AgentChangedReason, chat.Notice?.Text);
        Assert.Empty(keyed.Requests);
        Assert.Null(chat.Approval);
        var runOn = Assert.IsType<AgentQueueRunOn>(chat.QueueRunOn);
        Assert.Equal("Run on Codex", runOn.Action);
        await chat.ResumeQueuedAsync(runOn.Binding, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Empty(keyed.Requests);
        Assert.Single(seat.Requests);
    }

    [Fact]
    public void APricedActionIsDisabledWhenTheChatHasNowhereDurableForItsReceipt()
    {
        var project = FiveQuestions();
        AgentTurn Queued(int index) => Turn() with { Id = $"q{index}", State = AgentTurnState.Queued, Request = new($"Tighten clip {index}", [], null) };
        var Chat = (int queued) => project with
        {
            AgentThread = new($"agent-{project.Id}", AgentMode.Propose, Enumerable.Range(0, queued).Select(Queued).ToArray()),
        };
        var full = Chat(AgentThreadWire.MaxTurns);
        // Every row is a queued request and there's no room for a kept receipt row: a priced action waits, before any charge.
        Assert.Equal(AgentChatSession.ChatFullReason, new AgentChatViewModel(() => full, (next, _) => { full = next; return true; }).ReceiptRoomReason);
        var roomy = Chat(AgentThreadWire.MaxTurns - 1);
        Assert.Null(new AgentChatViewModel(() => roomy, (next, _) => { roomy = next; return true; }).ReceiptRoomReason);
    }

    /// <summary>r16: a question ends its turn (#114), so an open question holds no agent: the provider can change at
    /// once.</summary>
    [Fact]
    public async Task AnOpenQuestionLeavesTheAgentFreeToChange()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""");
        var connector = new ScriptedConnector([asking]);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        chat.AttachSession(new(project, FixtureLoader.SharedRoot, connector, "fixture"));
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Single(chat.OpenQuestions);
        Assert.Null(chat.OptionReason);
        Assert.Null(chat.ProviderReason);
        Assert.Null(chat.AgentChangeReason);
    }

    [Fact]
    public async Task AHeldQueueLeavesThePickerFreeAndAStaleRunOnIsRefused()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var keyed = new ScriptedConnector(Array.Empty<JsonNode?>(), ConnectorId.Anthropic);
        var seat = new ScriptedConnector([JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")], ConnectorId.Codex);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        var choice = new Choice(keyed, "Anthropic");
        choice.Wire(chat, () => project);
        await chat.SendAsync("First attempt", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var approval = Assert.IsType<AgentChatApproval>(chat.Approval);
        await chat.RespondAsync(approval, false, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);

        // Held work isn't busy (#112): the picker stays free.
        Assert.Null(chat.AgentChangeReason);
        Assert.Null(chat.ProviderReason);
        var stale = Assert.IsType<AgentQueueRunOn>(chat.QueueRunOn);
        choice.Current = seat;
        choice.Name = "Codex";
        Assert.Equal("Run on Codex", chat.QueueRunOn?.Action);

        // A Run on that still names the old agent is refused, says why, and sends nothing.
        await chat.ResumeQueuedAsync(stale.Binding, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(AgentChatSession.AgentChangedReason, chat.Notice?.Text);
        Assert.True(chat.NeedsResumeQueued);

        // The header's own Run on runs the saved queue on the agent it names, checked there first.
        await chat.ResumeQueuedAsync(chat.QueueRunOn?.Binding, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Empty(keyed.Requests);
        Assert.Single(seat.Requests);
        Assert.Null(chat.QueueRunOn);
    }

    [Fact]
    public async Task AModeChosenBeforeTheThreadExistsIsTheNewThreadsMode()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions() with { AgentThread = null };
        var connector = new ScriptedConnector([JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")]);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        new Choice(connector, "Claude Code").Wire(chat, () => project);
        Assert.True(chat.SetMode(AgentMode.Claude));
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(AgentMode.Claude, project.AgentThread?.Mode);
    }

    [Fact]
    public async Task AStopWithTwoSteersAndADraftQuotesBothInOrderAndLeavesTheDraft()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, token) =>
        {
            await release.Task.WaitAsync(token);
            return new RawCompletion(null, JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}"""), model, new StopKind.Complete(), null, null);
        });
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        new Choice(connector, "Claude Code").Wire(chat, () => project);
        var running = chat.SendAsync("Tighten the open clip", ct);
        var deadline = DateTime.UtcNow.AddSeconds(30);
        while (connector.Requests.Count == 0 && DateTime.UtcNow < deadline) await Task.Delay(2, ct);
        Assert.Single(connector.Requests);
        await chat.SendAsync(new AgentRequest("Keep the music low", [], null), steer: true, ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.SendAsync(new AgentRequest("And trim the pause", [], null), steer: true, ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.Draft = "A new idea";

        // One Stop (#112): each steer is its own quote entry, in the order they were sent, and the draft being typed stays.
        chat.StopFromComposer();
        release.TrySetResult();
        await running.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Equal("A new idea", chat.Draft);
        Assert.Equal(["Keep the music low", "And trim the pause"], QuoteTexts(chat));
        Assert.All(chat.QuoteRows, row => Assert.Equal(AgentChatSession.StoppedBeforeSentReason, row.Entry.Reason));
        // Steers sent with no aim keep the steered turn's, so Edit sends each to the clip it was meant for.
        var steered = Assert.IsType<AgentAim>(project.AgentThread!.Turns[^1].Request.Aim);
        Assert.All(chat.QuoteRows, row => Assert.Equal(steered, row.Entry.Request.Aim));
        // The draft blocks Edit, which stays visible with its reason.
        Assert.All(chat.QuoteRows, row => Assert.Equal(AgentChatViewModel.EditBlockedReason, row.EditReason));
        Assert.Single(connector.Requests);
    }

    /// <summary>r16 (decisions 1 and 2): a question ends its turn, so a steer sent while it ran is quoted as soon as the
    /// question arrives. Stop during the answer's check then holds the answer behind Run on with its question: its card says
    /// so, and Run on sends it carrying "You asked:".</summary>
    [Fact]
    public async Task AStopDuringAnAnswersCheckHoldsTheAnswerWithItsQuestionAfterTheQuotedSteer()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var reply = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var check = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checks = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, token) =>
        {
            await reply.Task.WaitAsync(token);
            return new RawCompletion(null, JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}"""), model, new StopKind.Complete(), null, null);
        })
        {
            StatusProbe = async (n, token) =>
            {
                Interlocked.Increment(ref checks);
                if (n > 1) await check.Task.WaitAsync(token);
                return new ConnectorStatus.Ready();
            },
        };
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        new Choice(connector, "Claude Code").Wire(chat, () => project);
        try
        {
            var running = chat.SendAsync("Tighten the open clip", ct);
            await WaitUntilAsync(() => connector.Requests.Count == 1, ct);
            var captions = new AgentContext(AgentContextKind.Panel, Panel: "captions");
            await chat.SendAsync(new AgentRequest("Keep the music low", [captions], null), steer: true, ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            reply.TrySetResult();
            await running.WaitAsync(TimeSpan.FromSeconds(10), ct);
            await WaitUntilAsync(() => chat.OpenQuestions.Count == 1, ct);
            Assert.Equal(["Keep the music low"], QuoteTexts(chat));
            Assert.Equal(AgentChatSession.AskedFirstReason, chat.QuoteRows[0].Entry.Reason);
            Assert.Equal([captions], chat.QuoteRows[0].Entry.Request.Context);
            var card = chat.OpenQuestions[0].Turn;
            var answering = chat.AnswerQuestionAsync(card, "Crisp", ct);
            await WaitUntilAsync(() => Volatile.Read(ref checks) >= 2, ct);

            chat.StopFromComposer();
            check.TrySetResult();
            await answering.WaitAsync(TimeSpan.FromSeconds(10), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
            Assert.Equal(["Keep the music low"], QuoteTexts(chat));
            Assert.Contains(chat.QueuedBubbles, bubble => bubble.Text == "Crisp");
            Assert.Equal(AgentChatViewModel.AnswerHeldReason, chat.QuestionReason(card));
            Assert.Empty(chat.AnswerableQuestions);
            Assert.Equal("", chat.Draft);
            Assert.Single(connector.Requests);

            await chat.ResumeQueuedAsync(chat.QueueRunOn?.Binding, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
            Assert.Equal(2, connector.Requests.Count);
            Assert.Contains("You asked: \u201CPick a tone\u201D My answer: Crisp", connector.Requests[1].Instruction, StringComparison.Ordinal);
            Assert.DoesNotContain(chat.OpenQuestions, open => open.Turn == card);
        }
        finally { reply.TrySetResult(); check.TrySetResult(); }
    }

    /// <summary>r16 (decisions 1 and 2): an answer is an ordinary request, so each suggested answer whose check fails is its
    /// own quote entry, announced once; the question stays open, and a later answer still carries it.</summary>
    [Fact]
    public async Task SuggestedAnswersWhoseCheckFailsAreEachQuotedAndTheQuestionStaysOpen()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var connector = new ScriptedConnector([
            JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}"""),
            JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}"""),
        ])
        {
            // The two suggested answers' checks find the agent down; the third answer's passes.
            StatusProbe = (n, _) => Task.FromResult<ConnectorStatus>(n is 2 or 3 ? new ConnectorStatus.Unavailable("Claude Code isn't running.") : new ConnectorStatus.Ready()),
        };
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        new Choice(connector, "Claude Code").Wire(chat, () => project);
        var announced = new List<AgentChatAnnouncement>();
        chat.Announced += (_, item) => announced.Add(item);
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var card = Assert.Single(chat.OpenQuestions).Turn;

        foreach (var answer in new[] { "Crisp", "Warm" })
        {
            // The chat takes each answer; its check then fails, so the answer is quoted.
            await chat.AnswerQuestionAsync(card, answer, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            // The failed check disabled Send (#112); a probe that finds the agent ready brings the card back.
            chat.ConnectorReady();
        }
        var entries = chat.QuoteRows.Select(row => row.Entry).ToArray();
        Assert.Equal(["Crisp", "Warm"], entries.Select(entry => entry.Request.Text));
        Assert.All(entries, entry => Assert.Equal(AgentChatSession.CheckFailedReason, entry.Reason));
        // #114 D5: each entry speaks once on the quote's own queued activity.
        foreach (var entry in entries)
            Assert.Single(announced, item => item.Text == AgentChatViewModel.QuoteAnnouncement(entry) && item.Queue && item.Activity == AgentChatViewModel.UnsentActivity);
        Assert.Equal("", chat.Draft);
        Assert.Equal([card], chat.OpenQuestions.Select(open => open.Turn));

        // Answering from the card doesn't touch the entries, and the answer carries the question.
        await chat.AnswerQuestionAsync(card, "Crisp", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Empty(chat.OpenQuestions);
        Assert.Equal(entries, chat.QuoteRows.Select(row => row.Entry));
        Assert.Contains("You asked: \u201CPick a tone\u201D My answer: Crisp", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.True(chat.EditQuoted(entries[1].Key));
        Assert.Equal("Warm", chat.Draft);
        Assert.Equal(2, connector.Requests.Count);
    }

    public enum QuoteExit { Stop, LeaseRefused, LeaseRefusedOverADraft, Unavailable, FaultAfterStop, EditThenSend, EditRefusedAgain, Dismiss, KeepUnrelated }

    /// <summary>The quote's invariant (#112), walked through every exit: a request the chat refused at once goes back into a
    /// composer that takes it, otherwise every unsent request has exactly one entry, in acceptance order, never beside a saved
    /// row, announced once naming its reason, and it leaves only through its own Edit or Dismiss.</summary>
    [Theory]
    [InlineData(QuoteExit.Stop)]
    [InlineData(QuoteExit.LeaseRefused)]
    [InlineData(QuoteExit.LeaseRefusedOverADraft)]
    [InlineData(QuoteExit.Unavailable)]
    [InlineData(QuoteExit.FaultAfterStop)]
    [InlineData(QuoteExit.EditThenSend)]
    [InlineData(QuoteExit.EditRefusedAgain)]
    [InlineData(QuoteExit.Dismiss)]
    [InlineData(QuoteExit.KeepUnrelated)]
    public async Task TheQuoteKeepsOneEntryPerUnsentRequestThroughEveryExit(QuoteExit exit)
    {
        var ct = TestContext.Current.CancellationToken;
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, token) =>
        {
            if (Interlocked.Increment(ref calls) == 1) await release.Task.WaitAsync(token);
            return Completion(model);
        })
        {
            StatusProbe = async (n, _) =>
            {
                if (exit == QuoteExit.FaultAfterStop)
                {
                    await checking.Task;
                    throw new InvalidOperationException("The model list had a malformed id.");
                }
                return exit == QuoteExit.Unavailable && n == 2 ? new ConnectorStatus.Unavailable("Down for a moment.") : new ConnectorStatus.Ready();
            },
        };
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject, saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        var spoken = new List<string>();
        chat.Announced += (_, message) => spoken.Add(message.Text);
        var captions = new AgentContext(AgentContextKind.Panel, Panel: "captions");
        var stopped = AgentChatSession.StoppedBeforeSentReason;
        var clip1 = AgentAim.Clip("fq-clip-1");
        IDisposable? otherJob = null;
        try
        {
            chat.SetAim(clip1);
            switch (exit)
            {
                case QuoteExit.LeaseRefused:
                case QuoteExit.LeaseRefusedOverADraft:
                {
                    // Another AI job holds the project: the send is refused at once, before the chat accepted it.
                    otherJob = editor.LlmRuns.TryAcquire();
                    chat.Attach(captions);
                    chat.Draft = "Tighten Clip 1";
                    var refused = Assert.IsType<AgentRequest>(chat.TakeDraft());
                    if (exit == QuoteExit.LeaseRefusedOverADraft) chat.Draft = "Another idea";
                    Assert.False(chat.TryBeginSend(refused));
                    Assert.Equal(AgentChatViewModel.LeaseBusyReason, chat.Notice?.Text);
                    if (exit == QuoteExit.LeaseRefused)
                    {
                        // The empty composer takes it back whole; the reason is on the line and said.
                        Assert.Equal("Tighten Clip 1", chat.Draft);
                        Assert.Equal([captions], chat.Attachments);
                        Assert.Empty(chat.QuoteRows);
                        Assert.Equal(AgentChatViewModel.LeaseBusyReason, spoken[^1]);
                    }
                    else
                    {
                        // The composer holds another draft: the request is quoted instead, never mixed in.
                        Assert.Equal("Another idea", chat.Draft);
                        Assert.Empty(chat.Attachments);
                        var entry = Assert.Single(chat.QuoteRows).Entry;
                        Assert.Equal([captions], entry.Request.Context);
                        Assert.Equal(AgentChatViewModel.QuoteAnnouncement(entry), spoken[^1]);
                    }
                    return;
                }
                case QuoteExit.Unavailable:
                {
                    // A follower's own check finds the agent down after the chat accepted it: quoted once, composer untouched.
                    var running = chat.SendAsync(new AgentRequest("Tighten Clip 1", [], chat.CurrentAim), ct: ct);
                    await WaitUntilAsync(() => connector.Requests.Count == 1, ct);
                    await chat.SendAsync(new AgentRequest("Then trim Clip 1", [], chat.CurrentAim), ct: ct);
                    release.TrySetResult();
                    await running.WaitAsync(TimeSpan.FromSeconds(10), ct);
                    await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
                    var entry = Assert.Single(chat.QuoteRows).Entry;
                    Assert.Equal(("Then trim Clip 1", AgentChatSession.CheckFailedReason), (entry.Request.Text, entry.Reason));
                    Assert.Equal("", chat.Draft);
                    break;
                }
                case QuoteExit.FaultAfterStop:
                {
                    // Stop lands during a fresh request's check, which then faults: it is held behind Run on, so nothing is
                    // quoted or lost.
                    var sending = chat.SendAsync(new AgentRequest("Tighten Clip 1", [], chat.CurrentAim), ct: ct);
                    await WaitUntilAsync(() => connector.StatusCalls >= 1, ct);
                    chat.StopFromComposer();
                    checking.TrySetResult();
                    await sending.WaitAsync(TimeSpan.FromSeconds(10), ct);
                    await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
                    Assert.Empty(chat.QuoteRows);
                    Assert.Equal(["Tighten Clip 1"], chat.QueuedBubbles.Select(bubble => bubble.Text));
                    Assert.Empty(connector.Requests);
                    return;
                }
                default:
                {
                    var running = chat.SendAsync(new AgentRequest("Tighten Clip 1", [], chat.CurrentAim), ct: ct);
                    await WaitUntilAsync(() => connector.Requests.Count == 1, ct);
                    await chat.SendAsync(new AgentRequest("Keep the music low", [captions], chat.CurrentAim), steer: true, ct: ct);
                    await chat.SendAsync(new AgentRequest("And trim the pause", [], chat.CurrentAim), steer: true, ct: ct);
                    chat.SetAim(null);
                    chat.StopFromComposer();
                    release.TrySetResult();
                    await running.WaitAsync(TimeSpan.FromSeconds(10), ct);
                    await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
                    // Both steers are quoted in the order they were sent, each with its own aim; nothing comes back into the
                    // composer by itself.
                    Assert.Equal(["Keep the music low", "And trim the pause"], QuoteTexts(chat));
                    Assert.All(chat.QuoteRows, row => Assert.Equal((stopped, clip1), (row.Entry.Reason, row.Entry.Request.Aim)));
                    Assert.Equal([captions], chat.QuoteRows[0].Entry.Request.Context);
                    Assert.Equal("", chat.Draft);
                    break;
                }
            }

            var first = chat.QuoteRows[0].Entry;
            switch (exit)
            {
                case QuoteExit.EditThenSend:
                {
                    Assert.True(chat.EditQuoted(first.Key));
                    Assert.Equal(("Keep the music low", clip1), (chat.Draft, chat.Aim));
                    Assert.Equal([captions], chat.Attachments);
                    // The move is said; focus follows it into the composer (TW3).
                    Assert.Equal(AgentChatViewModel.EditedAnnouncement("Keep the music low"), spoken[^1]);
                    // The composer holds a draft now: the other entry's Edit is disabled, with its reason.
                    Assert.Equal(AgentChatViewModel.EditBlockedReason, Assert.Single(chat.QuoteRows).EditReason);
                    var resend = Assert.IsType<AgentRequest>(chat.TakeDraft());
                    Assert.True(chat.TryBeginSend(resend));
                    try { await chat.SendAsync(resend, ct: ct).WaitAsync(TimeSpan.FromSeconds(10), ct); }
                    finally { chat.EndChatLeaseUse(); }
                    await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
                    // Sent: the other entry stays with its Edit enabled again, and nothing refills the composer.
                    Assert.Equal("", chat.Draft);
                    Assert.Equal(["And trim the pause"], QuoteTexts(chat));
                    Assert.Null(chat.QuoteRows[0].EditReason);
                    Assert.Equal(2, connector.Requests.Count);
                    break;
                }
                case QuoteExit.EditRefusedAgain:
                {
                    otherJob = editor.LlmRuns.TryAcquire();
                    Assert.True(chat.EditQuoted(first.Key));
                    for (var attempt = 0; attempt < 2; attempt++)
                    {
                        // Refused at once into the composer that gave it: back whole, the reason on the line, said each time.
                        var resend = Assert.IsType<AgentRequest>(chat.TakeDraft());
                        Assert.False(chat.TryBeginSend(resend));
                        Assert.Equal("Keep the music low", chat.Draft);
                        Assert.Equal([captions], chat.Attachments);
                        Assert.Equal(AgentChatViewModel.LeaseBusyReason, chat.Notice?.Text);
                    }
                    Assert.Equal(2, spoken.Count(line => line == AgentChatViewModel.LeaseBusyReason));
                    Assert.Equal(["And trim the pause"], QuoteTexts(chat));
                    break;
                }
                case QuoteExit.Dismiss:
                    Assert.True(chat.DismissQuoted(first.Key));
                    Assert.Equal(["And trim the pause"], QuoteTexts(chat));
                    Assert.Equal("", chat.Draft);
                    // The dismissal is said, and focus goes to the next entry's Edit; after the last one, to the composer (TW3).
                    Assert.Equal(AgentChatViewModel.DismissedAnnouncement("Keep the music low"), spoken[^1]);
                    Assert.Equal(chat.QuoteRows[0].Entry.Key, chat.QuoteFocusKey);
                    Assert.True(chat.DismissQuoted(chat.QuoteRows[0].Entry.Key));
                    Assert.Null(chat.QuoteFocusKey);
                    Assert.Equal(AgentChatViewModel.DismissedAnnouncement("And trim the pause"), spoken[^1]);
                    break;
                case QuoteExit.KeepUnrelated:
                    // Keep or Discard elsewhere sets only the transient line: the quote stays.
                    chat.KeepAll();
                    Assert.Equal(["Keep the music low", "And trim the pause"], QuoteTexts(chat));
                    break;
            }
            // Each entry was announced once, naming its reason, and none has a saved row beside it.
            foreach (var row in chat.QuoteRows)
                Assert.Single(spoken, line => line.Contains(AgentChatViewModel.QuoteAnnouncement(row.Entry), StringComparison.Ordinal));
            var quoted = QuoteTexts(chat);
            Assert.DoesNotContain(editor.Project.AgentThread?.Turns ?? [], turn => turn.State == AgentTurnState.Queued && quoted.Contains(turn.Request.Text));
        }
        finally { release.TrySetResult(); checking.TrySetResult(); otherJob?.Dispose(); }
    }

    /// <summary>r16 (decision 1): an answer sent while the thread needs approval waits as an ordinary queued row with its
    /// question; its card says a message for the clip is waiting, and after Allow it goes out carrying "You asked:".</summary>
    [Fact]
    public Task AnAnswerSentWhileApprovalIsNeededWaitsWithItsQuestion() => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        static RawCompletion Completion(string json, string model) => new(null, JsonNode.Parse(json), model, new StopKind.Complete(), null, null);
        const string done = """{"say":"Ready","calls":[],"done":true}""";
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""", model)),
            async (_, model, _) => { await release.Task; return Completion(done, model); },
            (_, model, _) => Task.FromResult(Completion(done, model)),
            (_, model, _) => Task.FromResult(Completion(done, model)),
        });
        var project = FiveQuestions();
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        chat.AttachSession(new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture"));
        Task? running = null;
        try
        {
            chat.SetAim(AgentAim.Clip("fq-clip-1"));
            await chat.SendAsync("Tighten Clip 1", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            var question = Assert.Single(chat.OpenQuestions);
            chat.SetAim(AgentAim.Clip("fq-clip-3"));
            running = chat.SendAsync("Trim Clip 3", ct);
            await WaitUntilAsync(() => connector.Requests.Count == 2, ct);
            // The CLI now bills to a key: another clip's request asks for approval while Clip 3 still runs.
            connector.AuthMethod = "api_key";
            chat.SetAim(AgentAim.Clip("fq-clip-2"));
            _ = chat.SendAsync("Trim Clip 2", ct);
            await WaitUntilAsync(() => chat.Approval is not null, ct);

            // The creator points at a moment on Clip 1 and sends from the composer: the only open question on Clip 1 takes it.
            chat.SetAim(AgentAim.Moment("fq-clip-1", 1));
            chat.Draft = "Crisp";
            await chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Empty(chat.QuoteRows);
            Assert.Equal("", chat.Draft);
            Assert.Contains(chat.QueuedBubbles, bubble => bubble.Text == "Crisp");
            Assert.Equal("A message for this clip is waiting to go out.", chat.QuestionReason(question.Turn));

            release.TrySetResult();
            await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
            connector.AuthMethod = "plan";
            await chat.RespondAsync(Assert.IsType<AgentChatApproval>(chat.Approval), allow: true, ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Contains(connector.Requests, request => request.Instruction.Contains("You asked: \u201CPick a tone\u201D My answer: Crisp", StringComparison.Ordinal));
            Assert.Empty(chat.OpenQuestions);
        }
        finally
        {
            release.TrySetResult();
            if (chat.Approval is { } approval) await chat.RespondAsync(approval, allow: false, ct);
            if (running is not null) await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
        }
    });

    [Fact]
    public async Task AnAnswerSentFromTheComposerWhoseCheckFailsIsQuotedWithItsAttachment()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var connector = new ScriptedConnector([JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")])
        {
            // The send's check passes; every answer's check finds the agent down.
            StatusProbe = (n, _) => Task.FromResult<ConnectorStatus>(n > 1 ? new ConnectorStatus.Unavailable("Down for a moment.") : new ConnectorStatus.Ready()),
        };
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        chat.AttachSession(new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture"));
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var card = Assert.Single(chat.OpenQuestions).Turn;
        var captions = new AgentContext(AgentContextKind.Panel, Panel: "captions");
        chat.Attach(captions);
        chat.Draft = "Crisp, and keep it short";
        await chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);

        // The send became the open question's answer and its check failed after the chat took it (#112): it is quoted,
        // attachment and all, the composer stays empty, and the question stays open (r16: an answer is an ordinary request).
        var entry = Assert.Single(chat.QuoteRows).Entry;
        Assert.Equal([card], chat.OpenQuestions.Select(open => open.Turn));
        Assert.Equal("Crisp, and keep it short", entry.Request.Text);
        Assert.Equal([captions], entry.Request.Context);
        Assert.Equal("", chat.Draft);

        // Edit brings the answer back as it was. Once a probe finds the agent ready (#112: the failed check disabled Send), it
        // is sent again while the agent is still down at its own check, and quoted again, never twice.
        Assert.True(chat.EditQuoted(entry.Key));
        Assert.Equal("Crisp, and keep it short", chat.Draft);
        Assert.Equal([captions], chat.Attachments);
        chat.ConnectorReady();
        await chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(["Crisp, and keep it short"], QuoteTexts(chat));
        Assert.Equal("", chat.Draft);
        Assert.Single(connector.Requests);
    }

    [Fact]
    public Task EditIgnoresTheAimChipAndBringsBackEachSteersOwnClipAndAttachment() => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, token) =>
        {
            if (Interlocked.Increment(ref calls) <= 2) await release.Task.WaitAsync(token);
            return Completion(model);
        });
        var project = FiveQuestions();
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        chat.AttachSession(new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture"));
        var clip1 = AgentAim.Clip("fq-clip-1");
        var clip2 = AgentAim.Clip("fq-clip-2");
        var captions = new AgentContext(AgentContextKind.Panel, Panel: "captions");
        try
        {
            var first = chat.SendAsync(new AgentRequest("Tighten Clip 1", [], clip1), ct: ct);
            var second = chat.SendAsync(new AgentRequest("Tighten Clip 2", [], clip2), ct: ct);
            await WaitUntilAsync(() => connector.Requests.Count == 2, ct);
            await chat.SendAsync(new AgentRequest("Keep the music low", [], clip1), steer: true, ct: ct);
            await chat.SendAsync(new AgentRequest("And trim the pause", [captions], clip2), steer: true, ct: ct);
            chat.StopFromComposer();
            release.TrySetResult();
            await Task.WhenAll(first, second).WaitAsync(TimeSpan.FromSeconds(10), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
            Assert.Equal(["Keep the music low", "And trim the pause"], QuoteTexts(chat));

            // Edit and send the Clip 1 steer (#112).
            Assert.True(chat.EditQuoted(chat.QuoteRows[0].Entry.Key));
            Assert.Equal(clip1, chat.Aim);
            await chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);

            // The composer holds only an aim chip, Clip 1's: the Clip 2 steer's Edit is enabled and brings back its own aim
            // and attachment.
            chat.SetAim(clip1);
            var row = Assert.Single(chat.QuoteRows);
            Assert.Null(row.EditReason);
            Assert.True(chat.EditQuoted(row.Entry.Key));
            Assert.Equal(("And trim the pause", clip2), (chat.Draft, chat.Aim));
            Assert.Equal([captions], chat.Attachments);
            Assert.Equal(3, connector.Requests.Count);
        }
        finally { release.TrySetResult(); }
    });

    [Fact]
    public async Task EachUnsentRequestIsAnnouncedOnceNamingItsReasonEvenWithTheSameText()
    {
        var ct = TestContext.Current.CancellationToken;
        var first = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var second = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, token) =>
        {
            var call = Interlocked.Increment(ref calls);
            await (call == 1 ? first : second).Task.WaitAsync(token);
            return Completion(model);
        });
        var project = FiveQuestions();
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        chat.AttachSession(new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture"));
        var spoken = new List<string>();
        chat.Announced += (_, message) => spoken.Add(message.Text);
        try
        {
            var running = chat.SendAsync(new AgentRequest("Tighten the open clip", [], chat.CurrentAim), ct: ct);
            await WaitUntilAsync(() => connector.Requests.Count == 1, ct);
            await chat.SendAsync(new AgentRequest("Keep the music low", [], chat.CurrentAim), steer: true, ct: ct);
            chat.StopFromComposer();
            first.TrySetResult();
            await running.WaitAsync(TimeSpan.FromSeconds(10), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
            var told = AgentChatViewModel.QuoteAnnouncement(Assert.Single(chat.QuoteRows).Entry);
            Assert.Single(spoken, line => line == told);

            // Edited and sent, it runs; the same text steered and stopped again is a new request (#112): it is told again,
            // naming its reason, with no comparison of texts.
            Assert.True(chat.EditQuoted(chat.QuoteRows[0].Entry.Key));
            var resent = chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct);
            await WaitUntilAsync(() => connector.Requests.Count == 2, ct);
            Assert.Empty(chat.QuoteRows);
            await chat.SendAsync(new AgentRequest("Keep the music low", [], chat.CurrentAim), steer: true, ct: ct);
            chat.StopFromComposer();
            second.TrySetResult();
            await resent.WaitAsync(TimeSpan.FromSeconds(10), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
            Assert.Equal(["Keep the music low"], QuoteTexts(chat));
            Assert.Equal(2, spoken.Count(line => line == told));
            Assert.Contains(AgentChatSession.StoppedBeforeSentReason, told, StringComparison.Ordinal);
            Assert.Equal("", chat.Draft);
        }
        finally { first.TrySetResult(); second.TrySetResult(); }
    }

    [Fact]
    public async Task ACliSwitchedToAKeyShowsKeyBillingFromTheNextCheck()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""");
        var cli = new ScriptedConnector([done, done?.DeepClone()]);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; })
        {
            Provider = new AgentChatAgent(ConnectorId.ClaudeCode, "Claude Code", "on your plan"),
        };
        new Choice(cli, "Claude Code", "on your plan").Wire(chat, () => project);
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal("on your plan", chat.ShownAgent?.Billing);

        // The CLI is now signed in with an API key, which the app's own probe hasn't seen: the next check finds it (#112).
        cli.AuthMethod = "api_key";
        await chat.SendAsync("Trim the pause", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.IsType<AgentChatApproval>(chat.Approval);
        Assert.Equal("billed to your key", chat.ShownAgent?.Billing);
        Assert.Single(cli.Requests);
    }

    [Fact]
    public async Task ACliWhoseSignInCantBeToldShowsBillingUnknownUntilTheProbeChanges()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""");
        var cli = new ScriptedConnector([done, done?.DeepClone()]);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; })
        {
            Provider = new AgentChatAgent(ConnectorId.ClaudeCode, "Claude Code", "on your plan"),
        };
        var choice = new Choice(cli, "Claude Code", "on your plan");
        choice.Wire(chat, () => project);
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal("on your plan", chat.ShownAgent?.Billing);

        // Still ready, but its sign-in no longer says how it bills: the check never leaves the plan label up (#112).
        cli.AuthMethod = null;
        await chat.SendAsync("Trim the pause", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal("billing unknown", chat.ShownAgent?.Billing);
        Assert.Single(cli.Requests);

        // Idle, the newer of the app's completed probe and the chat's check wins (#112): a key probe, then a plan probe,
        // shows the plan, never the older check's "billing unknown".
        void Probe(string billing, bool usesKey)
        {
            choice.Billing = billing;
            chat.Provider = new AgentChatAgent(ConnectorId.ClaudeCode, "Claude Code", billing, UsesApiKey: usesKey);
            chat.ProbeCompleted();
        }
        Probe("billed to your key", true);
        Assert.Equal("billed to your key", chat.ShownAgent?.Billing);
        Probe("on your plan", false);
        Assert.Equal("on your plan", chat.ShownAgent?.Billing);
    }

    [Fact]
    public async Task ARowsAllowAfterSettingsMovedItsBindingGrantsNothingAndTheRowOffersTheNewOne()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var cli = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, token) =>
        {
            await release.Task.WaitAsync(token);
            return Completion(model);
        });
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; })
        {
            PrepareSkill = (_, _) => throw new InvalidOperationException("Nothing is drafted here."),
            OpenSkill = (_, _) => { },
        };
        new Choice(cli, "Claude Code").Wire(chat, () => project);
        chat.Agents = [new(ConnectorId.OpenAI, "OpenAI key", "billed to your key")];
        var baseUrl = "https://api.openai.com/v1";
        chat.ConnectorBinding = (id, model) => new(id, model, BaseUrl: baseUrl);
        var thread = project.AgentThread ?? new AgentThread($"agent-{project.Id}", AgentMode.Propose, []);
        var at = DateTimeOffset.FromUnixTimeSeconds(1_795_790_000);
        var finished = new AgentTurn("turn-openai", AgentTurnKind.Agent, at, new("Tighten on OpenAI", []), "openai", "gpt-x", "Done.", [],
            AgentTurnState.Pending, [], [], []) { CompletedAt = at };
        var running = finished with { Id = "turn-openai-running", State = AgentTurnState.Running, CompletedAt = null };
        project = project with { AgentThread = thread with { Turns = [.. thread.Turns, finished, running] } };
        chat.UpdateProject();
        AgentSkillDraftRow Row(string id) => Assert.IsType<AgentSkillDraftRow>(chat.Turns.Single(row => row.Turn.Id == id).SkillDraft);

        var sending = chat.SendAsync("Tighten the open clip", ct);
        try
        {
            await WaitUntilAsync(() => cli.Requests.Count == 1, ct);
            // A running turn can't be drafted yet, so its row offers no Allow (#112).
            Assert.Null(Row("turn-openai-running").Allow);
            var shown = Assert.IsType<AgentChatViewModel.PricedOffer>(Row("turn-openai").Offer);

            // Settings point OpenAI elsewhere while the chat works, before the click (#112): the click grants nothing, and
            // the row now offers the binding it would really send to.
            baseUrl = "https://proxy.example/v1";
            Assert.False(chat.AllowPriced(shown, "turn-openai"));
            Assert.False(chat.KeyApproved(shown.Binding));
            var now = Assert.IsType<AgentChatViewModel.PricedOffer>(Row("turn-openai").Offer);
            Assert.NotEqual(shown.Binding.Key, now.Binding.Key);
            Assert.False(chat.KeyApproved(now.Binding));
            Assert.True(chat.AllowPriced(now, "turn-openai"));
            Assert.True(chat.KeyApproved(now.Binding));
            Assert.Null(Row("turn-openai").Offer);
        }
        finally { release.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(10), ct);

        // With the skill library gone, the draft can't follow: no Allow either.
        baseUrl = "https://elsewhere.example/v1";
        chat.Refresh();
        Assert.NotNull(Row("turn-openai").Offer);
        chat.PrepareSkill = null;
        chat.Refresh();
        Assert.Null(Row("turn-openai").Offer);
    }

    [Fact]
    public async Task ANewerCheckThatFindsTheKeyKeepsTheRowsAllow()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""");
        var cli = new ScriptedConnector([done, done, done]) { AuthMethod = "plan" };
        AgentChatViewModel? chatRef = null;
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; })
        {
            // As the page does: the quote is prepared only for a ready binding.
            PrepareSkill = (turn, token) => AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, cli, token,
                chatRef!.ReadyBinding(turn.Connector, turn.Model)),
            OpenSkill = (_, _) => { },
        };
        chatRef = chat;
        var choice = new Choice(cli, "Claude Code", "on your plan");
        choice.Wire(chat, () => project);
        AgentSkillDraftRow Row(AgentTurn turn) => Assert.IsType<AgentSkillDraftRow>(chat.Turns.Single(row => row.Turn.Id == turn.Id).SkillDraft);
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.Provider = new(ConnectorId.ClaudeCode, "Claude Code", "on your plan", UsesApiKey: false);
        chat.ProbeCompleted();
        var turn = project.AgentThread!.Turns[^1];
        cli.AuthMethod = "api_key";
        await chat.PrepareSkillAsync(turn, ct);
        Assert.NotNull(Row(turn).Offer);

        // A chat request on that same binding is checked too, finds the key and asks; Not Now (#112). The newer check agrees
        // with the prepare, so the row still offers Allow and the label says the same.
        await chat.SendAsync("Trim the pause", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var approval = Assert.IsType<AgentChatApproval>(chat.Approval);
        await chat.RespondAsync(approval, false, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.NotNull(Row(turn).Offer);
        Assert.Equal("billed to your key", chat.ShownAgent?.Billing);
        Assert.Single(cli.Requests);
    }

    [Fact]
    public async Task ANewerPlanCheckWithdrawsAStaleKeyProbesAllow()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""");
        var cli = new ScriptedConnector([done, done, done]) { AuthMethod = "plan" };
        AgentChatViewModel? chatRef = null;
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; })
        {
            // As the page does: the quote is prepared only for a ready binding.
            PrepareSkill = (turn, token) => AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, cli, token,
                chatRef!.ReadyBinding(turn.Connector, turn.Model)),
            OpenSkill = (_, _) => { },
        };
        chatRef = chat;
        var choice = new Choice(cli, "Claude Code", "on your plan");
        choice.Wire(chat, () => project);
        AgentSkillDraftRow Row(AgentTurn turn) => Assert.IsType<AgentSkillDraftRow>(chat.Turns.Single(row => row.Turn.Id == turn.Id).SkillDraft);
        // The app's probe is stale: it saw a key, but the CLI is on the plan now. The send's check finds the plan (#112), so
        // no row asks to allow a key and the label agrees.
        chat.Provider = new(ConnectorId.ClaudeCode, "Claude Code", "billed to your key", UsesApiKey: true);
        chat.ProbeCompleted();
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Null(chat.Approval);
        var turn = project.AgentThread!.Turns[^1];
        Assert.Null(Row(turn).Offer);
        Assert.Equal("on your plan", chat.ShownAgent?.Billing);
    }

    /// <summary>N3 (#112): a check of another agent never replaces what the newest check of this CLI found.</summary>
    [Fact]
    public async Task ACheckOfAnotherAgentKeepsThisCLIsCheck()
    {
        var cli = new ScriptedConnector([JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")]) { AuthMethod = "plan" };
        var keyed = new ScriptedConnector([JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")], ConnectorId.OpenAI, authMethod: "api_key");
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""");
        AgentChatViewModel? chatRef = null;
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; })
        {
            PrepareSkill = (turn, token) => AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, cli, token,
                chatRef!.ReadyBinding(turn.Connector, turn.Model)),
            OpenSkill = (_, _) => { },
        };
        chatRef = chat;
        var choice = new Choice(cli, "Claude Code", "on your plan");
        choice.Wire(chat, () => project);
        AgentSkillDraftRow Row(AgentTurn turn) => Assert.IsType<AgentSkillDraftRow>(chat.Turns.Single(row => row.Turn.Id == turn.Id).SkillDraft);
        // The app's probe is stale (a key); the send's check finds the plan, so the finished turn's row asks nothing.
        chat.Provider = new(ConnectorId.ClaudeCode, "Claude Code", "billed to your key", UsesApiKey: true);
        chat.ProbeCompleted();
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var turn = project.AgentThread!.Turns[^1];
        Assert.Null(Row(turn).Offer);

        // Another agent is checked next; Not Now. Claude Code's row still reads its own newest check.
        choice.Current = keyed;
        choice.Name = "OpenAI";
        await chat.SendAsync("Trim the pause", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var approval = Assert.IsType<AgentChatApproval>(chat.Approval);
        await chat.RespondAsync(approval, false, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Null(Row(turn).Offer);
        Assert.Empty(keyed.Requests);
        _ = done;
    }

    /// <summary>N4 and N6 (#112), r17 (LOST1121): while a running turn pins the agent (a question no longer does, #114), a new
    /// probe of the same CLI path that finds a key is one answer for the label, the agent menu's selected entry and the
    /// row.</summary>
    [Fact]
    public async Task ANewProbeWhileARunPinsTheAgentIsOneAnswerForLabelMenuAndRow()
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var cli = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(done, model)),
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(done, model);
            },
        }) { AuthMethod = "plan" };
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        AgentChatViewModel? chatRef = null;
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; })
        {
            PrepareSkill = (turn, token) => AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, cli, token,
                chatRef!.ReadyBinding(turn.Connector, turn.Model)),
            OpenSkill = (_, _) => { },
        };
        chatRef = chat;
        var choice = new Choice(cli, "Claude Code", "on your plan");
        choice.Wire(chat, () => project);
        AgentSkillDraftRow Row(AgentTurn turn) => Assert.IsType<AgentSkillDraftRow>(chat.Turns.Single(row => row.Turn.Id == turn.Id).SkillDraft);
        chat.Provider = new(ConnectorId.ClaudeCode, "Claude Code", "on your plan", UsesApiKey: false);
        chat.ProbeCompleted();
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var turn = project.AgentThread!.Turns[^1];
        var running = chat.SendAsync("Trim the pause", ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.True(chat.Session!.IsRunning);
            Assert.Equal("on your plan", chat.ShownAgent?.Billing);
            Assert.Null(Row(turn).Offer);

            // A new probe of that same path finds a key: the label, the menu's selected entry and the row say the same.
            cli.AuthMethod = "api_key";
            chat.Provider = new(ConnectorId.ClaudeCode, "Claude Code", "billed to your key", UsesApiKey: true);
            chat.ProbeCompleted();
            Assert.Equal("billed to your key", chat.ShownAgent?.Billing);
            Assert.Equal("billed to your key", chat.AgentMenuBilling(new(ConnectorId.ClaudeCode, "Claude Code", "on your plan", UsesApiKey: false)));
            Assert.NotNull(Row(turn).Offer);
        }
        finally { release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
    }

    [Fact]
    public async Task ARefusedAllowsReasonShowsOnlyOnTheClickedRowAndClears()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""");
        var cli = new ScriptedConnector([done, done, done]) { AuthMethod = "plan" };
        AgentChatViewModel? chatRef = null;
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; })
        {
            // As the page does: the quote is prepared only for a ready binding.
            PrepareSkill = (turn, token) => AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, cli, token,
                chatRef!.ReadyBinding(turn.Connector, turn.Model)),
            OpenSkill = (_, _) => { },
        };
        chatRef = chat;
        var choice = new Choice(cli, "Claude Code", "on your plan");
        choice.Wire(chat, () => project);
        AgentSkillDraftRow Row(AgentTurn turn) => Assert.IsType<AgentSkillDraftRow>(chat.Turns.Single(row => row.Turn.Id == turn.Id).SkillDraft);
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.SendAsync("Trim the pause", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var finished = project.AgentThread!.Turns.Where(AgentSkillDraft.CanDraft).ToArray();
        var (first, second) = (finished[^2], finished[^1]);

        // The CLI now bills to a key: the next send holds the thread. The picker's model changes while the banner holds, so
        // both earlier rows offer Allow for the held binding (#112).
        cli.AuthMethod = "api_key";
        await chat.SendAsync("Cut the intro", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.IsType<AgentChatApproval>(chat.Approval);
        choice.Model = "model-y";
        chat.Refresh();
        var offer = Assert.IsType<AgentChatViewModel.PricedOffer>(Row(first).Offer);
        Assert.Equal(offer.Binding.Key, Row(second).Offer?.Binding.Key);

        // The first row's Allow ends the hold as Not Now does: only that row says why.
        Assert.True(chat.AllowPriced(offer, first.Id));
        Assert.Equal(AgentChatSession.AgentChangedReason, Row(first).AllowReason);
        Assert.Null(Row(second).AllowReason);

        // Save as skill on that row moves on to the price, and the reason has been read.
        await chat.PrepareSkillAsync(first, ct);
        Assert.Null(Row(first).AllowReason);
    }

    [Fact]
    public async Task APricedPrepareAfterAStalePlanProbeOffersAllowOnTheRow()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""");
        var cli = new ScriptedConnector([done]) { AuthMethod = "plan" };
        AgentChatViewModel? chatRef = null;
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; })
        {
            // As the page does: the quote is prepared only for a ready binding.
            PrepareSkill = (turn, token) => AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, cli, token,
                chatRef!.ReadyBinding(turn.Connector, turn.Model)),
            OpenSkill = (_, _) => { },
        };
        chatRef = chat;
        var choice = new Choice(cli, "Claude Code", "on your plan");
        choice.Wire(chat, () => project);
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        // The app's probe: the plan.
        chat.Provider = new(ConnectorId.ClaudeCode, "Claude Code", "on your plan", UsesApiKey: false);
        chat.ProbeCompleted();
        var turn = project.AgentThread!.Turns[^1];
        AgentSkillDraftRow Row() => Assert.IsType<AgentSkillDraftRow>(chat.Turns.Single(row => row.Turn.Id == turn.Id).SkillDraft);
        Assert.Null(Row().Offer);

        // The CLI now bills to a key, which the probe hasn't seen; the draft's own check finds it (#112): nothing is priced or
        // sent, and the row offers Allow for that exact binding.
        cli.AuthMethod = "api_key";
        await chat.PrepareSkillAsync(turn, ct);
        Assert.Null(Row().Price);
        var offer = Assert.IsType<AgentChatViewModel.PricedOffer>(Row().Offer);
        Assert.Equal(AgentSkillDraft.KeyApprovalReason, Row().Reason);
        Assert.True(chat.AllowPriced(offer, turn.Id));
        Assert.Null(Row().Offer);
        Assert.Single(cli.Requests);

        // A newer probe of the same CLI path replaces what the prepare found.
        chat.Provider = new(ConnectorId.ClaudeCode, "Claude Code", "on your plan", UsesApiKey: false);
        chat.ProbeCompleted();
        Assert.Null(Row().Reason);
    }

    [Fact]
    public async Task AnUnavailableCheckThatChangedTheBillingStillGatesTheComposer()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var cli = new ScriptedConnector([
            JsonNode.Parse("""{"say":"Reading the clip.","calls":[],"done":false}"""),
            JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}"""),
        ])
        {
            // The send's own check passes; the step boundary's check finds the CLI gone.
            StatusProbe = (n, _) => Task.FromResult<ConnectorStatus>(n > 1 ? new ConnectorStatus.Unavailable("Claude Code stopped.") : new ConnectorStatus.Ready()),
        };
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; })
        {
            Provider = new AgentChatAgent(ConnectorId.ClaudeCode, "Claude Code", "billing unknown"),
        };
        // No probe yet, so the chat was admitted with "billing unknown"; its check finds the plan (#112).
        new Choice(cli, "Claude Code", "billing unknown").Wire(chat, () => project);
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.IsType<AgentChatSession.SessionStatus.Unavailable>(chat.Session?.Status);
        Assert.NotNull(chat.SendReason);
    }

    [Fact]
    public void ALeaseAnotherJobHoldsHandsTheSendBackWithItsDraft()
    {
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        using var other = editor.LlmRuns.TryAcquire();
        Assert.NotNull(other);
        var captions = new AgentContext(AgentContextKind.Panel, Panel: "captions");
        chat.Draft = "Tighten the open clip";
        chat.Attach(captions);
        var request = Assert.IsType<AgentRequest>(chat.TakeDraft());

        // Another AI job holds the project (#112): the send is refused and the whole request comes back.
        Assert.False(chat.TryBeginSend(request));
        Assert.Equal(AgentChatViewModel.LeaseBusyReason, chat.Notice?.Text);
        Assert.Empty(chat.QuoteRows);
        Assert.Equal("Tighten the open clip", chat.Draft);
        Assert.Equal([captions], chat.Attachments);
    }

    [Fact]
    public async Task TryAgainResendsOnlyTheRequestThatFailed()
    {
        var ct = TestContext.Current.CancellationToken;
        var failClip1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var clip1Calls = 0;
        var okReply = new JsonObject { ["say"] = "Done.", ["done"] = true, ["calls"] = new JsonArray() };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("Polish Clip 2", StringComparison.Ordinal))
                return new RawCompletion(null, okReply.DeepClone(), model, new StopKind.Complete(), null, null);
            if (Interlocked.Increment(ref clip1Calls) == 1)
            {
                await failClip1.Task.WaitAsync(token);
                throw new InvalidOperationException("The agent dropped the connection.");
            }
            return new RawCompletion(null, okReply.DeepClone(), model, new StopKind.Complete(), null, null);
        });
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject, saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        var first = chat.SendAsync("Polish Clip 1", ct);
        await WaitUntilAsync(() => connector.Requests.Count == 1, ct);
        chat.SetAim(AgentAim.Clip("fq-clip-2"));
        await chat.SendAsync("Polish Clip 2", ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        // Clip 2 ends first, then Clip 1 fails.
        await WaitUntilAsync(() => editor.Project.AgentThread!.Turns.Any(turn => turn.Request.Text == "Polish Clip 2"
            && turn.State is not (AgentTurnState.Queued or AgentTurnState.Running)), ct);
        failClip1.SetResult();
        await first.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.True(chat.Notice?.Action == "Try Again", $"{chat.Session!.Status} · {chat.Notice?.Text}");

        // Clip 2 succeeded beside it; Try Again resends the request that failed, never the one that worked (#112).
        await chat.RetryAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Equal(3, connector.Requests.Count);
        Assert.Contains("Polish Clip 1", CurrentPromptMessage(connector.Requests[^1].Instruction), StringComparison.Ordinal);
    }

    /// <summary>A request that failed and then worked through Try Again is done: when an unrelated request later runs out of
    /// steps, its Continue resumes that request alone and never sends the first one again.</summary>
    [Fact]
    public async Task ContinueNeverResendsARequestTryAgainAlreadyFinished()
    {
        var ct = TestContext.Current.CancellationToken;
        int clip1Calls = 0, clip2Calls = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, _) =>
        {
            if (CurrentPromptMessage(request.Instruction).Contains("Polish Clip 1", StringComparison.Ordinal))
                return Interlocked.Increment(ref clip1Calls) == 1
                    ? Task.FromException<RawCompletion>(new InvalidOperationException("The agent dropped the connection."))
                    : Task.FromResult(Completion(model));
            var working = new JsonObject { ["say"] = "Working.", ["done"] = false, ["calls"] = new JsonArray() };
            return Task.FromResult(Interlocked.Increment(ref clip2Calls) <= 8
                ? new RawCompletion(null, working, model, new StopKind.Complete(), null, null) : Completion(model));
        });
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject, saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        async Task IdleAsync(Task work)
        {
            await work.WaitAsync(TimeSpan.FromSeconds(10), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        }
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        await IdleAsync(chat.SendAsync("Polish Clip 1", ct));
        Assert.Equal("Try Again", chat.Notice?.Action);
        await IdleAsync(chat.RetryAsync(ct));
        Assert.Equal(2, clip1Calls);
        chat.SetAim(AgentAim.Clip("fq-clip-2"));
        await IdleAsync(chat.SendAsync("Polish Clip 2", ct));
        Assert.Equal("Continue", chat.Notice?.Action);
        await IdleAsync(chat.ContinueAsync(ct));
        Assert.Equal((2, 9), (clip1Calls, clip2Calls));
        Assert.Null(chat.Notice?.Action);
    }

    /// <summary>M8 (#112): Try Again is a new send, so it takes a fresh place in the quote. Refused by its check, it is quoted
    /// after a steer quoted since the original attempt, never before it.</summary>
    [Fact]
    public Task ATryAgainRefusedByItsCheckIsQuotedAfterWhatCameSince() => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        var failA = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseB = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var down = false;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, _, _) => { await failA.Task; throw new InvalidOperationException("The agent failed."); },
            async (_, model, _) =>
            {
                await releaseB.Task;
                return new RawCompletion(null, JsonNode.Parse("""{"say":"Working","calls":[],"done":false}"""), model, new StopKind.Complete(), null, null);
            },
        })
        {
            StatusProbe = (_, _) => Task.FromResult<ConnectorStatus>(Volatile.Read(ref down)
                ? new ConnectorStatus.Unavailable("Down for a moment.") : new ConnectorStatus.Ready()),
        };
        var project = FiveQuestions();
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        chat.AttachSession(new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture"));
        try
        {
            chat.SetAim(AgentAim.Clip("fq-clip-1"));
            var first = chat.SendAsync("Polish Clip 1", ct);
            await WaitUntilAsync(() => connector.Requests.Count == 1, ct);
            chat.SetAim(AgentAim.Clip("fq-clip-2"));
            await chat.SendAsync("Polish Clip 2", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => connector.Requests.Count == 2, ct);
            // A steer to Clip 2, then Stop on Clip 2's row: the steer was never delivered, so it is quoted.
            await chat.SendAsync(new AgentRequest("Keep it short", [], AgentAim.Clip("fq-clip-2")), steer: true, ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            var clip2 = project.AgentThread!.Turns.Single(turn => turn.Request.Text == "Polish Clip 2");
            chat.Stop(clip2.Id);
            releaseB.SetResult();
            await WaitUntilAsync(() => QuoteTexts(chat).Contains("Keep it short"), ct);

            // Clip 1 fails last. Try Again while the agent is down: its check refuses it, and it is quoted after the steer.
            failA.SetResult();
            await first.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.True(chat.Notice?.Action == "Try Again", $"{chat.Session!.Status} · {chat.Notice?.Text}");
            Volatile.Write(ref down, true);
            await chat.RetryAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Equal(["Keep it short", "Polish Clip 1"], QuoteTexts(chat));
            Assert.Equal(2, connector.Requests.Count);
        }
        finally { failA.TrySetResult(); releaseB.TrySetResult(); }
    });

    [Fact]
    public async Task ANewerReadyProbeLetsTheNextSendThrough()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var connector = new ScriptedConnector([JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")])
        {
            StatusProbe = (n, _) => Task.FromResult<ConnectorStatus>(n == 1 ? new ConnectorStatus.Unavailable("The agent isn't running.") : new ConnectorStatus.Ready()),
        };
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        new Choice(connector, "Claude Code").Wire(chat, () => project);
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.NotNull(chat.SendReason);

        // The page's newer probe finds the same agent ready (#112): the stale check no longer blocks, and the send's own
        // admission clears it.
        chat.ConnectorReady();
        Assert.Null(chat.SendReason);
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Single(connector.Requests);
        Assert.Null(chat.SendReason);
    }

    /// <summary>r16 (decision 1): a question ends its turn (#114), so a question alone keeps nothing busy: there is no Stop to
    /// offer, the agent is free, and the card stays answerable.</summary>
    [Fact]
    public async Task AQuestionAloneOffersNoStopAndLeavesTheCardAnswerable()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""");
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        new Choice(new ScriptedConnector([asking]), "Claude Code").Wire(chat, () => project);
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Single(chat.OpenQuestions);
        Assert.False(chat.IsRunning);
        Assert.False(chat.CanStop);
        Assert.Null(chat.AgentChangeReason);
        Assert.Single(chat.AnswerableQuestions);
    }

    [Fact]
    public async Task APricedDraftOrLearningFromAnotherModelsTurnAsksForThatModelAndSendsNothing()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""");
        var keyed = new ScriptedConnector([done, done?.DeepClone()], ConnectorId.Anthropic);
        AgentChatViewModel? chatRef = null;
        var chat = chatRef = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; })
        {
            PrepareSkill = (turn, token) => AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, keyed, token,
                chatRef!.RequestBinding(turn.Connector, turn.Model)),
            OpenSkill = (_, _) => { },
        };
        new Choice(keyed, "Anthropic") { Model = "model-y" }.Wire(chat, () => project);
        await chat.SendAsync("First attempt", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.RespondAsync(Assert.IsType<AgentChatApproval>(chat.Approval), true, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        // The thread also holds a finished turn that ran on model X.
        var thread = project.AgentThread!;
        var onX = thread.Turns[^1] with { Id = "turn-on-x", Model = "model-x", Request = new AgentRequest("Tighten on X", []) };
        project = project with { AgentThread = thread with { Turns = [.. thread.Turns, onX] } };
        chat.UpdateProject();
        var learnings = (ILearningsChat)chat;

        // Allow was for Y (#112). A learning or a skill draft from the X turn sends to X, so each asks for X's approval.
        Assert.True(learnings.KeyApproved(learnings.RequestBinding("anthropic", "model-y")));
        Assert.False(learnings.KeyApproved(learnings.RequestBinding("anthropic", "model-x")));
        Assert.Equal(AgentSkillDraft.KeyApprovalReason, chat.Turns.Single(row => row.Turn.Id == "turn-on-x").SkillDraft?.Reason);
        await chat.PrepareSkillAsync(onX, ct);
        // The Core's own guard: a quote for X never goes out on Y's approval.
        var quote = await AgentSkillDraft.PrepareAsync(onX, FixtureLoader.SharedRoot, keyed, ct, chat.RequestBinding(onX.Connector, onX.Model));
        Assert.NotNull(quote.MaximumUsd);
        var refused = await Assert.ThrowsAsync<SkillEditorStore.EditException>(() => learnings.SendEditAsync(quote, new(), ct));
        Assert.Equal(AgentSkillDraft.KeyApprovalReason, refused.Message);
        Assert.Single(keyed.Requests);
    }

    /// <summary>Decision 1 (#112): a turn on X in a thread that allowed Y. Save as skill on the X turn's row offers Allow for X
    /// first, then shows the price, then sends to X once.</summary>
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task PricedSkillSurvivesLeave(bool switching)
    {
        var ct = TestContext.Current.CancellationToken;
        var directory = Directory.CreateTempSubdirectory();
        var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        try
        {
            var recipe = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/save-as-skill.json"))!["recipe"]!.GetValue<string>();
            var handedOff = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var keyed = new ScriptedConnector(new ScriptedConnector.Reply[]
            {
                (_, model, _) => Task.FromResult(new RawCompletion(null, JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}"""), model, new StopKind.Complete(), null, null)),
                async (request, model, token) =>
                {
                    if (request.SkillDraftDispatch?.BeginSend() != true) throw new OperationCanceledException();
                    handedOff.SetResult();
                    await gate.Task.WaitAsync(token);
                    request.SkillDraftDispatch.MarkSent();
                    return new RawCompletion(null, new JsonObject { ["markdown"] = recipe }, model, new StopKind.Complete(), null, null);
                },
            }, ConnectorId.Anthropic);
            var store = new SkillEditorStore(FixtureLoader.SharedRoot, directory.FullName);
            var settings = new SkillsSettingsModel();
            settings.Load(store);
            var editor = new EditorViewModel(FiveQuestions());
            var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject, cap: () => editor.VideoSpendBudget)
            {
                WorkspaceEditor = editor,
                OpenSkill = settings.OpenDraft,
            };
            editor.Chat = chat;
            chat.PrepareSkill = (turn, token) => AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, keyed, token,
                chat.ReadyBinding(turn.Connector, turn.Model));
            new Choice(keyed, "Anthropic") { Model = "claude-sonnet-5-5" }.Wire(chat, () => editor.Project);
            await chat.SendAsync("Tighten the open clip", ct);
            await chat.RespondAsync(Assert.IsType<AgentChatApproval>(chat.Approval), true, ct);
            await chat.WaitUntilIdleAsync(ct);
            var source = editor.Project.AgentThread!.Turns[^1];
            AgentSkillDraftRow Row() => Assert.IsType<AgentSkillDraftRow>(chat.Turns.Single(row => row.Turn.Id == source.Id).SkillDraft);
            if (Row().Offer is { } offer) Assert.True(chat.AllowPriced(offer, source.Id));
            Assert.Null(Row().Reason);
            await chat.PrepareSkillAsync(source, ct);
            Assert.Null(Row().Error);
            var price = Assert.IsType<decimal>(Row().Price);
            var before = editor.VideoSpendBudget.Remaining;
            using var lifetime = CancellationTokenSource.CreateLinkedTokenSource(ct);
            var drafting = chat.ConfirmSkillAsync(lifetime.Token);
            await handedOff.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);
            if (switching) editor.BeginLeaving();
            chat.CloseSession();
            lifetime.Cancel();
            var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project));
            gate.SetResult();
            await drafting.WaitAsync(TimeSpan.FromSeconds(10), ct);
            var reopened = new EditorViewModel(saved);
            var recovered = new SkillsSettingsModel();
            recovered.Load(store);
            Assert.Multiple(
                () => Assert.Equal(before - price, reopened.VideoSpendBudget.Remaining),
                () => Assert.Equal(price, AgentOffers.Spent(saved)),
                () => Assert.Equal(recipe, settings.Markdown),
                () => Assert.Equal(recipe, Assert.Single(recovered.Drafts).Markdown));
        }
        finally { gate.TrySetResult(); directory.Delete(true); }
    }

    [Fact]
    public async Task APricedDraftFromAnotherModelsTurnAllowsThatModelOnItsRowThenPricesAndSendsOnce()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var recipe = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/save-as-skill.json"))!["recipe"]!.GetValue<string>();
        var models = new List<string>();
        Task<RawCompletion> Reply(JsonNode reply, string model)
        {
            lock (models) models.Add(model);
            return Task.FromResult(new RawCompletion(null, reply, model, new StopKind.Complete(), null, null));
        }
        var keyed = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Reply(JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!, model),
            (_, model, _) => Reply(new JsonObject { ["markdown"] = recipe }, model),
        }, ConnectorId.Anthropic);
        var budget = new MakeItBudget(2m);
        string? opened = null;
        AgentChatViewModel? chatRef = null;
        var chat = chatRef = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; }, cap: () => budget)
        {
            // As the page does: the quote is prepared only for a ready binding.
            PrepareSkill = (turn, token) => AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, keyed, token,
                chatRef!.ReadyBinding(turn.Connector, turn.Model)),
            OpenSkill = (markdown, _) => opened = markdown,
        };
        new Choice(keyed, "Anthropic") { Model = "model-y" }.Wire(chat, () => project);
        await chat.SendAsync("First attempt", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.RespondAsync(Assert.IsType<AgentChatApproval>(chat.Approval), true, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var thread = project.AgentThread!;
        var onX = thread.Turns[^1] with { Id = "turn-on-x", Model = "model-x", Request = new AgentRequest("Tighten on X", []) };
        project = project with { AgentThread = thread with { Turns = [.. thread.Turns, onX] } };
        chat.UpdateProject();
        AgentSkillDraftRow Row() => Assert.IsType<AgentSkillDraftRow>(chat.Turns.Single(row => row.Turn.Id == "turn-on-x").SkillDraft);

        // The X turn's own row asks for X; Save as skill waits, with no price and nothing sent.
        Assert.Equal("Anthropic · model-x", Row().Allow);
        Assert.Equal(AgentSkillDraft.KeyApprovalReason, Row().Reason);
        await chat.PrepareSkillAsync(onX, ct);
        Assert.Null(Row().Price);
        Assert.Equal(["model-y"], models);

        Assert.True(chat.AllowPriced(Assert.IsType<AgentChatViewModel.PricedOffer>(Row().Offer), "turn-on-x"));
        Assert.Null(Row().Allow);
        Assert.Null(Row().Reason);
        await chat.PrepareSkillAsync(onX, ct);
        Assert.NotNull(Row().Price);
        Assert.Equal(["model-y"], models);
        await chat.ConfirmSkillAsync(ct);
        Assert.Equal(recipe, opened);
        Assert.Equal(["model-y", "model-x"], models);
    }

    [Fact]
    public async Task AnAllowedKeyCoversOnlyItsOwnModelSoAChangedModelAsksAgain()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""");
        var keyed = new ScriptedConnector([done, done?.DeepClone()], ConnectorId.Anthropic);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; })
        {
            PrepareSkill = (turn, token) => AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, keyed, token),
            OpenSkill = (_, _) => { },
        };
        var choice = new Choice(keyed, "Anthropic");
        choice.Wire(chat, () => project);
        await chat.SendAsync("First attempt", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.RespondAsync(Assert.IsType<AgentChatApproval>(chat.Approval), true, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var learnings = (ILearningsChat)chat;
        AgentSkillDraftRow? Draft() => chat.Turns.Single(row => row.Turn.Request.Text == "First attempt").SkillDraft;
        var model = chat.Turns.Single(row => row.Turn.Request.Text == "First attempt").Turn.Model;
        // Allowed for this agent: a learning and a skill draft on it need no new approval.
        Assert.True(learnings.KeyApproved(learnings.RequestBinding("anthropic", model)));
        Assert.NotEqual(AgentSkillDraft.KeyApprovalReason, Draft()?.Reason);

        // Idle, the model changes in Settings: that's another agent, so the chat and a learning on the new model ask again.
        // A draft from the turn on the allowed model still sends to that model (#112), which this thread allowed.
        choice.Model = "fixture-two";
        chat.Refresh();
        Assert.False(learnings.KeyApproved(learnings.RequestBinding("anthropic", "fixture-two")));
        Assert.True(learnings.KeyApproved(learnings.RequestBinding("anthropic", model)));
        Assert.NotEqual(AgentSkillDraft.KeyApprovalReason, Draft()?.Reason);
        await chat.SendAsync("Trim the pause", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.IsType<AgentChatApproval>(chat.Approval);
        Assert.Single(keyed.Requests);
    }

    [Fact]
    public async Task ASettingsChangeWhileBusyKeepsTheAgentBillingAndMarkNoteOnThePinnedAgent()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = Basis();
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = 0;
        var claude = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, token) =>
        {
            if (Interlocked.Increment(ref calls) == 1) await release.Task.WaitAsync(token);
            return new RawCompletion(null, JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}"""), model, new StopKind.Complete(), null, null);
        }) { SupportsImages = true };
        var ollama = new ScriptedConnector([JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")], ConnectorId.Ollama);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        AgentChatAgent claudeAgent = new(ConnectorId.ClaudeCode, "Claude Code", "on your plan"), ollamaAgent = new(ConnectorId.Ollama, "Ollama", "on this PC");
        chat.Agents = [claudeAgent, ollamaAgent];
        chat.Provider = claudeAgent;
        var choice = new Choice(claude, "Claude Code", "on your plan");
        chat.CurrentBinding = () => (choice.Binding, choice.Name);
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        chat.AttachSession(chat.NewSession(project, FixtureLoader.SharedRoot, () => new AgentChatProvision.Bound(choice.Binding, choice.Current),
            recapture: (_, _) => Task.FromResult<LlmImage?>(image)));
        var framesGo = chat.MarkSendNote;
        var running = chat.SendAsync("Tighten the open clip", ct);
        var deadline = DateTime.UtcNow.AddSeconds(30);
        while (claude.Requests.Count == 0 && DateTime.UtcNow < deadline) await Task.Delay(2, ct);
        Assert.Single(claude.Requests);

        // Settings picks Ollama, which takes no pictures, while Claude Code works (#112): the agent, billing and mark note
        // still show Claude Code, and a marked follow-up sends the frame the note promises.
        choice.Current = ollama;
        choice.Name = "Ollama";
        choice.Billing = "on this PC";
        chat.Provider = ollamaAgent;
        Assert.Equal(claudeAgent, chat.ShownAgent);
        Assert.Equal(framesGo, chat.MarkSendNote);
        var mark = Assert.IsType<AgentAim>(AgentAim.Mark(project.Edits.ActiveClipId, 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), project));
        await chat.SendAsync(new AgentRequest("Blur this.", [], mark), ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        release.TrySetResult();
        await running.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Equal(2, claude.Requests.Count);
        Assert.Same(image, Assert.Single(claude.Requests[1].Images));
        Assert.Empty(ollama.Requests);

        // Idle: the agent and its note read Settings.
        Assert.Equal(ollamaAgent, chat.ShownAgent);
        Assert.NotEqual(framesGo, chat.MarkSendNote);
    }

    /// <summary>r16 (decision 1): a later request on the question's clip closes it. Its card stays under its turn, disabled
    /// with why, and an answer from it sends nothing.</summary>
    [Fact]
    public async Task AClosedQuestionsCardSaysWhyAndSendsNothing()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""");
        var connector = new ScriptedConnector([asking, JsonNode.Parse("""{"say":"Trimmed.","calls":[],"done":true}""")]);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        new Choice(connector, "Claude Code").Wire(chat, () => project);
        await chat.SendAsync("Tighten the open clip", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var askedId = project.AgentThread!.Turns[^1].Id;
        Assert.Single(chat.OpenQuestions);
        await chat.SendAsync("Trim the pause", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Empty(chat.OpenQuestions);
        var card = Assert.IsType<AgentChatQuestionCard>(chat.QuestionCard(project.AgentThread!.Turns.Single(turn => turn.Id == askedId)));
        Assert.Equal("A later request came after this question.", card.Reason);
        await chat.AnswerQuestionAsync(card.Turn, "Crisp", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Empty(chat.QuoteRows);
    }

    [Fact]
    public async Task OneStopReachesIdleSoThePickerIsFreeAndTheFollowerWaitsForRunOn()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, token) =>
        {
            if (Interlocked.Increment(ref calls) == 1) await release.Task.WaitAsync(token);
            return new RawCompletion(null, JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}"""), model, new StopKind.Complete(), null, null);
        });
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        new Choice(connector, "Claude Code").Wire(chat, () => project);
        var running = chat.SendAsync("Tighten the open clip", ct);
        var deadline = DateTime.UtcNow.AddSeconds(30);
        while (connector.Requests.Count == 0 && DateTime.UtcNow < deadline) await Task.Delay(2, ct);
        Assert.Single(connector.Requests);
        await chat.SendAsync("Trim the pause", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(AgentChatViewModel.AgentRunningReason, chat.AgentChangeReason);

        // One Stop (#112): the running request stops, its follower waits saved behind Run on, and the picker is free.
        chat.StopFromComposer();
        release.TrySetResult();
        await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Single(connector.Requests);
        Assert.False(chat.Busy);
        Assert.Null(chat.AgentChangeReason);
        Assert.NotNull(chat.QueueRunOn);
        Assert.Equal(["Trim the pause"], chat.QueuedBubbles.Select(item => item.Text));
    }

    [Fact]
    public async Task NoAgentChosenWhileIdleRefusesTheSendAndKeepsTheDraft()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = FiveQuestions();
        var connector = new ScriptedConnector([JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")]);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        const string none = "Choose an AI in Settings to chat.";
        AgentChatProvision provision = new AgentChatProvision.Bound(new(ConnectorId.ClaudeCode, "fixture"), connector);
        chat.AttachSession(chat.NewSession(project, FixtureLoader.SharedRoot, () => provision));

        // Settings selects None while the chat is idle (#112): the idle edge refuses with the reason and the draft stays.
        provision = new AgentChatProvision.Refused(none);
        chat.Draft = "Tighten the open clip";
        await chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(none, chat.Notice?.Text);
        Assert.Empty(chat.QuoteRows);
        Assert.Equal("Tighten the open clip", chat.Draft);
        Assert.Empty(connector.Requests);
        Assert.Null(project.AgentThread?.Turns.FirstOrDefault(turn => turn.Request.Text == "Tighten the open clip"));
    }

    [Fact]
    public void AHandEditTheFullChatCantLogStillAppliesAndSaysWhyOnce()
    {
        var basis = TimelineBasis("full");
        var proposed = basis with { Edits = basis.Edits with { Corrections = new Dictionary<string, string> { ["w3"] = "agent" } } };
        var (editor, _) = OpenReview(basis, proposed);
        // A queued request keeps its whole text through every save; the chat is a hand edit short of full.
        var thread = editor.Project.AgentThread!;
        var text = "Plan clip two. " + string.Concat(Enumerable.Repeat("Check the pacing. ", 96_000));
        var waiting = Turn() with { Id = "waiting", State = AgentTurnState.Queued, Request = new(text, [], null) };
        var turns = thread.Turns.Select(turn => turn with { Steps = [] }).Append(waiting).ToArray();
        var room = AgentThreadWire.MaxBytes - 120 - AgentThreadWire.Size(thread with { Turns = turns });
        Assert.True(room >= 0);
        turns[^1] = waiting with { Request = waiting.Request with { Text = text + new string('x', room) } };
        Assert.True(editor.ReplaceChatProject(editor.Project with { AgentThread = thread with { Turns = turns } }, "Fill the chat"));

        Assert.True(editor.Apply(new EditOperation.Correct("w3", "hand edit")));
        Assert.Equal("hand edit", editor.Project.Edits.Corrections["w3"]);
        Assert.Equal(AgentChatSession.ChatFullReason, editor.Notice);
        Assert.DoesNotContain(editor.Project.AgentThread!.Turns.SelectMany(turn => turn.Events), item => item.Kind == AgentEventKind.Hand);
        Assert.True(editor.Apply(new EditOperation.Correct("w3", "hand edit again")));
        Assert.Equal("hand edit again", editor.Project.Edits.Corrections["w3"]);
        Assert.Equal(AgentChatSession.ChatFullReason, editor.Notice);
    }

    [Fact]
    public async Task ARefusalAfterAcceptanceIsQuotedWholeAndEditBringsItBack()
    {
        var ct = TestContext.Current.CancellationToken;
        var (chat, calls, _, _) = FullChatOnAKey();
        var captions = new AgentContext(AgentContextKind.Panel, Panel: "captions");
        chat.Draft = "Tighten the open clip";
        chat.Attach(captions);
        var aim = chat.CurrentAim;
        await chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await WaitUntilAsync(() => chat.QuoteRows.Count == 1, ct);

        var entry = Assert.Single(chat.QuoteRows).Entry;
        Assert.Equal(AgentChatSession.ChatFullReason, entry.Reason);
        Assert.Equal("", chat.Draft);
        Assert.True(chat.EditQuoted(entry.Key));
        Assert.Equal("Tighten the open clip", chat.Draft);
        Assert.Equal([captions], chat.Attachments);
        Assert.Equal(aim, chat.Aim);
        lock (calls) Assert.Empty(calls);
    }

    [Fact]
    public async Task ARefusalNeverMixesItsPayloadIntoAnotherDraft()
    {
        var ct = TestContext.Current.CancellationToken;
        var (chat, calls, arm, release) = FullChatOnAKey();
        var captions = new AgentContext(AgentContextKind.Panel, Panel: "captions");
        var music = new AgentContext(AgentContextKind.Panel, Panel: "music");
        chat.Draft = "Tighten the open clip";
        chat.Attach(captions);
        arm();
        var sending = chat.SendAsync(Assert.IsType<AgentRequest>(chat.TakeDraft()), ct: ct);
        try
        {
            // While the request is still checking its connector, the creator attaches something else to the empty composer.
            chat.Attach(music);
        }
        finally { release.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await WaitUntilAsync(() => chat.QuoteRows.Count == 1, ct);

        Assert.Equal("", chat.Draft);
        Assert.Equal([music], chat.Attachments);
        var row = Assert.Single(chat.QuoteRows);
        Assert.Equal(("Tighten the open clip", AgentChatSession.ChatFullReason), (row.Entry.Request.Text, row.Entry.Reason));
        // The composer holds an attachment: Edit stays visible but disabled, with its reason, and moves nothing.
        Assert.Equal(AgentChatViewModel.EditBlockedReason, row.EditReason);
        Assert.False(chat.EditQuoted(row.Entry.Key));
        Assert.Equal([music], chat.Attachments);
        lock (calls) Assert.Empty(calls);
    }

    [Fact]
    public async Task QueuedSendIntoAFullChatShowsTheReasonInline()
    {
        var ct = TestContext.Current.CancellationToken;
        var basis = Basis();
        var at = DateTimeOffset.FromUnixTimeSeconds(1_795_790_000);
        var earlier = Enumerable.Range(1, 199).Select(index => new AgentTurn($"t{index}", AgentTurnKind.Agent, at, new($"Earlier request {index}", []),
            "claude-code", "fixture", "", [], AgentTurnState.Pending, [], [], [])).ToArray();
        var project = basis with { AgentThread = new AgentThread($"agent-{basis.Id}", AgentMode.Propose, earlier) };
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, cancellation) =>
        {
            entered.TrySetResult();
            await release.Task.WaitAsync(cancellation);
            return Completion(model);
        });
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        var announcements = new List<string>();
        chat.Announced += (_, line) => announcements.Add(line.Text);
        chat.AttachSession(new(project, FixtureLoader.SharedRoot, connector, "fixture"));

        var sending = chat.SendAsync("Start", ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.SendAsync("Follow-up", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Equal("This chat is full. Start a new chat or remove queued requests.", chat.Notice?.Text);
            Assert.Equal("Follow-up", chat.Draft);
            Assert.Empty(chat.QuoteRows);
            Assert.Equal("This chat is full. Start a new chat or remove queued requests.", announcements[^1]);
            Assert.DoesNotContain("Message queued.", announcements);
        }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.DoesNotContain(project.AgentThread!.Turns, turn => turn.Request.Text == "Follow-up");
    }

    [Fact]
    public async Task ComposerStopWaitsForTheSafePointAndDoesNotSaveTheReply()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = Basis();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, cancellation) =>
        {
            entered.SetResult();
            await release.Task.WaitAsync(cancellation);
            return Completion(model);
        });
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        var announcements = new List<string>();
        chat.Announced += (_, line) => announcements.Add(line.Text);
        chat.AttachSession(new(project, FixtureLoader.SharedRoot, connector, "fixture"));

        var sending = chat.SendAsync("Start", ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.True(chat.CanStop);
            chat.Stop();
            Assert.False(chat.CanStop);
            Assert.False(sending.IsCompleted);
        }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);

        Assert.Equal("Stopped. What Claude proposed is pending.", chat.Notice?.Text);
        Assert.Empty(Assert.Single(chat.Turns).Turn.Summary);
        // Step labels from the activity header may be announced in between, depending on when the snapshot lands.
        Assert.Equal("Claude is working, step 1.", announcements[0]);
        Assert.Equal("Claude stopped.", announcements[^1]);
    }

    [Fact]
    public void AskClaudeAttachesWordsExactTimeOrClipWithoutOpeningTheLegacyPanel()
    {
        var (editor, _) = AskClaudeAppTests.Open();
        var chat = new AgentChatViewModel(() => editor.Project, (_, _) => false);
        var focusCalls = 0;
        editor.OpenAskClaudeInChat = selection =>
        {
            Assert.True(chat.PointAt(selection));
            focusCalls++;
            return true;
        };
        var manual = new AgentContext(AgentContextKind.Panel, Panel: "music");
        chat.Attach(manual);
        editor.Select(10);
        editor.Select(13, extend: true);
        Assert.True(editor.OpenAskClaudeOnSelection());
        Assert.Equal(editor.Words[10].Id, chat.CurrentAim.WordIds!.First());
        Assert.Equal(editor.Words[13].Id, chat.CurrentAim.WordIds!.Last());

        editor.SetAskClaudeTimeRange((3.125, 3.875));
        Assert.True(editor.OpenAskClaudeOnTimeRange());
        Assert.Equal(AgentAimKind.Range, chat.CurrentAim.Kind);
        Assert.Equal("Ask about this range…", chat.Placeholder);
        Assert.True(editor.OpenAskClaudeOnClip("c1"));
        Assert.Equal(AgentAim.Clip("c1"), chat.CurrentAim);
        Assert.Equal(manual, Assert.Single(chat.Attachments));
        Assert.Equal(3, focusCalls);
        Assert.Empty(chat.Turns);
    }

    [Fact]
    public void SelectingAnotherStageTabLeavesJobsOpen()
    {
        var tabs = new RightColumnTabs();
        Assert.Equal(RightColumnTabs.Transcript, tabs.Selected);
        Assert.Equal(["Transcript", "Captions", "Music", "Rewrite"], tabs.Available);

        tabs.Open("Rewrite");
        tabs.Open("Make it postable");
        Assert.Equal("Make it postable", tabs.Selected);
        Assert.True(tabs.Select(RightColumnTabs.Captions));
        Assert.Contains("Rewrite", tabs.Available);
        Assert.Contains("Make it postable", tabs.Available);
        Assert.True(tabs.Select("Rewrite"));

        tabs.Close("Make it postable");
        Assert.Equal("Rewrite", tabs.Selected);
        tabs.Close("Rewrite");
        Assert.Equal(RightColumnTabs.Transcript, tabs.Selected);
        Assert.Contains("Rewrite", tabs.Available);
        Assert.False(tabs.Select("Make it postable"));
    }

    [Fact]
    public void TurnCardKeepsAndUndoesThroughTheProjectReducer()
    {
        var basis = Basis();
        var next = basis with { Captions = basis.Captions with { StyleId = "off" } };
        var change = Assert.IsType<AgentChange>(AgentTurns.Change(basis, next, "style", "Captions", "Caption style"));
        var project = AgentTurns.Record(Turn() with { Changes = [change] }, next, "thread");
        var chat = new AgentChatViewModel(() => project, (after, _) => { project = after; return true; });

        chat.Keep("turn");
        Assert.Equal(AgentTurnState.Kept, Assert.Single(chat.Turns).Turn.State);
        chat.Undo("turn", "style");
        Assert.Equal(basis.Captions.StyleId, project.Captions.StyleId);
        Assert.Equal(AgentChangeState.Undone, Assert.Single(Assert.Single(chat.Turns).Turn.Changes).State);
        chat.Redo("turn", "style");
        Assert.Equal("off", project.Captions.StyleId);
        chat.Undo("turn");
        Assert.Equal(basis.Captions.StyleId, project.Captions.StyleId);
    }

    [Fact]
    public async Task CompletedOfferChargesActualCostOnceAndBlocksAnUnaffordableSecondOffer()
    {
        var basis = Basis();
        var first = new AgentOffer("first", AgentOfferKind.GenerateMusic, "Generate a track", "0.40", AgentOfferState.Offered,
            Target: basis.Edits.Clips[0].Id);
        var second = first with { Id = "second" };
        var project = AgentTurns.Record(Turn() with { Offers = [first, second] }, basis, "thread");
        var budget = new MakeItBudget(0.65m);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; },
            cap: () => budget, openOffer: (_, _) => Task.CompletedTask);
        var calls = 0;
        Task<AgentOffers.Receipt?> Purchase(CancellationToken _)
        {
            calls++;
            return Task.FromResult<AgentOffers.Receipt?>(new("stored-track", 0.30m));
        }

        var ct = TestContext.Current.CancellationToken;
        await chat.BuyAsync(first, ct);
        Assert.Empty(Assert.Single(project.AgentThread!.Turns).Events);
        await chat.PurchaseOfferAsync(first, 0.35m, Purchase, ct);
        await chat.PurchaseOfferAsync(first, 0.35m, Purchase, ct);
        await chat.PurchaseOfferAsync(second, 0.40m, Purchase, ct);

        var turn = Assert.Single(project.AgentThread.Turns);
        Assert.Equal(1, calls);
        Assert.Equal(0.30m, AgentOffers.Spent(project));
        Assert.Equal("stored-track", turn.Offers[0].AssetId);
        Assert.Equal(AgentOfferState.Bought, turn.Offers[0].State);
        Assert.Equal(AgentOfferState.Offered, turn.Offers[1].State);
        Assert.Equal(AgentEventKind.Bought, Assert.Single(turn.Events).Kind);
    }

    [Theory]
    [InlineData("paid", "0.25")]
    [InlineData("over quote", "1.10")]
    [InlineData("failed", "0")]
    [InlineData("cancelled", "0")]
    public async Task ChatPurchaseHoldsTheVideoCap(string outcome, string receiptAmount)
    {
        var basis = Basis();
        var offer = new AgentOffer("chat", AgentOfferKind.GenerateMusic, "Generate a track", "0.60", AgentOfferState.Offered,
            Target: basis.Edits.Clips[0].Id);
        var project = AgentTurns.Record(Turn() with { Offers = [offer] }, basis, "thread");
        var budget = new MakeItBudget(1m);
        var competingRun = new MakeItRun("competing", 1m, budget);
        var standalone = new MakeItRun("standalone", 0.50m, videoBudget: budget);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; },
            cap: () => budget);
        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        var charge = decimal.Parse(receiptAmount, System.Globalization.CultureInfo.InvariantCulture);

        var purchased = await chat.PurchaseOfferAsync(offer, 0.60m, async token =>
        {
            await Task.Yield();
            Assert.Equal(0.40m, budget.Remaining);
            Assert.Equal(0.40m, competingRun.Remaining);
            Assert.Equal(0.40m, standalone.Remaining);
            if (outcome == "cancelled") cancellation.Cancel();
            return token.IsCancellationRequested || charge == 0 ? null : new AgentOffers.Receipt("asset", charge);
        }, cancellation.Token);

        Assert.Equal(charge > 0, purchased);
        Assert.Equal(charge, budget.Spent);
        Assert.Equal(Math.Max(0, 1m - charge), budget.Remaining);
        Assert.Equal(charge, AgentOffers.Spent(project));
    }

    [Fact]
    public void VoiceOffersUseOnlyTheirContinuousWordsAndOpenOnTheOfferedReply()
    {
        var editor = new EditorViewModel(Basis());
        var clip = editor.Project.Edits.Clips[0];
        var part = Assert.Single(clip.PlayPartIndices(editor.Words)!);
        var words = editor.Words.Skip(part.Start).Take(part.End - part.Start + 1).Where(word => word.Kind == WordKind.Word).Take(4).ToArray();
        var offer = new AgentOffer("offer", AgentOfferKind.Revoice, "Revoice", "0.40", AgentOfferState.Offered,
            Target: clip.Id, Brief: "Here is the revised passage.", Words: [words[1].Id, words[2].Id]);

        var selection = AgentChatViewModel.VoiceOfferSelection(editor.Project, offer);
        Assert.NotNull(selection);
        Assert.Equal((editor.Index(words[1].Id), editor.Index(words[2].Id), offer.Brief),
            (selection.Value.First, selection.Value.Last, selection.Value.Text));
        Assert.Equal(selection, AgentChatViewModel.VoiceOfferSelection(editor.Project, offer with { Kind = AgentOfferKind.LipSync }));
        Assert.Null(AgentChatViewModel.VoiceOfferSelection(editor.Project, offer with { Words = [words[0].Id, words[2].Id] }));
        Assert.Null(AgentChatViewModel.VoiceOfferSelection(editor.Project, offer with { Words = [words[0].Id, "missing"] }));
    }

    [Fact]
    public async Task DisplayingAnOfferDoesNotCallItsApprovalFlow()
    {
        var basis = Basis();
        var offer = new AgentOffer("offer", AgentOfferKind.GenerateMusic, "Generate a track", "0.40", AgentOfferState.Offered,
            Target: basis.Edits.Clips[0].Id);
        var project = AgentTurns.Record(Turn() with { Offers = [offer] }, basis, "thread");
        var clicks = new List<string>();
        var chat = new AgentChatViewModel(() => project, (_, _) => false, openOffer: (item, _) =>
        {
            clicks.Add(item.Id);
            return Task.CompletedTask;
        });

        Assert.Contains("$0.40", Assert.Single(Assert.Single(chat.Turns).Offers).Label);
        chat.Refresh();
        Assert.Empty(clicks);
        await chat.BuyAsync(offer, TestContext.Current.CancellationToken);
        Assert.Equal(["offer"], clicks);
    }

    [Fact]
    public async Task OutOfRangeQuoteCannotOpenThePurchaseFlow()
    {
        var basis = Basis();
        var offer = new AgentOffer("offer", AgentOfferKind.GenerateMusic, "Generate a track", "100000000000000000000000000000.00", AgentOfferState.Offered,
            Target: basis.Edits.Clips[0].Id);
        var project = AgentTurns.Record(Turn() with { Offers = [offer] }, basis, "thread");
        var clicks = new List<string>();
        var budget = new MakeItBudget(2m);
        budget.Charge(1m);
        var chat = new AgentChatViewModel(() => project, (_, _) => false, openOffer: (item, _) =>
        {
            clicks.Add(item.Id);
            return Task.CompletedTask;
        }, cap: () => budget);

        await chat.BuyAsync(offer, TestContext.Current.CancellationToken);

        Assert.Empty(clicks);
        var row = Assert.Single(Assert.Single(chat.Turns).Offers);
        Assert.Equal(offer.Label, row.Label);
        Assert.Equal("The price couldn't be read. Ask Chat for a new offer.", row.Reason);
        Assert.Null(row.TopUpLabel);
    }

    [Fact]
    public async Task ASecondSendDoesNotQueueWhileKeyApprovalIsVisible()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = Basis();
        var done = new System.Text.Json.Nodes.JsonObject { ["say"] = "Ready", ["done"] = true, ["calls"] = new System.Text.Json.Nodes.JsonArray() };
        var connector = new ScriptedConnector(new System.Text.Json.Nodes.JsonNode?[] { done, done }, ConnectorId.OpenAI, authMethod: "api_key");
        var chat = new AgentChatViewModel(() => project, (after, _) => { project = after; return true; });
        chat.AttachSession(new(project, FixtureLoader.SharedRoot, connector, "fixture"));

        await chat.SendAsync("Look at this clip", ct);
        var approval = Assert.IsType<AgentChatApproval>(chat.Approval);
        var reason = chat.SendReason;
        chat.Draft = "Do not queue this behind approval";
        Assert.Null(chat.TakeDraft());
        Assert.Equal("Do not queue this behind approval", chat.Draft);
        await chat.SendAsync("A stale suggestion", ct);
        Assert.Empty(connector.Requests);
        await chat.RespondAsync(approval, allow: true, ct);

        Assert.Single(connector.Requests);
        Assert.Equal("Approve this key for the thread to send.", reason);
    }

    [Fact]
    public void OnlySuccessfulStepsFoldAndFailuresStayVisible()
    {
        var project = AgentTurns.Record(Turn() with { Steps = [new("read", true, "14 lines", 2000), new("edit", false, "stale", 100)] }, Basis(), "thread");
        var chat = new AgentChatViewModel(() => project, (_, _) => false);

        var folded = Assert.Single(chat.Turns);
        Assert.Equal("1 step · 0:02", folded.FoldedStepsLabel);
        Assert.Single(folded.FoldedSteps);
        Assert.False(Assert.Single(folded.VisibleSteps).Ok);
        chat.Steps = AgentChatSteps.Show;
        Assert.Equal(2, Assert.Single(chat.Turns).VisibleSteps.Count);
        chat.Steps = AgentChatSteps.Hide;
        Assert.False(Assert.Single(Assert.Single(chat.Turns).VisibleSteps).Ok);
    }

    [Fact]
    public async Task InvalidReplyLeavesAnInlineRetryAndPreservesTheProject()
    {
        var project = Basis();
        var before = project.Edits;
        var connector = new ScriptedConnector(new System.Text.Json.Nodes.JsonNode?[] { null, null });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var chat = new AgentChatViewModel(() => project, (after, _) => { project = after; return true; });
        chat.AttachSession(session);

        await chat.SendAsync("Fix the clip", TestContext.Current.CancellationToken);
        Assert.Contains("couldn't be read", chat.Notice?.Text ?? "");
        Assert.Equal("Try Again", chat.Notice?.Action);
        Assert.Equal(before, project.Edits);
    }

    [Fact]
    public void ReviewCursorStaysInBoundsAndHistoryRestoresProposalState()
    {
        var basis = Basis();
        var next = basis with { Captions = basis.Captions with { StyleId = "off" } };
        var first = AgentTurns.Change(basis, next, "style", "Captions", "Caption style")!;
        var one = AgentTurns.Record(Turn() with { Changes = [first] }, next, "thread");
        var renamed = one.Edits.Clips[0] with { Title = "Reference cut" };
        var two = one with { Edits = one.Edits with { Clips = [renamed, .. one.Edits.Clips.Skip(1)] } };
        var second = AgentTurns.Change(one, two, "title", "Title", "Clip title")!;
        var editor = new EditorViewModel(AgentTurns.Record(Turn() with { Id = "followup", Changes = [second] }, two, "thread"));
        var chat = new AgentChatViewModel(() => editor.Project, (after, name) => editor.ReplaceProject(after, name));
        editor.Changed += (_, _) => chat.UpdateProject();
        var jumps = new List<string>();
        chat.ReviewRequested += (entry, play) => { Assert.False(play); jumps.Add(entry.Change.Id); };
        Assert.Equal(1, chat.ReviewIndex);
        chat.StepReview(1); chat.StepReview(-1); chat.StepReview(-1); chat.StepReview(1);
        Assert.Equal(["style", "title"], jumps);
        var pending = editor.Project;
        chat.SetBefore(true);
        chat.StepReview(-1);
        Assert.True(chat.ComparingBefore);
        Assert.Equal(basis.Captions.StyleId, chat.PreviewProject().Captions.StyleId);
        Assert.Equal(basis.Edits.Clips[0].Title, chat.PreviewProject().Edits.Clips[0].Title);
        Assert.Same(pending, editor.Project);
        chat.KeepPending();
        Assert.Equal(0, chat.PendingCount); Assert.False(chat.ComparingBefore);
        editor.Undo(); Assert.Equal(2, chat.PendingCount);
        editor.Redo(); Assert.Equal(0, chat.PendingCount);
        editor.Undo(); chat.UndoReviewed(AgentTurns.PlanUndo(editor.Project, "followup"));
        Assert.Equal(basis.Edits.Clips[0].Title, editor.Project.Edits.Clips[0].Title);
        editor.Undo(); Assert.Equal(renamed.Title, editor.Project.Edits.Clips[0].Title); Assert.Equal(2, chat.PendingCount);
    }

    [Fact]
    public void ChatProposalPreservesHandUndoAndRedo()
    {
        var basis = TimelineBasis("full");
        foreach (var undoneBeforeProposal in new[] { false, true })
        {
            var editor = new EditorViewModel(basis);
            Assert.True(editor.Apply(new EditOperation.Correct("w3", "mine")));
            if (undoneBeforeProposal) editor.Undo();
            var before = editor.Project;
            var renamed = before.Edits.Clips[0] with { Title = "Agent title" };
            var after = before with { Edits = before.Edits with { Clips = [renamed, .. before.Edits.Clips.Skip(1)] } };
            var change = AgentTurns.Change(before, after, "rename", "Rename clip", "Rename clip")!;
            Assert.True(editor.ReplaceChatProject(AgentTurns.Record(Turn() with { Changes = [change] }, after, "thread"), "Chat proposal"));

            if (!undoneBeforeProposal)
            {
                Assert.True(editor.CanUndo);
                editor.Undo();
                Assert.False(editor.Project.Edits.Corrections.ContainsKey("w3"));
                Assert.Equal("Agent title", editor.Project.Edits.Clips[0].Title);
            }
            Assert.True(editor.CanRedo);
            editor.Redo();
            Assert.Equal("mine", editor.Project.Edits.Corrections["w3"]);
            Assert.Equal("Agent title", editor.Project.Edits.Clips[0].Title);
            Assert.Equal("turn", Assert.Single(editor.Project.AgentThread!.Turns).Id);
        }
    }

    [Fact]
    public void ChatPartAttachmentUsesTheOwningClip()
    {
        var basis = TimelineBasis("story");
        var first = Assert.Single(basis.Edits.Clips);
        var parts = first.Parts!;
        first = first with { Parts = [parts[0] with { Id = "part-1" }, parts[1] with { Id = "part-2" }] };
        var second = first with { Id = "second-clip", Parts = [parts[1] with { Id = "part-1" }, parts[0] with { Id = "part-2" }] };
        var project = basis with { Edits = basis.Edits with { Clips = [first, second], ActiveClipId = second.Id } };
        var chat = new AgentChatViewModel(() => project, (_, _) => false);

        var selection = new TimelineItemId(TimelineItemType.Part, "part-1");
        var attached = Assert.IsType<AgentContext>(chat.ContextFor(selection, second.Id));
        Assert.Equal(second.Id, attached.ClipId);
        Assert.Equal(parts[1].StartWordId, attached.StartWordId);
        Assert.Null(chat.ContextFor(selection, null));
    }

    [Fact]
    public void ProposalRevealValidatesTheSelectedComparisonAndSeeksItsTimeline()
    {
        var source = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI/Pages/EditorPage.ProposalReview.cs"));
        Assert.Contains("if (!ReviewPreviewIsLoaded()) await UpdatePreviewAsync();", source);
        Assert.Contains("|| !ReviewPreviewIsLoaded() ||", source);
        Assert.Contains("ProposalGhost.SeekTime(ghost, source, loadedSnapshot.Timeline, play)", source);
        var basis = TimelineBasis("full");
        var (editor, chat) = OpenReview(basis, basis with { Edits = basis.Edits with { Corrections = new Dictionary<string, string> { ["w3"] = "agent" } } });
        Assert.True(chat.IsSelectedPreview(editor.Project));
        chat.SetBefore(true);
        var before = chat.PreviewProject();
        Assert.True(chat.IsSelectedPreview(before));
        Assert.False(chat.IsSelectedPreview(editor.Project));
        chat.SetBefore(false);
        Assert.False(chat.IsSelectedPreview(before));
    }

    [Fact]
    public void BackgroundRefreshRetainsUnchangedTurnRows()
    {
        var basis = TimelineBasis("full");
        var (_, chat) = OpenReview(basis, basis with { Edits = basis.Edits with { Corrections = new Dictionary<string, string> { ["w3"] = "agent" } } });
        var original = Assert.Single(chat.Turns);
        chat.Refresh();
        Assert.Same(original, Assert.Single(chat.Turns));

        chat.PlaybackReason = () => "Playback is unavailable.";
        chat.Refresh();
        var updated = Assert.Single(chat.Turns);
        Assert.NotSame(original, updated);
        chat.Refresh();
        Assert.Same(updated, Assert.Single(chat.Turns));
    }

    [Fact]
    public void TurnPlaybackSkipsUndoneChangesAndKeepsBeforeSelected()
    {
        var basis = TimelineBasis("full");
        var after = basis with { Edits = basis.Edits with { Corrections = new Dictionary<string, string> { ["w3"] = "agent" } } };
        var applied = AgentTurns.Change(basis, after, "applied", "Spelling", "Spelling")!;
        var undone = applied with { Id = "undone", State = AgentChangeState.Undone };
        var turn = Turn() with { Changes = [undone, applied] };
        var project = AgentTurns.Record(turn, after, "thread");
        var chat = new AgentChatViewModel(() => project, (_, _) => false);
        var played = new List<string>();
        chat.ReviewRequested += (entry, play) => { Assert.True(play); played.Add(entry.Change.Id); };

        chat.SetBefore(true);
        chat.PlayTurn(turn);
        Assert.Equal(["applied"], played);
        Assert.True(chat.ComparingBefore);
        var noAppliedChanges = turn with { Changes = [undone] };
        Assert.Null(Assert.Single(chat.Turns).TurnPlaybackReason);
        Assert.Equal("No applied changes remain.", (Assert.Single(chat.Turns) with { Turn = noAppliedChanges }).TurnPlaybackReason);
        chat.PlayTurn(noAppliedChanges);
        Assert.Single(played);
    }

    private static Project TimelineBasis(string name) => ProjectSerialization.Deserialize(JsonNode.Parse(
        FixtureLoader.ReadText("fixtures/timeline-edits/edit-cases.json"))!["bases"]![name]!.ToJsonString());

    private static (EditorViewModel Editor, AgentChatViewModel Chat) OpenReview(Project before, Project after)
    {
        var editor = new EditorViewModel(before);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Changed += (_, _) => chat.UpdateProject();
        var change = AgentTurns.Change(before, after, "change", "Timeline edit", "Timeline edit")!;
        Assert.True(editor.ReplaceChatProject(AgentTurns.Record(Turn() with { Changes = [change] }, after, "thread"), "Chat proposal"));
        return (editor, chat);
    }

    [Fact]
    public void ProposalUndoRestoresOnlyAgentWordAndRetainsManualCutEdge()
    {
        var basis = TimelineBasis("full");
        var (editor, chat) = OpenReview(basis, basis with { Edits = basis.Edits with { CutWordIds = ["w2"], CutEdges = new Dictionary<string, double> { ["w2"] = .49 } } });
        editor.Select(editor.Index("w6")); editor.CutSelection();
        var edges = new Dictionary<string, double>(editor.Project.Edits.CutEdges!) { ["w6"] = 2.49 };
        Assert.True(editor.ReplaceProject(editor.Project with { Edits = editor.Project.Edits with { CutEdges = edges } }, "Use word edge"));
        var action = chat.UndoAction("turn");
        chat.UndoReviewed(AgentTurns.PlanUndo(editor.Project, "turn"));
        Assert.Equal(["w6"], editor.Project.Edits.CutWordIds);
        Assert.Equal(new KeyValuePair<string, double>("w6", 2.49), Assert.Single(editor.Project.Edits.CutEdges!));
        Assert.Equal("Undo", action.Label); Assert.False(action.Confirmed);
        chat.Redo("turn", "change");
        Assert.True(editor.State!.CutWordIds.SetEquals(["w2", "w6"]));
        Assert.Equal(2.49, editor.Project.Edits.CutEdges!["w6"]);
    }

    [Fact]
    public void HandEditEventRowHasItsOwnUndoAction()
    {
        var source = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI/Controls/AgentChatView.xaml.cs"));
        Assert.Contains("row.HandUndoReasons[index]", source);
        Assert.Contains("model.UndoHandEdit(turn.Id, index, item)", source);
        Assert.Contains("ActionButton(\"Undo\", reason", source);
    }

    [Fact]
    public void HandUndoCardRefreshesWhenALaterTurnAddsAndClearsOverlap()
    {
        var basis = TimelineBasis("full");
        var proposed = basis with { Edits = basis.Edits with { Corrections = new Dictionary<string, string> { ["w3"] = "agent" } } };
        var (editor, chat) = OpenReview(basis, proposed);
        var handTurn = Turn() with { Id = "hand-turn" };
        Assert.True(editor.ReplaceChatProject(AgentTurns.Record(handTurn, editor.Project, editor.Project.AgentThread!.Id), "Next turn"));
        Assert.True(editor.Apply(new EditOperation.Correct("w3", "hand edit")));
        var available = chat.Turns[1];
        Assert.Equal(AgentEventKind.Hand, Assert.Single(available.Turn.Events).Kind);
        Assert.Null(Assert.Single(available.HandUndoReasons));

        var before = editor.Project;
        var corrections = new Dictionary<string, string>(before.Edits.Corrections) { ["w3"] = "later turn" };
        var after = before with { Edits = before.Edits with { Corrections = corrections } };
        var overlap = AgentTurns.Change(before, after, "overlap", "Word edit", "Word edit")!;
        var later = Turn() with { Id = "later", State = AgentTurnState.Kept, Changes = [overlap] };
        Assert.True(editor.ReplaceChatProject(AgentTurns.Record(later, after, before.AgentThread!.Id), "Later proposal"));

        var blocked = chat.Turns[1];
        Assert.NotSame(available, blocked);
        Assert.Contains("A later edit", Assert.Single(blocked.HandUndoReasons));

        chat.Undo("later", "overlap");
        Assert.Equal("hand edit", editor.Project.Edits.Corrections["w3"]);
        var restored = chat.Turns[1];
        Assert.NotSame(blocked, restored);
        Assert.Null(Assert.Single(restored.HandUndoReasons));
    }

    [Fact]
    public void HandEditUndoExplainsOverlapAndRestoresOnlyThatEvent()
    {
        var basis = TimelineBasis("full");
        var proposed = basis with { Edits = basis.Edits with { Corrections = new Dictionary<string, string> { ["w3"] = "agent", ["w5"] = "other" } } };
        var (editor, chat) = OpenReview(basis, proposed);
        Assert.True(editor.Apply(new EditOperation.Correct("w3", "first hand edit")));
        Assert.True(editor.Apply(new EditOperation.Correct("w3", "second hand edit")));
        Assert.True(editor.Apply(new EditOperation.Correct("w5", "unrelated hand edit")));
        var events = Assert.Single(chat.Turns).Turn.Events;

        Assert.Contains("A later edit", chat.HandUndoReason("turn", 0, events[0]));
        Assert.Null(chat.HandUndoReason("turn", 1, events[1]));
        chat.UndoHandEdit("turn", 0, events[0]);
        Assert.Equal("second hand edit", editor.Project.Edits.Corrections["w3"]);
        chat.UndoHandEdit("turn", 1, events[1]);
        Assert.Equal("first hand edit", editor.Project.Edits.Corrections["w3"]);
        Assert.Equal("unrelated hand edit", editor.Project.Edits.Corrections["w5"]);
        Assert.Equal([events[0], events[2]], Assert.Single(chat.Turns).Turn.Events);
        Assert.NotNull(chat.HandUndoReason("turn", 1, events[1]));
        Assert.Null(chat.HandUndoReason("turn", 0, events[0]));
        chat.UndoHandEdit("turn", 0, events[0]);
        Assert.Equal("agent", editor.Project.Edits.Corrections["w3"]);
        Assert.Equal(AgentChangeState.Applied, Assert.Single(Assert.Single(chat.Turns).Turn.Changes).State);
    }

    [Fact]
    public void ProposalOverlapIdentifiesTheActualLaterTranscriptEdit()
    {
        var basis = TimelineBasis("full");
        var (editor, chat) = OpenReview(basis, basis with { Edits = basis.Edits with { Corrections = new Dictionary<string, string> { ["w3"] = "agent" } } });
        Assert.True(editor.Apply(new EditOperation.Correct("w3", "mine")));
        var plan = AgentTurns.PlanUndo(editor.Project, "turn");
        Assert.Equal("Correct spelling", Assert.Single(plan.Dependants).UndoName);
        Assert.Empty(plan.ConflictingPaths);
        Assert.True(chat.UndoAction("turn").Confirmed);
        Assert.Contains("Correct spelling · Synthetic clip", chat.UndoAction("turn").Explanation);
        editor.Undo(); Assert.False(AgentTurns.PlanUndo(editor.Project, "turn").RequiresConfirmation);
        editor.Redo(); Assert.Single(AgentTurns.PlanUndo(editor.Project, "turn").Dependants);
    }

    [Fact]
    public void ProposalUndoNamesUnloggedConflictsInsteadOfShowingAnEmptyConfirmation()
    {
        var basis = TimelineBasis("full");
        var (editor, _) = OpenReview(basis, basis with { Edits = basis.Edits with { Corrections = new Dictionary<string, string> { ["w3"] = "agent" } } });
        var reopened = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project with
        { Edits = editor.Project.Edits with { Corrections = new Dictionary<string, string> { ["w3"] = "mine" } } }));
        var chat = new AgentChatViewModel(() => reopened, (_, _) => false);
        var action = chat.UndoAction("turn");
        Assert.True(action.Confirmed); Assert.Empty(action.Plan!.Dependants);
        Assert.Contains("corrections › w3", action.Explanation);
    }

    [Fact]
    public void ProposalUndoDoesNotUndoUnrelatedWordsInAnOverlappingManualRestore()
    {
        var basis = TimelineBasis("full");
        basis = basis with { Edits = basis.Edits with { CutWordIds = ["w3"] } };
        var (editor, chat) = OpenReview(basis, basis with { Edits = basis.Edits with { CutWordIds = ["w2", "w3"] } });
        editor.Select(editor.Index("w2")); editor.Select(editor.Index("w3"), extend: true); editor.CutSelection(restore: true);
        var action = chat.UndoAction("turn"); Assert.Contains("Restore selection", action.Explanation);
        chat.UndoReviewed(action.Plan!); Assert.Empty(editor.Project.Edits.CutWordIds);
        chat.Redo("turn", "change"); Assert.Equal(["w2"], editor.Project.Edits.CutWordIds);
    }

    [Fact]
    public async Task RunningTurnBlocksKeepFromCardAndStrip()
    {
        // A Find Clips suggestion outside the chat proposal: Rewrite and Export keep it first, so the running turn must not block it.
        var basis = Basis();
        var found = new ClipRange("found", "w1", "w3", "Found", ClipOrigin.Ai, null, null, false);
        var editor = new EditorViewModel(basis with { Edits = basis.Edits with { Clips = [.. basis.Edits.Clips, found] } });
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var first = true;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, cancellation) =>
        {
            if (first)
            {
                first = false;
                return new RawCompletion(null, new JsonObject { ["say"] = "A clip", ["done"] = true,
                    ["calls"] = new JsonArray(new JsonObject { ["tool"] = "propose_timeline",
                        ["args"] = new JsonObject { ["newClip"] = new JsonObject { ["kind"] = "stretch", ["title"] = "Copper" },
                            ["parts"] = new JsonArray(new JsonObject { ["startWord"] = 14, ["endWord"] = 16 }), ["reason"] = "Copper" } }) },
                    model, new StopKind.Complete(), null, null);
            }
            entered.SetResult();
            await release.Task.WaitAsync(cancellation);
            return Completion(model);
        });
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        var cancellation = TestContext.Current.CancellationToken;
        await chat.SendAsync("Make a clip", cancellation);
        var clip = Assert.Single(Assert.Single(chat.Turns).ClipCards);
        var shell = new ShellViewModel();
        shell.Update(editor, false, [], null);
        editor.PropertyChanged += (_, _) => shell.Update(editor, false, [], null);
        SidebarRow StripRow() => Assert.Single(shell.ClipStripRows, row => row.ClipId == clip.Id);

        var running = chat.SendAsync("Tell me about this clip", cancellation);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            Assert.True(chat.IsRunning);
            const string reason = "Stop the running turn to change this proposal.";
            Assert.Equal(reason, Assert.Single(chat.Turns[0].ClipCards).KeepReason);
            chat.KeepClip(clip.Id);
            var stripReason = StripRow().KeepReason;
            Assert.False(editor.Keep(clip.Id));
            Assert.Equal(reason, stripReason);
            Assert.EndsWith("Pending", Assert.Single(chat.Turns[0].ClipCards).Meta);
            Assert.Null(Assert.Single(shell.ClipStripRows, row => row.ClipId == found.Id).KeepReason);
            Assert.True(editor.Keep(found.Id));
        }
        finally
        {
            release.TrySetResult();
            await running;
        }
        Assert.Null(StripRow().KeepReason);
        Assert.Null(Assert.Single(chat.Turns[0].ClipCards).KeepReason);
        chat.KeepClip(clip.Id);
        Assert.EndsWith("Kept", Assert.Single(chat.Turns[0].ClipCards).Meta);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task KeepingOneCardLeavesItsSiblingPending(bool revised)
    {
        var editor = new EditorViewModel(Basis());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        static JsonObject Proposal(string title, int start) => new() { ["tool"] = "propose_timeline",
            ["args"] = new JsonObject { ["newClip"] = new JsonObject { ["kind"] = "stretch", ["title"] = title },
                ["parts"] = new JsonArray(new JsonObject { ["startWord"] = start, ["endWord"] = start + 2 }), ["reason"] = title } };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(new RawCompletion(null,
            new JsonObject { ["say"] = "Two clips", ["done"] = true, ["calls"] = new JsonArray(Proposal("Copper", 14), Proposal("Lantern", 9)) },
            model, new StopKind.Complete(), null, null)));
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        await chat.SendAsync("Make two clips", TestContext.Current.CancellationToken);
        var turn = Assert.Single(chat.Turns);
        if (revised)
        {
            var grouped = AgentTurns.Revise(editor.Project, editor.Project, turn.Turn.Id, "revision", "grouped", "Two clips", "Revise clips");
            Assert.True(editor.ReplaceChatProject(grouped, "Revise clips"));
            Assert.Single(Assert.Single(editor.Project.AgentThread!.Turns).Changes);
        }
        Assert.True(turn.Turn.IsPending);
        Assert.Equal(2, turn.ClipCards.Count);
        Assert.All(turn.ClipCards, card => { Assert.Null(card.KeepReason); Assert.EndsWith("Pending", card.Meta); });

        chat.KeepClip(turn.ClipCards[0].Id);

        var updated = Assert.Single(chat.Turns).ClipCards;
        Assert.EndsWith("Kept", updated[0].Meta);
        Assert.NotNull(updated[0].KeepReason);
        Assert.EndsWith("Pending", updated[1].Meta);
        Assert.Null(updated[1].KeepReason);
        Assert.Single(chat.ReviewChanges);
        editor.Undo();
        var undone = Assert.Single(chat.Turns).ClipCards;
        Assert.Equal(turn.ClipCards.Select(card => card.Meta), undone.Select(card => card.Meta));
        Assert.All(undone, card => Assert.Null(card.KeepReason));
        editor.Redo();
        var snapshot = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project));
        var reopened = new EditorViewModel(snapshot);
        var reopenedChat = new AgentChatViewModel(() => reopened.Project, reopened.ReplaceChatProject) { WorkspaceEditor = reopened };
        Assert.Equal([true, false], Assert.Single(reopenedChat.Turns).ClipCards.Select(card => card.Meta.EndsWith("Kept", StringComparison.Ordinal)));

        var proposalUndo = reopenedChat.UndoAction(turn.Turn.Id);
        Assert.False(proposalUndo.Confirmed);
        reopenedChat.UndoReviewed(Assert.IsType<AgentTurns.UndoPlan>(proposalUndo.Plan));

        Assert.Contains(reopened.Project.Edits.Clips, clip => clip.Id == turn.ClipCards[0].Id);
        Assert.DoesNotContain(reopened.Project.Edits.Clips, clip => clip.Id == turn.ClipCards[1].Id);
        Assert.Equal(0, reopenedChat.PendingCount);
    }

    [Fact]
    public async Task ClipCardsFollowTheLiveClipAfterAProposal()
    {
        var basis = Basis();
        var transcript = basis.Transcript!;
        var editor = new EditorViewModel(basis with { Transcript = transcript with
        {
            Words = transcript.Words.Select((word, index) => word with { Text = $"Lantern {index + 1}" }).ToArray()
        } });
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        editor.ExportStatesChanged += (_, _) => chat.Refresh();
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(new RawCompletion(null,
            new JsonObject { ["say"] = "A clip", ["done"] = true, ["calls"] = new JsonArray(new JsonObject { ["tool"] = "propose_timeline",
                ["args"] = new JsonObject { ["newClip"] = new JsonObject { ["kind"] = "stretch", ["title"] = "A clip" },
                    ["parts"] = new JsonArray(new JsonObject { ["startWord"] = 14, ["endWord"] = 16 }), ["reason"] = "Name the clip" } }) },
            model, new StopKind.Complete(), null, null)));
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        await chat.SendAsync("Name this clip", TestContext.Current.CancellationToken);
        var card = Assert.Single(Assert.Single(chat.Turns).ClipCards);
        Assert.EndsWith(" · A clip", card.Title);
        var shell = new ShellViewModel();
        shell.Update(editor, false, [], null);
        editor.Changed += (_, _) => shell.Update(editor, false, [], null);
        SidebarRow StripRow() => Assert.Single(shell.ClipStripRows, row => row.ClipId == card.Id);
        Assert.EndsWith("Pending", card.Meta);
        Assert.Equal("Pending", StripRow().StripStatus);
        Assert.Contains("Pending", StripRow().AccessibleName);
        Assert.True(StripRow().CanKeep);
        Assert.True(editor.Keep(card.Id));
        Assert.Equal("Kept", StripRow().StripStatus);
        Assert.False(StripRow().CanKeep);
        Assert.EndsWith("Kept", Assert.Single(Assert.Single(chat.Turns).ClipCards).Meta);
        Assert.Equal(0, chat.PendingCount);
        editor.Undo();
        Assert.Equal("Pending", StripRow().StripStatus);
        Assert.Null(Assert.Single(Assert.Single(chat.Turns).ClipCards).KeepReason);
        Assert.Contains("1 continuous part", card.Meta);
        Assert.Empty(card.Outline);
        Assert.Equal("Not checked", card.Verdict);
        var focus = 0;
        chat.ComposerFocusRequested += () => focus++;
        chat.AskAboutClip(card.Id);
        Assert.Equal(card.Id, Assert.Single(chat.Attachments).ClipId);
        Assert.Equal(1, focus);
        editor.SetScope(null);
        chat.SetBefore(true);
        Assert.True(chat.ComparingBefore);
        var proposed = RenderCallerInputs.PlacementPlan(editor.Project, card.Id);
        var size = new PixelSize(640, 360);
        await using var preview = new DemoPreviewEngine();
        var token = TestContext.Current.CancellationToken;
        EditPlan? loaded = null;
        Task LoadPreview()
        {
            var project = chat.PreviewProject();
            var duration = project.Media.Source.DurationSeconds;
            loaded = RenderCallerInputs.PlacementPlan(project, project.Edits.ActiveClipId);
            return preview.LoadAsync(new(new("synthetic", duration, null, null, size, null, null, false, 0, -1, 0),
                loaded, null, new(size, 30, 1_000_000)), null, token);
        }
        await LoadPreview();
        Assert.NotEqual(proposed.Duration, loaded!.Duration);
        var canInstall = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        Task? playback = null;
        chat.ClipPlayRequested += id => playback = chat.PlayClipAsync(id, () => { }, clip => editor.SetScope(clip),
            async () => { await canInstall.Task; await LoadPreview(); }, () => true, play => play(preview, token));
        chat.PlayClip(card.Id);
        Assert.NotNull(playback);
        Assert.False(playback.IsCompleted);
        Assert.False(preview.Position.IsPlaying);
        canInstall.SetResult();
        await playback;
        Assert.Equal(card.Id, editor.State?.ActiveClipId);
        Assert.True(preview.Position.IsPlaying);
        Assert.Equal(proposed.Duration, loaded!.Duration);
        Assert.InRange(preview.Position.SourceTime, proposed.SourceTime(0), proposed.SourceTime(0) + 0.25);
        Assert.False(chat.ComparingBefore);
        await preview.PauseAsync(token);
        var viewerVisible = false;
        await chat.PlayClipAsync(card.Id, () => viewerVisible = true, id => editor.SetScope(id), LoadPreview, () => true, play =>
        {
            Assert.True(viewerVisible, "The viewer must be revealed before playback.");
            return play(preview, token);
        });
        var verdicts = new (ClipListenThroughVerdict Verdict, string Line)[]
        {
            (new(true, null), "Holds together ✓"),
            (new(false, "Missing a setup."), "Doesn’t hold together: Missing a setup."),
            (new(false) { NotChecked = ClipListenThroughVerdict.SkipReason.Unavailable }, "Check unavailable"),
            (new(false) { NotChecked = ClipListenThroughVerdict.SkipReason.Metered }, "Not checked: the connector is billed per request")
        };
        foreach (var (verdict, line) in verdicts)
        {
            var live = editor.Project;
            Assert.True(editor.ReplaceProject(live with { Edits = live.Edits with
            {
                Clips = live.Edits.Clips.Select(clip => clip.Id == card.Id ? clip with { ListenThrough = verdict } : clip).ToArray()
            } }, "Listen-through"));
            var updated = Assert.Single(Assert.Single(chat.Turns).ClipCards);
            Assert.Equal(card.Id, updated.Id);
            Assert.Equal(line, updated.Verdict);
            if (verdict.HasProblems) Assert.EndsWith("Not holding together", updated.Meta);
        }
        Assert.True(editor.ApplyBatch([new EditOperation.UpdateClip(card.Id, 13, 16)]));
        Assert.Equal("Not checked", Assert.Single(Assert.Single(chat.Turns).ClipCards).Verdict);
        Assert.True(editor.ApplyBatch([new EditOperation.SetClipSelected(card.Id, false)]));
        Assert.EndsWith("Pending", Assert.Single(Assert.Single(chat.Turns).ClipCards).Meta);
        chat.KeepClip(card.Id);
        Assert.EndsWith("Kept", Assert.Single(Assert.Single(chat.Turns).ClipCards).Meta);
        var kept = editor.Project;
        var target = new ExportTarget.Clip(card.Id);
        editor.SetExportRecords([new(kept.Id, card.Id, kept.ModifiedAt, ExportFingerprint.For(kept, target), kept.Captions.StyleId,
            kept.Export.Aspect, Path.Combine(Path.GetTempPath(), "synthetic-clip.mp4"))]);
        Assert.EndsWith("Exported", Assert.Single(Assert.Single(chat.Turns).ClipCards).Meta);
        chat.UndoClip(card.Id);
        var removed = Assert.Single(Assert.Single(chat.Turns).ClipCards);
        Assert.Equal(card.Id, removed.Id);
        Assert.Equal("A clip", removed.Title);
        Assert.Equal("A clip, removed", removed.SpokenLabel);
        Assert.Equal("This clip was removed.", removed.ActionReason);
        var reopened = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project));
        var reopenedEditor = new EditorViewModel(reopened);
        var reopenedChat = new AgentChatViewModel(() => reopenedEditor.Project, reopenedEditor.ReplaceChatProject) { WorkspaceEditor = reopenedEditor };
        Assert.Equal(card.Id, Assert.Single(Assert.Single(reopenedChat.Turns).ClipCards).Id);
        editor.Undo();
        var restored = Assert.Single(Assert.Single(chat.Turns).ClipCards);
        Assert.Equal(card.Id, restored.Id);
        Assert.Null(restored.ActionReason);
        Assert.EndsWith("Exported", restored.Meta);
    }

    [Fact]
    public void FindClipsRecordsAStoryWithoutSendingChat()
    {
        var basis = Basis();
        var transcript = basis.Transcript!;
        var words = transcript.Words.Select((word, index) => word with { Text = $"Lantern {index + 1}" }).ToArray();
        var editor = new EditorViewModel(basis with { Transcript = transcript with { Words = words } });
        var clip = new AiClip("Lantern keeper", "One short story", 8, words[9].Id, words[15].Id,
            [new(words[9].Id, words[10].Id), new(words[14].Id, words[15].Id)]);
        var added = Assert.Single(editor.AddAiResult(new("lantern-run", basis.ModifiedAt, "fixture", "fixture", ClipPreset.Best,
            null, transcript.Language, new string('a', 64), [clip]), [StoryClipKind.Story]));
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        var turn = Assert.Single(chat.Turns);
        var card = Assert.Single(turn.ClipCards);
        Assert.Equal("Find Clips", turn.Turn.Request.Text);
        Assert.Equal(added, card.Id);
        Assert.EndsWith("2 parts · Pending", card.Meta);
        Assert.Collection(card.Outline, first => Assert.StartsWith("Part 1 · ", first), second => Assert.StartsWith("Part 2 · ", second));
    }

    [Fact]
    public async Task ProposalArrivalCannotBeRewoundByAnEarlierKeepOrRedo()
    {
        var editor = new EditorViewModel(Basis());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Changed += (_, _) => chat.UpdateProject();
        var title = "Proposal A";
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(new RawCompletion(null,
            new JsonObject { ["say"] = title, ["done"] = true, ["calls"] = new JsonArray(new JsonObject { ["tool"] = "propose_timeline",
                ["args"] = new JsonObject { ["clipId"] = "clip-2f1c", ["title"] = title, ["reason"] = "Name the clip" } }) }, model, new StopKind.Complete(), null, null)));
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        await chat.SendAsync(title, TestContext.Current.CancellationToken); chat.KeepPending();
        Assert.Equal(AgentTurnState.Kept, Assert.Single(chat.Turns).Turn.State);
        title = "Proposal B"; await chat.SendAsync(title, TestContext.Current.CancellationToken);
        Assert.Equal(title, editor.Project.Edits.Clips[0].Title);
        editor.Undo();
        Assert.Equal(title, editor.Project.Edits.Clips[0].Title);
        Assert.Equal([AgentTurnState.Pending, AgentTurnState.Pending], chat.Turns.Select(row => row.Turn.State));
        editor.Redo();
        Assert.Equal([AgentTurnState.Kept, AgentTurnState.Pending], chat.Turns.Select(row => row.Turn.State));
        chat.KeepPending(); editor.Undo(); Assert.Equal(1, chat.PendingCount);
        editor.Redo(); Assert.Equal(0, chat.PendingCount);
        editor.Undo(); title = "Proposal C"; await chat.SendAsync(title, TestContext.Current.CancellationToken);
        Assert.True(editor.CanRedo); editor.Redo(); Assert.Equal(title, editor.Project.Edits.Clips[0].Title);
        Assert.Equal([AgentTurnState.Kept, AgentTurnState.Kept, AgentTurnState.Pending], chat.Turns.Select(row => row.Turn.State));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task TextReplyPreservesManualHistoryAndTheNewTurn(bool review)
    {
        var basis = TimelineBasis("full");
        var editor = new EditorViewModel(basis);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Changed += (_, _) => chat.UpdateProject();
        if (review)
        {
            var after = basis with { Edits = basis.Edits with { CutWordIds = ["w2"] } };
            var change = AgentTurns.Change(basis, after, "change", "Cut word", "Cut word")!;
            Assert.True(editor.ReplaceChatProject(AgentTurns.Record(Turn() with { Changes = [change] }, after, "thread"), "Chat proposal"));
            chat.KeepPending();
        }
        else { editor.Select(editor.Index("w2")); editor.CutSelection(); }
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, cancellation) =>
        {
            entered.SetResult(); await release.Task.WaitAsync(cancellation); return Completion(model);
        });
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        var ct = TestContext.Current.CancellationToken;
        var send = chat.SendAsync("What is in this clip?", ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.True(editor.CanUndo); editor.Undo(); Assert.True(editor.CanRedo);
            Assert.Equal(AgentTurnState.Running, chat.Turns[^1].Turn.State);
            if (review) Assert.Equal(AgentTurnState.Pending, chat.Turns[0].Turn.State);
            else Assert.DoesNotContain("w2", editor.Project.Edits.CutWordIds);
        }
        finally { release.SetResult(); await send.WaitAsync(TimeSpan.FromSeconds(5), ct); }
        Assert.True(editor.CanRedo); editor.Redo(); Assert.Contains("w2", editor.Project.Edits.CutWordIds);
        var reply = chat.Turns[^1].Turn;
        Assert.Equal("Ready", reply.Summary); Assert.Equal(AgentTurnState.Kept, reply.State);
        if (review) Assert.Equal(AgentTurnState.Kept, chat.Turns[0].Turn.State);
        editor.Undo(); Assert.Equal(review ? 2 : 1, chat.Turns.Count);
        Assert.Equal(reply, chat.Turns[^1].Turn); ProjectSerialization.Validate(editor.Project);
    }

    [Fact]
    public async Task UndoKeepRestoresThePendingCheckpointAfterKeptRetentionPrunesIt()
    {
        var basis = TimelineBasis("full");
        var (editor, chat) = OpenReview(basis, basis with { Edits = basis.Edits with { CutWordIds = ["w2"] } });
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(Completion(model)));
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        var ct = TestContext.Current.CancellationToken;
        for (var index = 1; index < 30; index++) await chat.SendAsync($"Question {index}", ct);
        chat.KeepPending(); await chat.SendAsync("Final question", ct);
        var replies = chat.Turns.Skip(1).Select(row => row.Turn.Id).ToArray();
        Assert.Equal(30, replies.Length);
        Assert.Empty(Assert.Single(chat.Turns[0].Turn.Changes).Patch);
        editor.Undo(); Assert.True(chat.Turns[0].Turn.IsPending);
        Assert.Null(chat.UndoAction("turn").Reason);
        chat.SetBefore(true); Assert.True(chat.ComparingBefore); Assert.Empty(chat.PreviewProject().Edits.CutWordIds);
        chat.SetBefore(false); editor.Redo(); Assert.False(chat.Turns[0].Turn.IsPending);
        Assert.Empty(Assert.Single(chat.Turns[0].Turn.Changes).Patch);
        editor.Undo(); chat.UndoReviewed(Assert.IsType<AgentTurns.UndoPlan>(chat.UndoAction("turn").Plan));
        Assert.Empty(editor.Project.Edits.CutWordIds);
        Assert.Equal(replies, chat.Turns.Skip(1).Select(row => row.Turn.Id));
        ProjectSerialization.Validate(editor.Project);
    }

    [Theory]
    [InlineData("single")]
    [InlineData("selective")]
    [InlineData("all")]
    public void UndoKeepCannotEvictALaterReplyToReopenAMissingProposal(string keep)
    {
        var basis = TimelineBasis("full");
        var (editor, chat) = OpenReview(basis, basis with { Edits = basis.Edits with { CutWordIds = ["w2"] } });
        var seeded = editor.Project;
        if (keep != "single")
        {
            var second = seeded with { Captions = seeded.Captions with { StyleId = "off" } };
            var change = AgentTurns.Change(seeded, second, "style", "Captions", "Caption style")!;
            seeded = AgentTurns.Record(Turn() with { Id = "second", Changes = [change] }, second, "thread");
        }
        var reply = Turn() with { State = AgentTurnState.Kept, Summary = "Text only" };
        for (var index = seeded.AgentThread!.Turns.Count; index < 200; index++)
            seeded = AgentTurns.Record(reply with { Id = $"reply-{index}" }, seeded, "thread");
        Assert.True(editor.ReplaceChatProject(seeded, "Chat update"));
        if (keep == "selective") chat.Keep("turn"); else chat.KeepPending();
        var keepAction = keep == "all" ? "Keep all turns" : "Keep turn";
        Assert.Equal(keepAction, editor.UndoActionName);
        Assert.True(editor.ReplaceProject(editor.Project with { Captions = editor.Project.Captions with { StyleId = "karaoke" } }, "Manual captions"));
        editor.Undo();
        Assert.True(editor.ReplaceChatProject(AgentTurns.Record(reply with { Id = "last-reply" }, editor.Project, "thread"), "Chat update"));
        var full = editor.Project;
        Assert.Equal(seeded.AgentThread!.Turns.Skip(1).Select(turn => turn.Id).Append("last-reply"), full.AgentThread!.Turns.Select(turn => turn.Id));

        editor.Undo();

        // Without a chat, the warning opens the editor's own restore InfoBar, never its notice (r23 C1).
        Assert.True(editor.ShowsRestoreWarning);
        Assert.Equal("There isn’t room to restore this proposal’s undo history. Your chat and edits are unchanged.", editor.RestoreWarningText);
        Assert.Equal("", editor.Notice);
        Assert.Same(full, editor.Project);
        Assert.Equal(keepAction, editor.UndoActionName);
        Assert.Equal("Manual captions", editor.RedoActionName);
        editor.Redo(); Assert.Equal("karaoke", editor.Project.Captions.StyleId);
        Assert.Equal(keep == "selective" ? 1 : 0, chat.PendingCount);
        ProjectSerialization.Validate(editor.Project);
    }

    [Fact]
    public void UndoKeepCanReinsertAMissingCheckpointInOrderWhenTheLiveThreadHasRoom()
    {
        var reply = Turn() with { State = AgentTurnState.Kept, Summary = "Text only" };
        var basis = AgentTurns.Record(reply with { Id = "older" }, TimelineBasis("full"), "thread");
        var (editor, chat) = OpenReview(basis, basis with { Edits = basis.Edits with { CutWordIds = ["w2"] } });
        var pending = editor.Project.AgentThread!.Turns[^1];
        chat.KeepPending();
        var withoutProposal = editor.Project with { AgentThread = basis.AgentThread };
        Assert.True(editor.ReplaceChatProject(AgentTurns.Record(reply with { Id = "later" }, withoutProposal, "thread"), "Chat update"));

        editor.Undo();
        Assert.Equal(["older", "turn", "later"], chat.Turns.Select(row => row.Turn.Id));
        Assert.Equal(pending, chat.Turns[1].Turn);
        Assert.Null(chat.UndoAction("turn").Reason);
        Assert.True(editor.ReplaceChatProject(AgentTurns.Record(reply with { Id = "latest" }, editor.Project, "thread"), "Chat update"));
        editor.Redo();
        Assert.Equal(["older", "later", "latest"], chat.Turns.Select(row => row.Turn.Id));
        Assert.Equal(0, chat.PendingCount);
        Assert.True(editor.ReplaceChatProject(AgentTurns.Record(reply with { Id = "another" }, editor.Project, "thread"), "Chat update"));
        editor.Undo(); Assert.Equal(pending, chat.Turns[1].Turn);
        Assert.Equal(["older", "turn", "later", "latest", "another"], chat.Turns.Select(row => row.Turn.Id));
        ProjectSerialization.Validate(editor.Project);
    }

    [Theory]
    [InlineData("sound", TimelineItemType.Effect, TimelineLane.S1)]
    [InlineData("music", TimelineItemType.Music, TimelineLane.M1)]
    public void ProposalPlayLocatesRemovedTimelineItemInItsOwnScope(string fixture, TimelineItemType type, TimelineLane lane)
    {
        var basis = TimelineBasis(fixture);
        var (editor, chat) = OpenReview(basis, basis with { ClipEffects = [], Music = [] });
        editor.SetScope(null);
        var entry = Assert.Single(chat.ReviewChanges);
        var requested = false;
        chat.ReviewRequested += (change, play) =>
        {
            requested = true; Assert.True(play);
            var (scope, focus) = change.Focus(editor.Project);
            Assert.Equal("clip-main", scope); Assert.Equal(2, focus!.Source);
            editor.SetScope(scope);
            var plan = RenderCallerInputs.PlacementPlan(editor.Project, scope);
            var timeline = RenderCallerInputs.Timeline(editor.Project, scope);
            Assert.Equal(2, ProposalGhost.SeekTime(focus, focus.Source, timeline, false));
            Assert.Equal(.75, ProposalGhost.SeekTime(focus, focus.Source, timeline, true));
            foreach (var axis in new[] { TimelineAxis.Edited, TimelineAxis.Source })
            {
                var layout = TimelineItems.Layout(editor.Project, plan, scope, axis);
                var ghost = Assert.Single(change.Ghosts(editor.Project, scope, axis, plan, layout));
                Assert.Equal(new(type, fixture), ghost.Item); Assert.Equal(lane, ghost.Lane); Assert.Equal(new TimeRange(2, 3), ghost.Range);
            }
        };
        chat.Review(entry, true); Assert.True(requested);
    }

    [Fact]
    public void ProposalRemovingLastStoryPartCanPlayItsFormerSourceOnFullTake()
    {
        var basis = TimelineBasis("story");
        var clip = Assert.Single(basis.Edits.Clips);
        var removal = Assert.IsType<RecordingEditResult.Applied>(RecordingEdits.Apply(new RecordingEdit.RemovePart(clip.Id, "second"), basis));
        var (editor, chat) = OpenReview(basis, removal.Project);
        var (scope, focus) = Assert.Single(chat.ReviewChanges).Focus(editor.Project);
        Assert.Null(scope); Assert.True(focus!.Historical);
        Assert.Equal(new(TimelineItemType.Part, "second"), focus.Item); Assert.Equal(4, focus.Source);
        Assert.Equal(2.75, ProposalGhost.SeekTime(focus, focus.Source, RenderCallerInputs.Timeline(editor.Project, scope), true));
    }

    [Fact]
    public void ProposalHideRestoresProposedPlaybackEvenFromAnAlreadyWideLayout()
    {
        var basis = TimelineBasis("full");
        var (editor, chat) = OpenReview(basis, basis with { Edits = basis.Edits with { CutWordIds = ["w2"] } });
        Assert.False(chat.SetLayout(true, false, true)); chat.SetBefore(true);
        Assert.Empty(chat.PreviewProject().Edits.CutWordIds);
        Assert.True(chat.SetLayout(false, false, false));
        Assert.False(chat.ComparingBefore); Assert.Same(editor.Project, chat.PreviewProject());
        Assert.False(chat.SetLayout(false, false, false)); Assert.False(chat.SetLayout(true, true, true));
        Assert.True(chat.Compact); Assert.False(chat.ComparingBefore);
    }

    [Fact]
    public void HidingOnlyTheViewerRestoresProposedWithoutChangingCompactChat()
    {
        var basis = TimelineBasis("full");
        var (editor, chat) = OpenReview(basis, basis with { Edits = basis.Edits with { CutWordIds = ["w2"] } });
        chat.SetLayout(true, true, true); chat.SetBefore(true);
        Assert.True(chat.SetLayout(true, true, viewerVisible: false));
        Assert.True(chat.Compact); Assert.False(chat.ComparingBefore); Assert.Same(editor.Project, chat.PreviewProject());
        Assert.False(chat.SetLayout(true, true, true)); Assert.False(chat.ComparingBefore);
        chat.SetLayout(false, false, true); chat.SetBefore(true);
        Assert.False(chat.SetLayout(false, true, true)); Assert.True(chat.ComparingBefore);
    }

    [Fact]
    public async Task PublishesToolActivityBeforeAndAfterARefusal()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = Basis();
        var start = DateTimeOffset.UnixEpoch;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(model, done: false) with { Object = new JsonObject
            {
                ["say"] = "Working", ["done"] = false, ["calls"] = new JsonArray(new JsonObject
                { ["tool"] = "propose_timeline", ["args"] = new JsonObject { ["clipId"] = "missing" } }),
            } }),
            async (_, model, cancellation) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellation);
                return Completion(model) with { Object = new JsonObject
                {
                    ["say"] = "Ready", ["done"] = true, ["calls"] = new JsonArray(new JsonObject
                    { ["tool"] = "read_transcript", ["args"] = new JsonObject() }),
                } };
            },
            (_, model, _) => Task.FromResult(Completion(model)),
        });
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        chat.AttachSession(new(project, FixtureLoader.SharedRoot, connector, "fixture", now: () => start), FixtureLoader.SharedRoot);
        var announced = new List<AgentChatAnnouncement>();
        chat.Announced += (_, line) => { if (line.Activity == "chat.step") announced.Add(line); };
        var sending = chat.SendAsync("Read my edit", ct: ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.True(chat.StopAvailable);
            Assert.Equal(TimeSpan.FromSeconds(7), chat.ElapsedTime(start.AddSeconds(7)));
            var header = Assert.IsType<AgentWorkingHeader>(chat.WorkingHeader(start.AddSeconds(7), reduceMotion: false));
            Assert.Equal("Working · 0:07", header.Title);
            Assert.Equal("Working, 7 seconds", header.SpokenLabel);
            Assert.Null(header.Thought);
            Assert.True(header.Animates);
            Assert.False(chat.WorkingHeader(start.AddSeconds(7), reduceMotion: true)!.Animates);
            chat.SetLayout(false, false, true);
            Assert.Null(chat.WorkingHeader(start.AddSeconds(8), reduceMotion: false));
            chat.SetLayout(true, false, true);
            Assert.Equal("Working · 0:09", chat.WorkingHeader(start.AddSeconds(9), reduceMotion: false)?.Title);
            Assert.Equal("propose_timeline", Assert.Single(chat.Activity.FinishedSteps).Step.LabelKey);
        }
        finally { release.TrySetResult(); }
        await sending;
        Assert.False(chat.StopAvailable);
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(chat.Activity.State);
        Assert.Equal(new[] { "propose_timeline", "read_transcript" }, chat.Activity.FinishedSteps.Select(step => step.Step.LabelKey));
        Assert.Equal("2 steps · 0:00", chat.FoldedActivitySummary);
        Assert.Null(chat.WorkingHeader(start, reduceMotion: false));
        Assert.Equal(chat.FoldedActivitySummary, Assert.Single(chat.Turns).FoldedStepsLabel);
        Assert.Equal(new[] { "Waiting for the agent", "Proposing the edit", "Waiting for the agent", "Reading the transcript" }, announced.Select(line => line.Text));
        Assert.All(announced, line => Assert.True(line.Queue));
        var firstTurn = Assert.Single(chat.Turns);
        await chat.SendAsync("Look again", ct: ct);
        Assert.Equal(2, chat.Turns.Count);
        Assert.Empty(chat.Turns[0].VisibleSteps);
        Assert.Equal(firstTurn.FoldedSteps, chat.Turns[0].FoldedSteps);
        Assert.Equal(firstTurn.FoldedStepsLabel, chat.Turns[0].FoldedStepsLabel);
    }

    [Fact]
    public void PresentsParallelWorkerStateWithoutAnnouncingEveryTick()
    {
        var chat = new AgentChatViewModel(Basis, (_, _) => true);
        var start = DateTimeOffset.UnixEpoch;
        chat.UpdateWorkerActivity([
            new("waiting-clip", 1, AgentChatActivity.WorkerState.WaitingForRateLimit, start, RetryAt: start.AddSeconds(14)),
            new("failed-clip", 2, AgentChatActivity.WorkerState.Failed, start, EndedAt: start.AddSeconds(3)),
        ]);

        var header = Assert.IsType<AgentWorkingHeader>(chat.WorkingHeader(start.AddSeconds(4), reduceMotion: true));
        Assert.Equal("2 agents in this turn", header.AgentCount);
        Assert.Equal(new[] { "Waiting for Claude (rate limited) · retry in 0:10", "Failed" }, header.Workers.Select(worker => worker.State));
        Assert.Equal(new[] { "0:04", "0:03" }, header.Workers.Select(worker => worker.Elapsed));
        Assert.Equal("Clip 2, Failed, 3 seconds", header.Workers[1].SpokenLabel);
        Assert.Equal("waiting-clip", Assert.Single(chat.ActiveWorkerClipIds));
        var update = Assert.IsType<AgentWorkingHeader>(chat.WorkingHeader(start.AddSeconds(5), reduceMotion: true));
        Assert.EndsWith("0:09", update.Workers[0].State);
        Assert.Equal(header.Workers.Select(worker => worker.Announcement), update.Workers.Select(worker => worker.Announcement));
        chat.UpdateWorkerActivity([
            new("waiting-clip", 1, AgentChatActivity.WorkerState.Failed, start, EndedAt: start.AddSeconds(6)),
            new("failed-clip", 2, AgentChatActivity.WorkerState.Failed, start, EndedAt: start.AddSeconds(3)),
        ]);
        var terminal = Assert.IsType<AgentWorkingHeader>(chat.WorkingHeader(start.AddSeconds(20), reduceMotion: false));
        Assert.Null(terminal.Title);
        Assert.False(terminal.Animates);
        Assert.Equal(new[] { "Failed", "Failed" }, terminal.Workers.Select(worker => worker.State));
        Assert.Equal(new[] { "0:06", "0:03" }, terminal.Workers.Select(worker => worker.Elapsed));
    }

    [Fact]
    public async Task StreamsThinkingInTheWorkingHeaderAndClearsItOnCompletion()
    {
        var ct = TestContext.Current.CancellationToken;
        var project = Basis();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, cancellation) =>
        {
            if (request.OnThought is { } publish) await publish("  Checking the opening sentence  ");
            entered.SetResult();
            await release.Task.WaitAsync(cancellation);
            return Completion(model);
        });
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        chat.AttachSession(new(project, FixtureLoader.SharedRoot, connector, "fixture"), FixtureLoader.SharedRoot);
        var start = DateTimeOffset.UtcNow.AddSeconds(-5);
        AgentChatActivity.Worker[] batch =
        [
            new("done-clip", 1, AgentChatActivity.WorkerState.Done, start, EndedAt: start.AddSeconds(1)),
            new("failed-clip", 2, AgentChatActivity.WorkerState.Failed, start, EndedAt: start.AddSeconds(2)),
        ];
        chat.UpdateWorkerActivity(batch);
        Assert.Equal(["Done", "Failed"], chat.WorkingHeader(DateTimeOffset.UtcNow, reduceMotion: true)?.Workers.Select(worker => worker.State));
        var sending = chat.SendAsync("Check this cut", ct: ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Equal("Checking the opening sentence", chat.WorkingHeader(DateTimeOffset.UtcNow, reduceMotion: true)?.Thought);
            Assert.Equal("Waiting for the agent", chat.WorkingHeader(DateTimeOffset.UtcNow, reduceMotion: true)?.Step);
            Assert.Empty(Assert.IsType<AgentWorkingHeader>(chat.WorkingHeader(DateTimeOffset.UtcNow, reduceMotion: true)).Workers);
        }
        finally { release.TrySetResult(); }
        await sending;
        Assert.Empty(chat.Activity.ThoughtSummary);
        Assert.Null(chat.WorkingHeader(DateTimeOffset.UtcNow, reduceMotion: true));
        chat.UpdateWorkerActivity([]);
        chat.UpdateWorkerActivity(batch);
        Assert.Equal(2, chat.WorkingHeader(DateTimeOffset.UtcNow, reduceMotion: true)?.Workers.Count);
    }

    [Fact]
    public void InvalidDefaultStyleKitShowsReadErrorOnTheCard()
    {
        var (editor, _) = AskClaudeAppTests.Open();
        var directory = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        try
        {
            var library = new StyleKitLibrary(directory);
            library.Migrate(new ClipStyle("mine", "off", "auto", 30, ["9:16"], "off", new Dictionary<string, ClipCaptionPick>()));
            var file = Path.Combine(directory, "kits", $"{StyleKit.MigrationId}.json");
            var invalid = JsonNode.Parse(File.ReadAllText(file))!;
            invalid["clipStyle"]!["maxLengthSec"] = 4;
            File.WriteAllText(file, invalid.ToJsonString());
            var state = editor.ReadStyleKitsForCard(() => library);
            Assert.Null(state.Default);
            Assert.Null(state.Latest);
            Assert.Equal("Couldn't read the style kit: clipStyle.maxLengthSec.", state.Error);
        }
        finally { if (Directory.Exists(directory)) Directory.Delete(directory, recursive: true); }
    }

    [Fact]
    public async Task SavingEffectRefreshesAppliedKitImmediately()
    {
        var source = Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI");
        Assert.Contains("StyleKitSettingsModel.Delete(library, current.Id)", File.ReadAllText(Path.Combine(source, "SettingsWindow.StyleKits.cs")));
        var chatView = File.ReadAllText(Path.Combine(source, "Controls/AgentChatView.xaml.cs"));
        Assert.Contains("StyleKitSettingsModel.KitDeleted += RefreshSaveReason", chatView);
        Assert.Contains("StyleKitSettingsModel.KitDeleted -= RefreshSaveReason", chatView);
        var (editor, chat) = await OpenEffectChatAsync([EffectProposal("motionTitle", "text", "Copper lantern")]);
        var directory = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        try
        {
            var library = new StyleKitLibrary(directory);
            library.Migrate(new ClipStyle("mine", "off", "auto", 30, ["9:16"], "off", new Dictionary<string, ClipCaptionPick>()));
            var snapshot = Assert.IsType<StyleKit>(library.Kit(StyleKit.MigrationId));
            var project = editor.Project with { StyleKit = snapshot };
            StyleKit? update = null;
            var saving = new AgentChatViewModel(() => project, (_, _) => false)
            {
                OpenStyleKits = () => library,
                StyleKitSaved = () =>
                {
                    var stored = library.Kit(snapshot.Id);
                    update = stored?.IsNewerThan(snapshot) == true ? stored : null;
                }
            };
            Assert.False(library.Kit(snapshot.Id)!.IsNewerThan(snapshot));
            var overlay = Assert.Single(Assert.Single(chat.Turns).EffectCards);
            Assert.Equal("Saved to My style", saving.SaveToStyleKit(overlay));
            Assert.Equal(snapshot.Version + 1, update?.Version);
            Assert.Equal(snapshot.Version, project.StyleKit?.Version);
        }
        finally { if (Directory.Exists(directory)) Directory.Delete(directory, recursive: true); }
    }

    [Fact]
    public async Task EffectCardsFollowScriptedTimelineProposals()
    {
        var (editor, chat) = await OpenEffectChatAsync([
            EffectProposal("motionTitle", "text", "Copper lantern"), EffectProposal("zoom", "scale", 1.2)]);
        Assert.Single(editor.Project.ClipEffects);
        Assert.Single(editor.Project.MotionCues);
        var cards = Assert.Single(chat.Turns).EffectCards;
        Assert.Equal(["Overlay text", "Zoom"], cards.Select(card => card.Title).Order());
        Assert.All(cards, card => { Assert.Equal(AgentEffectCardState.Preview, card.State); Assert.True(card.Start < card.End); });
        Assert.Equal("Copper lantern", cards.Single(card => card.Title == "Overlay text").Effect?.Text);
        var directory = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        try
        {
            var library = new StyleKitLibrary(directory);
            library.Migrate(new ClipStyle("mine", "off", "auto", 30, ["9:16"], "off", new Dictionary<string, ClipCaptionPick>()));
            var projectBeforeSaving = editor.Project;
            var saving = new AgentChatViewModel(() => editor.Project, (_, _) => false) { OpenStyleKits = () => library };
            Assert.Equal("Saved to My style", saving.SaveToStyleKit(cards.Single(card => card.Title == "Overlay text")));
            var saved = Assert.IsType<StyleKit>(library.Kit(StyleKit.MigrationId));
            Assert.Equal(2, saved.Version);
            Assert.Contains(saved.EffectTemplates!.Values, part => part.GetProperty("text").GetString() == "Copper lantern");
            Assert.Same(projectBeforeSaving, editor.Project);
            var secondary = saved with { Id = "evening" };
            library.Save(secondary);
            var useKit = new AgentChatViewModel(() => editor.Project with { StyleKit = secondary }, (_, _) => false) { OpenStyleKits = () => library };
            var overlay = cards.Single(card => card.Title == "Overlay text");
            Assert.Null(useKit.StyleKitSaveReason(overlay));
            string? observedReason = null;
            void ObserveDeletion(string id)
            {
                if (id == secondary.Id) observedReason = useKit.StyleKitSaveReason(overlay);
            }
            StyleKitSettingsModel.KitDeleted += ObserveDeletion;
            try { StyleKitSettingsModel.Delete(library, secondary.Id); }
            finally { StyleKitSettingsModel.KitDeleted -= ObserveDeletion; }
            Assert.Equal("Your style kit was deleted. Pick a kit to save to.", observedReason);
            Assert.NotNull(StyleKit.EffectPart(overlay));
            Assert.Equal("Your style kit was deleted. Pick a kit to save to.", useKit.StyleKitSaveReason(overlay));
            Assert.Equal(useKit.StyleKitSaveReason(overlay), useKit.SaveToStyleKit(overlay));
        }
        finally { if (Directory.Exists(directory)) Directory.Delete(directory, recursive: true); }
    }

    [Fact]
    public async Task ExternallyEditedEffectCardIsChanged()
    {
        var (editor, chat) = await OpenEffectChatAsync([EffectProposal("motionTitle", "text", "Copper lantern")]);
        var proposed = Assert.Single(Assert.Single(chat.Turns).EffectCards);
        var wire = JsonNode.Parse(Assert.Single(editor.Project.ClipEffects).GetRawText())!.AsObject();
        wire["text"] = "Silver lantern";
        Assert.True(editor.ReplaceProject(editor.Project with { ClipEffects = [JsonSerializer.SerializeToElement(wire)] }, "Edit text by hand"));
        chat.Refresh();
        Assert.Equal("Changed", Assert.Single(Assert.Single(chat.Turns).EffectCards).State.ToString());
        Assert.Throws<AgentTurnException>(() => AgentTurns.KeepEffect(editor.Project, proposed));
        Assert.Throws<AgentTurnException>(() => AgentTurns.UndoEffects(editor.Project, [proposed]));
        Assert.Null(AgentEffectCard.Actionable(editor.Project, proposed));
    }

    [Fact]
    public async Task ExternallyRemovedEffectCardIsNotUndone()
    {
        var (editor, chat) = await OpenEffectChatAsync([EffectProposal("motionTitle", "text", "Copper lantern")]);
        var proposed = Assert.Single(Assert.Single(chat.Turns).EffectCards);
        Assert.True(editor.ReplaceProject(editor.Project with { ClipEffects = [] }, "Remove text by hand"));
        chat.Refresh();
        Assert.Equal("Removed", Assert.Single(Assert.Single(chat.Turns).EffectCards).State.ToString());
        Assert.Throws<AgentTurnException>(() => AgentTurns.KeepEffect(editor.Project, proposed));
        Assert.Throws<AgentTurnException>(() => AgentTurns.UndoEffects(editor.Project, [proposed]));
        Assert.Null(AgentEffectCard.Actionable(editor.Project, proposed));
    }

    [Fact]
    public async Task EffectCardActionsKeepAndUndoOnlyTheirOwnEffect()
    {
        var (editor, chat) = await OpenEffectChatAsync([
            EffectProposal("motionTitle", "text", "Copper lantern"), EffectProposal("zoom", "scale", 1.2)]);
        var cards = Assert.Single(chat.Turns).EffectCards;
        var title = cards.Single(card => card.Title == "Overlay text");
        chat.KeepEffect(title);
        cards = Assert.Single(chat.Turns).EffectCards;
        Assert.Equal(AgentEffectCardState.Kept, cards.Single(card => card.Path == title.Path).State);
        chat.UndoEffect(cards.Single(card => card.Title == "Zoom"));
        Assert.Empty(editor.Project.MotionCues);
        Assert.Single(editor.Project.ClipEffects);
        Assert.Equal(AgentEffectCardState.Undone, Assert.Single(chat.Turns).EffectCards.Single(card => card.Title == "Zoom").State);
    }

    [Fact]
    public async Task UndoAllEffectCardsSupportsImmediateEditRedo()
    {
        var (editor, chat) = await OpenEffectChatAsync([
            EffectProposal("motionTitle", "text", "Copper lantern"), EffectProposal("zoom", "scale", 1.2)]);
        var row = Assert.Single(chat.Turns);
        var clips = editor.Project.Edits.Clips;
        chat.UndoAllEffects(row.Turn.Id);
        Assert.Empty(editor.Project.ClipEffects);
        Assert.Empty(editor.Project.MotionCues);
        Assert.Equal(clips, editor.Project.Edits.Clips);
        Assert.True(chat.CanRedoEffectUndo);
        chat.RedoEffectUndo();
        Assert.Single(editor.Project.ClipEffects);
        Assert.Single(editor.Project.MotionCues);
        Assert.False(chat.CanRedoEffectUndo);
        editor.Undo();
        Assert.Empty(editor.Project.ClipEffects);
        Assert.Empty(editor.Project.MotionCues);
    }

    [Fact]
    public async Task ChatCanProposeBlurEmojiAndBundledSound()
    {
        var (_, chat) = await OpenEffectChatAsync([
            EffectProposal("blur", "rect", new JsonObject { ["x"] = 0.1, ["y"] = 0.2, ["width"] = 0.25, ["height"] = 0.3 }),
            EffectProposal("emojiPop", "text", "⭐"), EffectProposal("soundEffect", "query", "pop")]);
        var cards = Assert.Single(chat.Turns).EffectCards;
        Assert.Equal(new VoxClip.Core.Domain.Effects.ClipEffectRect(0.1, 0.2, 0.25, 0.3), cards.Single(card => card.Title == "Blur").Effect?.Rect);
        Assert.Equal("⭐", cards.Single(card => card.Title == "Emoji").Effect?.Text);
        var sound = cards.Single(card => card.Title == "Sound effect");
        Assert.Equal("bundled", sound.Effect?.Sound?.Source);
        Assert.Equal("pop", sound.Effect?.Sound?.Id);
        Assert.Equal(0.12, sound.End - sound.Start, 6);
    }

    [Fact]
    public async Task BlurCardAdjustsFaceFreeBoxAndTimingOneStepAtATime()
    {
        var (editor, chat) = await OpenEffectChatAsync([
            EffectProposal("blur", "rect", new JsonObject { ["x"] = 0.1, ["y"] = 0.2, ["width"] = 0.25, ["height"] = 0.3 })]);
        var card = Assert.Single(Assert.Single(chat.Turns).EffectCards);
        var left = card.Effect!.Rect!.Value;
        var right = new VoxClip.Core.Domain.Effects.ClipEffectRect(0.6, 0.15, 0.2, 0.3);
        chat.BeginEffectAdjustment(card, [
            new VoxClip.Core.Domain.Autopilot.AskClaudeDetection("D2", VoxClip.Core.Domain.Autopilot.AskClaudeDetectionKind.Face, card.Start, card.End, right),
            new VoxClip.Core.Domain.Autopilot.AskClaudeDetection("D1", VoxClip.Core.Domain.Autopilot.AskClaudeDetectionKind.Face, card.Start, card.End, left)]);
        Assert.Equal(["D1", "D2"], chat.EffectFaces.Select(face => face.Label).ToArray());
        Assert.Equal(card.Path, chat.AdjustingEffectCard?.Path);

        async Task CheckAsync(Func<Task> edit, Func<VoxClip.Core.Domain.Effects.ClipEffect, bool> matches)
        {
            var before = editor.Project.ClipEffects.Single().GetRawText();
            await edit();
            var live = VoxClip.Core.Domain.Effects.ClipEffect.Parse(editor.Project.ClipEffects.Single());
            Assert.True(matches(live));
            Assert.Equal(AgentEffectCardState.Preview, chat.AdjustingEffectCard?.State);
            editor.Undo();
            Assert.Equal(before, editor.Project.ClipEffects.Single().GetRawText());
            editor.Redo();
            Assert.True(matches(VoxClip.Core.Domain.Effects.ClipEffect.Parse(editor.Project.ClipEffects.Single())));
        }

        await CheckAsync(() => chat.ChooseEffectTargetAsync("D2"), effect => effect.Rect == right && effect.Tracking == "face");
        await CheckAsync(() => chat.ChooseEffectTargetAsync(null), effect => effect.Rect == right && effect.Tracking == "none");
        await CheckAsync(() => { chat.MoveEffectBox(-0.02, 0); return Task.CompletedTask; }, effect => Math.Abs((effect.Rect?.X ?? 0) - 0.58) < 0.0001);
        var beforeResize = chat.AdjustingEffectCard!.Effect!.Rect!.Value;
        await CheckAsync(() =>
        {
            var resized = AskClaudeRectGeometry.Resized(beforeResize, AskClaudeRectGeometry.RectCorner.BottomRight, 100, 50, editor.Project, 1000, 562.5);
            chat.SetEffectBox(resized, "Resize effect box");
            return Task.CompletedTask;
        }, effect => effect.Rect is { } next && next.X == beforeResize.X && next.Y == beforeResize.Y &&
            next.Width > beforeResize.Width && next.Height > beforeResize.Height);
        await CheckAsync(() => { chat.NudgeEffectBoundary(true, -1); return Task.CompletedTask; }, effect => Math.Abs(effect.Start - (card.Start - 0.1)) < 0.0001);
        await CheckAsync(() => { chat.NudgeEffectBoundary(false, 1); return Task.CompletedTask; }, effect => Math.Abs(effect.End - (card.End + 0.1)) < 0.0001);

        // External edit outside chat must immediately lock adjustment and refuse Core UpdateEffect.
        var externallyEdited = JsonNode.Parse(editor.Project.ClipEffects.Single().GetRawText())!.AsObject();
        externallyEdited["tracking"] = "saliency";
        var externalWire = JsonSerializer.SerializeToElement(externallyEdited);
        Assert.True(editor.ReplaceProject(editor.Project with { ClipEffects = [externalWire] }, "Edit blur by hand"));
        chat.Refresh();
        Assert.Null(chat.AdjustingEffectCard);
        var stale = Assert.Single(Assert.Single(chat.Turns).EffectCards);
        Assert.Equal(AgentEffectCardState.Changed, stale.State);
        Assert.NotNull(chat.EffectAdjustmentReason(stale));
        Assert.False(chat.MoveEffectBox(0.02, 0));
        Assert.Throws<AgentTurnException>(() => AgentTurns.UpdateEffect(editor.Project, externalWire, stale));

        // Undo the hand edit: card is live again and Undo removes only this effect.
        editor.Undo();
        chat.Refresh();
        chat.UndoEffect(Assert.Single(Assert.Single(chat.Turns).EffectCards));
        Assert.Empty(editor.Project.ClipEffects);
    }

    [Fact]
    public async Task OverlayCardAppliesTextAndPlacementAndZoomCardOpensMotion()
    {
        var (editor, chat) = await OpenEffectChatAsync([
            EffectProposal("motionTitle", "text", "Copper lantern"), EffectProposal("zoom", "scale", 1.2)]);
        var cards = Assert.Single(chat.Turns).EffectCards;
        var overlay = cards.Single(card => card.Effect is not null);
        var zoom = cards.Single(card => card.Motion is not null);
        chat.BeginEffectAdjustment(overlay);
        Assert.True(chat.ApplyEffectText("Glass lantern"));
        Assert.True(chat.SetEffectPlacement("bottom"));
        var adjusted = Assert.Single(chat.Turns).EffectCards.Single(card => card.Path == overlay.Path);
        Assert.Equal("Glass lantern", adjusted.Effect?.Text);
        Assert.Equal("bottom", adjusted.Effect?.Position);
        Assert.Equal(AgentEffectCardState.Preview, adjusted.State);

        AgentEffectCard? openedZoom = null;
        chat.EffectZoomEditRequested += card => openedZoom = card;
        Assert.True(chat.EditEffectZoom(zoom));
        Assert.Equal(zoom.Motion?.Id, openedZoom?.Motion?.Id);
        Assert.Equal(zoom.Motion?.ClipID, editor.State?.ActiveClipId);
        Assert.Null(chat.AdjustingEffectCard);

        // Externally removed zoom cue must show Removed and refuse Motion handoff.
        openedZoom = null;
        Assert.True(editor.ReplaceProject(editor.Project with { MotionCues = [] }, "Remove zoom by hand"));
        chat.Refresh();
        var staleZoom = Assert.Single(chat.Turns).EffectCards.Single(card => card.Path == zoom.Path);
        Assert.Equal(AgentEffectCardState.Removed, staleZoom.State);
        Assert.False(chat.EditEffectZoom(staleZoom));
        Assert.Null(openedZoom);
    }

    [Fact]
    public async Task EmojiAndSoundCardsApplyTheirInlineChoices()
    {
        var (editor, chat) = await OpenEffectChatAsync([
            EffectProposal("emojiPop", "text", "⭐"), EffectProposal("soundEffect", "query", "pop")]);
        var cards = Assert.Single(chat.Turns).EffectCards;
        var emoji = cards.Single(card => card.Title == "Emoji");
        var sound = cards.Single(card => card.Title == "Sound effect");
        chat.BeginEffectAdjustment(emoji);
        Assert.True(chat.SetEffectEmojiSize(1.25));
        Assert.Equal(1.25, chat.AdjustingEffectCard?.Effect?.Scale);
        chat.BeginEffectAdjustment(sound);
        Assert.True(chat.ChooseBundledEffectSound("ding"));
        var updated = chat.AdjustingEffectCard!.Effect!;
        Assert.Equal("ding", updated.Sound?.Id);
        Assert.Equal(0.8, updated.End - updated.Start, 4);
        Assert.False(chat.NudgeEffectBoundary(false, 1));
    }

    [Fact]
    public void AskClaudeFocusesChatWithoutLegacyPanelOrConnectorGate()
    {
        var app = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        Assert.False(File.Exists(Path.Combine(app, "Controls", "AskClaudePanel.cs")));
        Assert.False(File.Exists(Path.Combine(app, "Pages", "EditorPage.AskClaude.cs")));
        var page = File.ReadAllText(Path.Combine(app, "Pages", "EditorPage.AgentChat.cs"));
        Assert.DoesNotContain("Ask Claude and Find Clips still use", page);
        Assert.Contains("Find Clips still uses", page);
        Assert.DoesNotContain("ChatConnectorReason() is not null || chat.Session?.Status is Status.Unavailable || chat.ContextFor(selection)", page);

        var editor = new EditorViewModel(Basis());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        var focusCalls = 0;
        editor.OpenAskClaudeInChat = selection =>
        {
            Assert.True(chat.PointAt(selection));
            focusCalls++;
            return true;
        };
        Assert.True(editor.CanAskClaude);
        editor.Select(10);
        editor.Select(12, extend: true);
        Assert.True(editor.OpenAskClaudeOnSelection());
        Assert.Equal(editor.Words[10].Id, chat.CurrentAim.WordIds!.First());
        var activeClip = editor.Project.Edits.Clips[0];
        var firstClipWord = editor.Words.First(word => word.Id == activeClip.StartWordId);
        var lastClipWord = editor.Words.First(word => word.Id == activeClip.EndWordId);
        editor.SetAskClaudeTimeRange((firstClipWord.Start, lastClipWord.End));
        Assert.True(editor.OpenAskClaudeOnTimeRange());
        Assert.Equal(AgentAimKind.Range, chat.CurrentAim.Kind);
        Assert.True(editor.OpenAskClaudeOnClip(editor.Project.Edits.Clips[0].Id));
        Assert.Equal(AgentAimKind.Clip, chat.CurrentAim.Kind);
        Assert.Equal(3, focusCalls);
    }

    [Fact]
    public async Task SingleCardUndoSetsTurnScopedRedoClearsAdjustmentAndStaysStableOnRefresh()
    {
        var (editor, chat) = await OpenEffectChatAsync([
            EffectProposal("motionTitle", "text", "Copper lantern"), EffectProposal("zoom", "scale", 1.2)]);
        var rowBefore = Assert.Single(chat.Turns);
        // Refresh without project changes must keep the same row reference (no MotionCue.Keyframes reference-equality churn).
        chat.Refresh();
        Assert.Same(rowBefore, Assert.Single(chat.Turns));

        var title = rowBefore.EffectCards.Single(card => card.Effect is not null);
        chat.BeginEffectAdjustment(title);
        Assert.NotNull(chat.AdjustingEffectCard);
        chat.UndoEffect(title);
        Assert.Null(chat.AdjustingEffectCard);
        var undoneRow = Assert.Single(chat.Turns);
        Assert.True(chat.CanRedoEffectUndo);
        Assert.True(chat.CanRedoEffectUndoFor(undoneRow.Turn.Id));
        Assert.False(chat.CanRedoEffectUndoFor("other-turn"));
        Assert.True(undoneRow.CanRedoEffectUndo);
        Assert.False(undoneRow.SameCard(undoneRow with { CanRedoEffectUndo = false }));

        // Switching clip tabs must keep CanRedoEffectUndo alive and preserve the active tab on Redo.
        var clipId = editor.Project.Edits.Clips[0].Id;
        var switchedScope = editor.Project.Edits.ActiveClipId == clipId ? null : clipId;
        Assert.True(editor.SetScope(switchedScope));
        Assert.True(chat.CanRedoEffectUndo);
        Assert.True(chat.CanRedoEffectUndoFor(undoneRow.Turn.Id));

        chat.RedoEffectUndo();
        Assert.Equal(switchedScope, editor.Project.Edits.ActiveClipId);
        Assert.Single(editor.Project.ClipEffects);
        Assert.Null(chat.AdjustingEffectCard);
        Assert.False(Assert.Single(chat.Turns).CanRedoEffectUndo);

        // Moving an adjusted blur on a flipped clip while on Full Take must use the effect's own ClipId orientation.
        var (blurEditor, blurChat) = await OpenEffectChatAsync([
            EffectProposal("blur", "rect", new JsonObject { ["x"] = 0.2, ["y"] = 0.2, ["width"] = 0.2, ["height"] = 0.2 })]);
        var blurClipId = blurEditor.Project.Edits.Clips[0].Id;
        var flipped = VoxClip.Core.Domain.Clips.ClipControlsProject.Setting(
            VoxClip.Core.Domain.Clips.ClipControlsProject.Controls(blurClipId, blurEditor.Project)! with { FlipHorizontal = true }, blurEditor.Project);
        Assert.True(blurEditor.ReplaceProject(flipped, "Flip clip"));
        blurChat.Refresh();
        var blurCard = Assert.Single(Assert.Single(blurChat.Turns).EffectCards);
        blurChat.BeginEffectAdjustment(blurCard);
        Assert.True(blurEditor.SetScope(null));
        Assert.True(blurChat.MoveEffectBox(0.05, 0));
        var movedBlur = VoxClip.Core.Domain.Effects.ClipEffect.Parse(Assert.Single(blurEditor.Project.ClipEffects));
        Assert.Equal(0.15, movedBlur.Rect!.Value.X, 4);
        // Active corner resize stays non-null even when dragged past a cropped portrait stage.
        var portrait = blurEditor.Project with { Export = blurEditor.Project.Export with { Aspect = VoxClip.Core.Domain.Shared.ExportAspect.Portrait } };
        var offCrop = new VoxClip.Core.Domain.Effects.ClipEffectRect(0.01, 0.2, 0.05, 0.1);
        Assert.Null(AskClaudeRectGeometry.Frame(offCrop, portrait, 180, 320, clipToStage: true));
        Assert.NotNull(AskClaudeRectGeometry.Frame(offCrop, portrait, 180, 320, clipToStage: false));

        // KeepEffect must reject already-kept cards with NotPending (matching macOS Core).
        var liveTitle = Assert.Single(chat.Turns).EffectCards.Single(card => card.Effect is not null);
        chat.KeepEffect(liveTitle);
        var keptTitle = Assert.Single(chat.Turns).EffectCards.Single(card => card.Effect is not null);
        var keepError = Assert.Throws<AgentTurnException>(() => AgentTurns.KeepEffect(editor.Project, keptTitle));
        Assert.Equal(AgentTurnError.NotPending, keepError.Error);

        // Verify Windows page keyboard shortcuts & view wiring regressions stay fixed.
        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var editorPage = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.xaml.cs"));
        Assert.Contains("Add(VirtualKey.Y, VirtualKeyModifiers.Control, RedoWithChat);", editorPage);
        Assert.Contains("Add(VirtualKey.Z, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, RedoWithChat);", editorPage);
        var chatView = File.ReadAllText(Path.Combine(winui, "Controls", "AgentChatView.xaml.cs"));
        Assert.Contains("change.Patch.All(patch => effectPaths.Contains(patch.Path))", chatView);
        Assert.Contains("AgentEventKind.Keep => $\"You kept {(string.IsNullOrEmpty(item.Target)", chatView);
        Assert.Contains("AgentEffect-{row.Turn.Id}-", chatView);
    }

    /// <summary>#114 S8: a purchase still running when its offer is declined settles by the offer's ID, and the asset is
    /// kept.</summary>
    [Fact]
    public async Task LateReceiptForADeclinedOfferIsRecorded()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var section = replay["lateReceiptOnDeclinedOffer"]!;
        var session = new AgentChatSession(ProjectSerialization.Deserialize(replay["project"]!.ToJsonString()), FixtureLoader.SharedRoot,
            new ScriptedConnector(section["replies"]!.AsArray()), "fixture");
        var cancellation = TestContext.Current.CancellationToken;
        await session.SendAsync(new(section["request"]!.GetValue<string>(), []), cancellation);
        var project = session.Project;
        var turn = Assert.Single(project.AgentThread!.Turns);
        var offered = Assert.Single(turn.Offers);
        var budget = new MakeItBudget(2m);
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; }, cap: () => budget);
        var quote = decimal.Parse(offered.QuoteUSD, System.Globalization.CultureInfo.InvariantCulture);
        var gate = new TaskCompletionSource<AgentOffers.Receipt?>();
        var buying = chat.PurchaseOfferAsync(offered, quote, _ => gate.Task, cancellation);
        project = project with { AgentThread = project.AgentThread! with
            { Turns = [turn with { Offers = [offered with { State = AgentOfferState.Declined }] }] } };
        var assetId = section["receipt"]!["assetId"]!.GetValue<string>();
        gate.SetResult(new(assetId, quote));
        Assert.True(await buying);
        var offer = project.AgentThread!.Turns[0].Offers.Single(item => item.Id == offered.Id);
        Assert.Equal(AgentOfferState.Bought, offer.State);
        Assert.Equal(assetId, offer.AssetId);
    }

    /// <summary>A two-version proposal whose turn ended on a question, its row open on the card; the chat edits a live
    /// project and records what it announces.</summary>
    private static async Task<(AgentChatViewModel Chat, AgentChatSession Session, AgentChatViewModel.ReviewRow Row, List<string> Said,
        Func<Project> Live, ScriptedConnector Connector)> AskedWithTwoVersionsAsync()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["parkedVersions"]!;
        var connector = new ScriptedConnector(section["replies"]!.AsArray());
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new(section["request"]!.GetValue<string>(), []), TestContext.Current.CancellationToken);
        var live = session.Project;
        var chat = new AgentChatViewModel(() => live, (next, _) => { live = next; return true; });
        chat.AttachSession(session);
        var said = new List<string>();
        chat.Announced += (_, announcement) => said.Add(announcement.Text);
        var row = Assert.Single(chat.ReviewRows, item => item.Change.HasAlternates);
        chat.OpenReviewRow(row);
        return (chat, session, row, said, () => live, connector);
    }

    /// <summary>#114 round 6, 8: a question ends its turn and blocks nothing. Every decision on its rows is free, with no
    /// reason.</summary>
    [Fact]
    public async Task AQuestionBlocksNoDecision()
    {
        var (chat, _, row, _, _, _) = await AskedWithTwoVersionsAsync();
        Assert.NotNull(chat.Question);
        Assert.False(chat.TurnCanPublish);
        Assert.Null(chat.EditReason);
        Assert.Null(chat.KeepCardReason(row));
        Assert.Null(chat.UndoAction(row.Entry.Turn.Id, row.Change.Id).Reason);
        Assert.Null(chat.OptionReason);
        Assert.Equal("No effects from this turn can be undone.", chat.EffectUndoReason([]));
        Assert.True(chat.HandleChangeKey("tab", focusInCard: true));
        Assert.Equal("B", chat.ActiveAlternateId(row));
        chat.KeepChangeCard(row);
        Assert.Equal(AgentReviewState.Kept, Assert.Single(chat.ReviewRows, item => item.Change.Id == row.Change.Id).State);
    }

    /// <summary>#114 round 8: an answer after a decision on the question turn's rows is a new request built from the project
    /// with that decision. Nothing restarts: no notice, and the question's turn keeps the decision and its transcript.</summary>
    [Fact]
    public async Task AnAnswerAfterADecisionIsANewRequest()
    {
        var (chat, session, row, _, live, connector) = await AskedWithTwoVersionsAsync();
        var asked = live().AgentThread!.Turns[^1];
        chat.KeepChangeCard(row);

        await chat.SendAsync(new AgentRequest("No", []), ct: TestContext.Current.CancellationToken);
        chat.UpdateProject();
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        Assert.Null(chat.Notice);
        var turns = live().AgentThread!.Turns;
        Assert.Equal(AgentTurnState.Kept, turns.Single(turn => turn.Id == asked.Id).State);
        Assert.Equal(asked.Summary, turns.Single(turn => turn.Id == asked.Id).Summary);
        Assert.NotEqual(asked.Id, turns[^1].Id);
        Assert.Equal("No", turns[^1].Request.Text);
        Assert.Contains("You asked: “Add music under the clip?” My answer: No", connector.Requests[^1].Instruction, StringComparison.Ordinal);
    }

    /// <summary>#114 round 8 (control): with nothing changed, the answer is a new request too, carrying the question.</summary>
    [Fact]
    public async Task AnAnswerWithNothingChangedIsANewRequest()
    {
        var (chat, session, _, _, live, connector) = await AskedWithTwoVersionsAsync();
        var asked = live().AgentThread!.Turns[^1];

        await chat.SendAsync(new AgentRequest("No", []), ct: TestContext.Current.CancellationToken);
        chat.UpdateProject();
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        Assert.Equal(asked.State, live().AgentThread!.Turns.Single(turn => turn.Id == asked.Id).State);
        Assert.NotEqual(asked.Id, live().AgentThread!.Turns[^1].Id);
        Assert.Null(chat.Notice);
        Assert.Contains("You asked: “Add music under the clip?” My answer: No", connector.Requests[^1].Instruction, StringComparison.Ordinal);
    }

    private static string AppSource(string directory, string name) =>
        File.ReadAllText(Path.Combine(Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "..")), "apps", "windows", "src", "VoxClip.WinUI", directory, name));

    /// <summary>#114: while a Revise runs, its rows wait with main's running-turn reason; Tab still auditions the other
    /// version.</summary>
    [Fact]
    public async Task ARunningReviseBlocksDecisionsButNotAuditioning()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["reviseAfterKeep"]!;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var versions = section["initialReplies"]![0]!;
        var thinking = replay["steerAfterKeep"]!["reviseReplies"]![0]!.DeepClone();
        thinking["done"] = true;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(new RawCompletion(null, versions.DeepClone(), model, new StopKind.Complete(), null, null)),
            async (_, model, token) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(token);
                return new RawCompletion(null, thinking.DeepClone(), model, new StopKind.Complete(), null, null);
            },
        });
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, connector, "fixture");
        var cancellation = TestContext.Current.CancellationToken;
        await session.SendAsync(new(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        var live = session.Project;
        var chat = new AgentChatViewModel(() => live, (next, _) => { live = next; return true; });
        chat.AttachSession(session);
        var row = Assert.Single(chat.ReviewRows, item => item.Change.HasAlternates);
        var revising = session.SendAsync(new(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(row.Entry.Turn.Id, row.Change.Id)),
            cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            chat.UpdateProject();
            var aimed = Assert.Single(chat.ReviewRows, item => item.Change.Id == row.Change.Id);
            chat.OpenReviewRow(aimed);
            Assert.True(chat.IsRunning);
            Assert.Equal("Stop the running turn to change this proposal.", chat.KeepCardReason(aimed));
            Assert.Equal("Stop the running turn to change this proposal.", chat.UndoAction(aimed.Entry.Turn.Id, aimed.Change.Id).Reason);
            Assert.Equal("Stop the running turn to change this setting.", chat.OptionReason);
            Assert.True(chat.HandleChangeKey("tab", focusInCard: true));
            Assert.Equal("B", chat.ActiveAlternateId(aimed));
            chat.KeepChangeCard(aimed);
            Assert.Equal(AgentReviewState.NeedsYou, Assert.Single(chat.ReviewRows, item => item.Change.Id == row.Change.Id).State);
        }
        finally { release.TrySetResult(); }
        await revising.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        chat.UpdateProject();
        Assert.False(chat.TurnCanPublish);
        Assert.Null(chat.KeepCardReason(Assert.Single(chat.ReviewRows, item => item.Change.Id == row.Change.Id)));
    }

    /// <summary>A row with two versions whose Revise turn ended on a question, its card open; the chat edits a live project
    /// and records what it announces.</summary>
    private static async Task<(AgentChatViewModel Chat, AgentChatViewModel.ReviewRow Row, List<string> Said, Func<Project> Live)>
        AskingReviseAsync()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["reviseAfterKeep"]!;
        var replies = new JsonArray(section["initialReplies"]![0]!.DeepClone(), section["reviseQuestion"]!.DeepClone());
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, new ScriptedConnector(replies), "fixture");
        var cancellation = TestContext.Current.CancellationToken;
        await session.SendAsync(new(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        var live = session.Project;
        var chat = new AgentChatViewModel(() => live, (next, _) => { live = next; return true; });
        chat.AttachSession(session);
        var said = new List<string>();
        chat.Announced += (_, announcement) => said.Add(announcement.Text);
        var row = Assert.Single(chat.ReviewRows, item => item.Change.HasAlternates);
        await session.SendAsync(new(section["reviseRequest"]!.GetValue<string>(), [], Aim: AgentAim.Change(row.Entry.Turn.Id, row.Change.Id)),
            cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        chat.UpdateProject();
        var waiting = Assert.Single(chat.ReviewRows, item => item.Change.Id == row.Change.Id);
        chat.OpenReviewRow(waiting);
        return (chat, waiting, said, () => live);
    }

    /// <summary>#114 round 6, 8: after a Revise asks, the card's K keeps the row like its button; nothing waits for the
    /// question.</summary>
    [Fact]
    public async Task CardKeysActAfterAReviseAsks()
    {
        var (chat, row, _, _) = await AskingReviseAsync();
        Assert.True(chat.HandleChangeKey("tab", focusInCard: true));
        Assert.True(chat.HandleChangeKey("k"));
        Assert.Equal(AgentReviewState.Kept, Assert.Single(chat.ReviewRows, item => item.Change.Id == row.Change.Id).State);
    }

    /// <summary>#114 round 6, 8: the proposal bar's Keep works after a Revise asks.</summary>
    [Fact]
    public async Task TheProposalBarKeepsAfterAReviseAsks()
    {
        var (chat, row, _, live) = await AskingReviseAsync();
        Assert.Null(chat.EditReason);
        chat.KeepPending();
        Assert.False(live().AgentThread!.Turns.Single(turn => turn.Id == row.Entry.Turn.Id).IsPending);
    }

    /// <summary>#114 Z11: “Revising…” follows the request going out. While a Revise is checked before it starts, its own row
    /// says so; while a clip-only request is checked, the row the earlier Revise aimed at doesn't.</summary>
    [Fact]
    public Task RevisingFollowsTheRequestBeingChecked() => OnUiThread(async () =>
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["reviseAfterKeep"]!;
        var done = replay["steerAfterKeep"]!["reviseReplies"]![0]!.DeepClone();
        done["done"] = true;
        var entered = new[] { new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously), new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously) };
        var release = new[] { new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously), new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously) };
        var connector = new ScriptedConnector(new JsonArray(section["initialReplies"]![0]!.DeepClone(), done.DeepClone(), done.DeepClone()))
        {
            StatusProbe = async (index, token) =>
            {
                if (index is 2 or 3)
                {
                    entered[index - 2].SetResult();
                    await release[index - 2].Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, connector, "fixture");
        var cancellation = TestContext.Current.CancellationToken;
        await session.SendAsync(new(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        var live = session.Project;
        var chat = new AgentChatViewModel(() => live, (next, _) => { live = next; return true; });
        chat.AttachSession(session);
        var row = Assert.Single(chat.ReviewRows, item => item.Change.HasAlternates);
        try
        {
            var revising = chat.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], AgentAim.Change(row.Entry.Turn.Id, row.Change.Id)),
                ct: cancellation);
            await entered[0].Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            Assert.Equal(AgentReviewState.Revising, Assert.Single(chat.ReviewRows, item => item.Change.Id == row.Change.Id).DisplayState);
            release[0].SetResult();
            await revising.WaitAsync(TimeSpan.FromSeconds(5), cancellation);

            var clip = live.Edits.Clips[0].Id;
            var tidying = chat.SendAsync(new AgentRequest("Tidy the ending.", [], AgentAim.Clip(clip)), ct: cancellation);
            await entered[1].Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            Assert.True(chat.TurnCanPublish);
            Assert.NotEqual(AgentReviewState.Revising, Assert.Single(chat.ReviewRows, item => item.Change.Id == row.Change.Id).DisplayState);
            release[1].SetResult();
            await tidying.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        }
        finally
        {
            release[0].TrySetResult();
            release[1].TrySetResult();
        }
    });

    /// <summary>An editor and its chat wired as the page wires them, with a turn that ended on <c>answerAfterChange</c>'s
    /// question and has no rows; with <paramref name="steer"/> a steer was typed while it ran.</summary>
    private static async Task<(EditorViewModel Editor, AgentChatViewModel Chat, AgentChatSession Session, ScriptedConnector Connector,
        List<string> Said)> EditorAskedAsync(bool steer = false, ScriptedConnector.Reply? answer = null, Func<DateTimeOffset>? now = null)
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var section = replay["answerAfterChange"]!;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var replies = new[] { section["question"] }.Concat(section["answerReplies"]!.AsArray()).Select(reply => reply!.DeepClone()).ToArray();
        var script = replies.Select((reply, index) => index > 0
            ? answer ?? (ScriptedConnector.Reply)((_, model, _) => Task.FromResult(Completion(reply, model)))
            : async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(reply, model);
            }).ToArray();
        var connector = new ScriptedConnector(script);
        var editor = new EditorViewModel(ProjectSerialization.Deserialize(replay["project"]!.ToJsonString()));
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture", now: now);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        chat.AttachSession(session);
        var said = new List<string>();
        chat.Announced += (_, announcement) => said.Add(announcement.Text);
        var cancellation = TestContext.Current.CancellationToken;
        var asking = chat.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), ct: cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try { if (steer) await chat.SendAsync(new AgentRequest(section["steerRequest"]!.GetValue<string>(), []), steer: true, ct: cancellation); }
        finally { release.TrySetResult(); }
        await asking.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        chat.UpdateProject();
        Assert.NotNull(chat.Question);
        return (editor, chat, session, connector, said);
    }

    private static string Steer() => JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!["answerAfterChange"]!["steerRequest"]!.GetValue<string>();

    /// <summary>#114 round 8: editor Undo and Redo after a question leave it as it ended: nothing closes or stops it, and while
    /// its turn is the latest the card answers it.</summary>
    [Fact]
    public async Task UndoAndRedoLeaveTheQuestionAsItEnded()
    {
        var (editor, chat, _, connector, said) = await EditorAskedAsync();
        var asked = editor.Project.AgentThread!.Turns[^1];
        var cuts = editor.Project.Edits.CutWordIds;
        Assert.True(editor.ReplaceProject(editor.Project with { Edits = editor.Project.Edits with { CutWordIds = [.. cuts, "w3"] } }, "Cut word"));

        editor.Undo();
        chat.UpdateProject();
        Assert.Equal(cuts, editor.Project.Edits.CutWordIds);
        Assert.Equal(asked.State, editor.Project.AgentThread!.Turns.Single(turn => turn.Id == asked.Id).State);
        Assert.DoesNotContain("Claude stopped.", said);
        editor.Redo();
        chat.UpdateProject();
        Assert.Null(chat.QuestionReason(AgentChatSession.TurnKey.Of(asked)));
        await chat.SendAsync(new AgentRequest("Takeaway", []), ct: TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("You asked: “Open on the takeaway or the result?” My answer: Takeaway", connector.Requests[^1].Instruction, StringComparison.Ordinal);
    }

    /// <summary>r16 (decision 6): Undo restores only what a run owns right now. A snapshot taken while a turn ran, restored
    /// once that turn stopped at its step budget and can be continued, brings the row back stopped, never running, and
    /// Continue still finishes it.</summary>
    [Fact]
    public async Task UndoToASnapshotTakenWhileATurnRanLeavesItsContinuableTurnStopped()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var working = JsonNode.Parse("""{"say":"Working.","calls":[],"done":false}""")!;
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(working, model);
            },
            (_, model, _) => Task.FromResult(Completion(done, model)),
        });
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var editor = new EditorViewModel(ProjectSerialization.Deserialize(replay["project"]!.ToJsonString()));
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        chat.AttachSession(session);
        var running = chat.SendAsync(new AgentRequest("Tighten the opening.", []), ct: cancellation);
        string turnId;
        IReadOnlyList<string> cuts;
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            chat.UpdateProject();
            var turn = editor.Project.AgentThread!.Turns[^1];
            Assert.Equal(AgentTurnState.Running, turn.State);
            turnId = turn.Id;
            cuts = editor.Project.Edits.CutWordIds;
            Assert.True(editor.ReplaceProject(editor.Project with { Edits = editor.Project.Edits with { CutWordIds = [.. cuts, "w3"] } }, "Cut word"));
        }
        finally { release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await chat.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Budget>(session.Status);

        editor.Undo();
        Assert.Equal(cuts, editor.Project.Edits.CutWordIds);
        Assert.Equal(AgentTurnState.Stopped, editor.Project.AgentThread!.Turns.Single(turn => turn.Id == turnId).State);
        await chat.ContinueAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
    }

    /// <summary>r16 (decision 6): a restored snapshot never brings back a queued row the session doesn't own. A request queued
    /// when the snapshot was taken, which has run since, isn't queued again after Ctrl-Z, and reopening and pressing Run on
    /// sends nothing twice.</summary>
    [Fact]
    public async Task UndoNeverRequeuesARequestThatRan()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(done, model);
            },
            (_, model, _) => Task.FromResult(Completion(done, model)),
        });
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var editor = new EditorViewModel(ProjectSerialization.Deserialize(replay["project"]!.ToJsonString()));
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        var running = chat.SendAsync(new AgentRequest("Tighten the opening.", []), ct: cancellation);
        IReadOnlyList<string> cuts;
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            await chat.SendAsync(new AgentRequest("Make it shorter.", []), ct: cancellation);
            chat.UpdateProject();
            Assert.Contains(editor.Project.AgentThread!.Turns, turn => turn.State == AgentTurnState.Queued && turn.Request.Text == "Make it shorter.");
            cuts = editor.Project.Edits.CutWordIds;
            Assert.True(editor.ReplaceProject(editor.Project with { Edits = editor.Project.Edits with { CutWordIds = [.. cuts, "w3"] } }, "Cut word"));
        }
        finally { release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await chat.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(2, connector.Requests.Count);

        editor.Undo();
        Assert.Equal(cuts, editor.Project.Edits.CutWordIds);
        Assert.DoesNotContain(editor.Project.AgentThread!.Turns, turn => turn.State == AgentTurnState.Queued);
        Assert.Empty(chat.QueuedBubbles);
        Assert.Null(chat.QueueRunOn);
        await chat.ResumeQueuedAsync(null, cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await chat.WaitUntilIdleAsync(cancellation).WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(2, connector.Requests.Count);

        // Reopened from what it saved, the chat holds nothing to run on.
        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project));
        var reopenedEditor = new EditorViewModel(saved);
        var reopened = new AgentChatViewModel(() => reopenedEditor.Project, reopenedEditor.ReplaceChatProject);
        reopenedEditor.Chat = reopened;
        var fresh = new ScriptedConnector(Array.Empty<ScriptedConnector.Reply>());
        reopened.AttachSession(new AgentChatSession(reopenedEditor.Project, FixtureLoader.SharedRoot, fresh, "fixture"));
        Assert.Empty(reopened.QueuedBubbles);
        Assert.Null(reopened.QueueRunOn);
        Assert.Empty(fresh.Requests);
    }

    /// <summary>r17 (R4, P5 twin): Ctrl-Z at the turn limit while the chat holds a queued row restores a thread that still
    /// fits: the queued row stays once and the document serializes for a save. A Windows hand-edit Undo keeps the live
    /// thread; the restore's retention pass backs that up.</summary>
    [Fact]
    public async Task UndoAtTheTurnLimitKeepsTheQueuedRowAndTheDocumentSaves()
    {
        var ct = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(done, model);
            },
            (_, model, _) => Task.FromResult(Completion(done, model)),
        });
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var seed = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        AgentTurn History(int index) => Turn() with
        {
            Id = $"h{index}", CreatedAt = DateTimeOffset.UnixEpoch.AddSeconds(index), CompletedAt = DateTimeOffset.UnixEpoch.AddSeconds(index),
            State = AgentTurnState.Stopped, Summary = "Done.", Request = new($"Tighten clip {index}", [], null),
        };
        var editor = new EditorViewModel(seed with
        {
            AgentThread = new($"agent-{seed.Id}", AgentMode.Propose, Enumerable.Range(0, AgentThreadWire.MaxTurns).Select(History).ToArray()),
        });
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        var cuts = editor.Project.Edits.CutWordIds;
        Assert.True(editor.ReplaceProject(editor.Project with { Edits = editor.Project.Edits with { CutWordIds = [.. cuts, "w3"] } }, "Cut word"));
        var running = chat.SendAsync(new AgentRequest("Tighten the opening.", []), ct: ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.SendAsync(new AgentRequest("Make it shorter.", []), ct: ct);
            chat.UpdateProject();
            editor.Undo();
            Assert.Equal(cuts, editor.Project.Edits.CutWordIds);
            var turns = editor.Project.AgentThread!.Turns;
            Assert.True(turns.Count <= AgentThreadWire.MaxTurns);
            Assert.Single(turns, turn => turn.State == AgentTurnState.Queued && turn.Request.Text == "Make it shorter.");
            Assert.NotEqual(EditorViewModel.RestoreRoomNotice, editor.Notice);
            _ = ProjectSerialization.Serialize(editor.Project);
        }
        finally { release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
    }

    /// <summary>r17 (R5, MACPATHS1 twin): Ctrl-Z while a card's answer runs keeps the card blocked, so the question is never
    /// answered twice. A Windows Undo keeps the rows the live thread still has, so the answer's row stays and closes the
    /// question; the running-request rule would block it too.</summary>
    [Fact]
    public async Task UndoWhileAnAnswerRunsKeepsItsCardBlocked()
    {
        var ct = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(asking, model)),
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(done, model);
            },
            (_, model, _) => Task.FromResult(Completion(done, model)),
        });
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var editor = new EditorViewModel(ProjectSerialization.Deserialize(replay["project"]!.ToJsonString()));
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        await chat.SendAsync(new AgentRequest("Tighten the opening.", []), ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.UpdateProject();
        var card = Assert.Single(chat.OpenQuestions);
        var cuts = editor.Project.Edits.CutWordIds;
        Assert.True(editor.ReplaceProject(editor.Project with { Edits = editor.Project.Edits with { CutWordIds = [.. cuts, "w3"] } }, "Cut word"));
        var answering = chat.AnswerQuestionAsync(card.Turn, "Crisp", ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.UpdateProject();
            editor.Undo();
            chat.UpdateProject();
            Assert.Equal(cuts, editor.Project.Edits.CutWordIds);
            Assert.NotNull(chat.QuestionReason(card.Turn));
            Assert.Empty(chat.AnswerableQuestions);
            await chat.AnswerQuestionAsync(card.Turn, "Warm", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        }
        finally { release.TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(2, connector.Requests.Count);
        Assert.DoesNotContain(connector.Requests, request => request.Instruction.Contains("My answer: Warm", StringComparison.Ordinal));
    }

    /// <summary>A chat whose Undo of a Keep can't fit: 198 rows hold purchases and never give way. The Keep frees one pending
    /// row, whose place the saved row of a request held for key approval takes, so undoing the Keep can't fit.</summary>
    private static async Task<(EditorViewModel Editor, AgentChatViewModel Chat)> ChatWhoseUndoCantFitAsync(CancellationToken ct,
        bool fails = false)
    {
        var bought = Enumerable.Range(0, 198).Select(index => new AgentTurn($"b{index}", AgentTurnKind.Agent,
            DateTimeOffset.UnixEpoch.AddSeconds(index), new($"Add music {index}", []), "claude-code", "fixture", "Added.", [],
            AgentTurnState.Stopped, [], [], [new AgentEvent(AgentEventKind.Bought, "Add music", "Clip 1", DateTimeOffset.UnixEpoch)],
            CompletedAt: DateTimeOffset.UnixEpoch.AddSeconds(index)));
        var pending = new[] { "p1", "p2" }.Select(id => new AgentTurn(id, AgentTurnKind.Agent, DateTimeOffset.UnixEpoch.AddSeconds(1000),
            new($"Tighten {id}.", []), "claude-code", "fixture", "Tightened.", [], AgentTurnState.Pending, [], [], [],
            CompletedAt: DateTimeOffset.UnixEpoch.AddSeconds(1000)));
        // With fails, the request after the Keep runs on a plan and fails instead of waiting for key approval (r22 B3).
        Func<LlmRequest, string, CancellationToken, Task<RawCompletion>> answer = (_, model, _) => Task.FromResult(Completion(model));
        Func<LlmRequest, string, CancellationToken, Task<RawCompletion>> drop = async (_, _, _) =>
        {
            await Task.Yield();
            throw new InvalidOperationException("The agent dropped the connection.");
        };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, fails ? drop : answer) { AuthMethod = fails ? "plan" : "api_key" };
        var editor = new EditorViewModel(FiveQuestions() with { AgentThread = new("full", AgentMode.Propose, [.. bought, .. pending]) });
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Chat = chat;
        editor.Changed += (_, _) => chat.UpdateProject();
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture");
        chat.AttachSession(session);
        chat.Keep("p1");
        await chat.SendAsync(new AgentRequest("Tighten the opening.", []), ct: ct);
        if (fails)
        {
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.UpdateProject();
            Assert.IsType<AgentChatSession.SessionStatus.Failed>(session.Status);
        }
        else Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);
        Assert.DoesNotContain(editor.Project.AgentThread!.Turns, turn => turn.Id == "p1");
        return (editor, chat);
    }

    /// <summary>r24 HH6 (FF6): picking the same agent twice starts two probes. The first pick's probe can finish while the
    /// second's is out; that pick is no longer the latest, so it opens nothing, whatever agent it chose. The guard reads a
    /// pick generation, not just the agent.</summary>
    [Fact]
    public void AnAgentPickALaterPickTookOverOpensNothingEvenForTheSameAgent()
    {
        var app = Path.Combine(Path.GetDirectoryName(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR"))!, "apps/windows/src/VoxClip.WinUI");
        var page = File.ReadAllText(Path.Combine(app, "Pages/EditorPage.AgentChat.cs"));
        var start = page.IndexOf("private async Task SelectChatAgentAsync(", StringComparison.Ordinal);
        Assert.True(start >= 0);
        var body = page[start..page.IndexOf("App.OpenSettings(", start, StringComparison.Ordinal)];
        var pick = body.IndexOf("var pick = ++chatPickRevision;", StringComparison.Ordinal);
        var probe = body.IndexOf("await RefreshChatAgentsAsync(force: true);", StringComparison.Ordinal);
        Assert.True(pick >= 0 && probe > pick, "Each pick takes its generation before its probe.");
        Assert.Contains("pick != chatPickRevision", body[probe..], StringComparison.Ordinal);
        Assert.Single(System.Text.RegularExpressions.Regex.Matches(page, @"\+\+chatPickRevision"));
    }

    /// <summary>r24 D2 (HH2): the restore warning is visible whatever the right column shows. The page hands its transcript
    /// pane to the right column, which hides it on every tab but Transcript and while the transcript body is hidden, so the
    /// warning is its own bar beside the editor notice in the notice row above the column, with its own close, and the stage
    /// is sized against that whole row.</summary>
    [Fact]
    public void TheRestoreWarningShowsOnEveryRightColumnTabWithTheTranscriptHidden()
    {
        var app = Path.Combine(Path.GetDirectoryName(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR"))!, "apps/windows/src/VoxClip.WinUI");
        System.Xml.Linq.XNamespace xaml = "http://schemas.microsoft.com/winfx/2006/xaml";
        var page = System.Xml.Linq.XDocument.Load(Path.Combine(app, "Pages/EditorPage.xaml"));
        System.Xml.Linq.XElement Named(string name) => page.Descendants().Single(element => (string?)element.Attribute(xaml + "Name") == name);
        var code = File.ReadAllText(Path.Combine(app, "Pages/EditorPage.xaml.cs"));
        Assert.Contains("CaptionsHost.Children.Remove(TranscriptPane);", code);
        Assert.Contains("rightContent = new(captions, timelineMusicSection, TranscriptPane,", code);
        var warning = Named("RestoreWarning");
        var hiddenWith = warning.Ancestors().Select(element => (string?)element.Attribute(xaml + "Name")).OfType<string>().ToHashSet();
        var tabs = new RightColumnTabs();
        tabs.SetAvailable("Picture", true);
        tabs.SetAvailable("Voice", true);
        foreach (var tab in tabs.Available.Append("Make It Postable"))
        {
            // The transcript pane shows only as the Transcript tab's body; with the transcript hidden, never.
            Assert.NotEqual(RightColumnTabs.Transcript, RightColumnTabs.Pane(tab, transcriptBodyAllowed: false));
            Assert.DoesNotContain("TranscriptPane", hiddenWith);
        }
        var row = Named("EditorNotices");
        Assert.Same(row, warning.Parent);
        Assert.Same(row, Named("EditorNotice").Parent);
        Assert.Same(Named("CaptionsHost"), row.Parent);
        Assert.Null(row.Attribute("Grid.Row"));
        Assert.Equal("RestoreWarningClosed", (string?)warning.Attribute("CloseButtonClick"));
        Assert.Equal("EditorNoticeClosed", (string?)Named("EditorNotice").Attribute("CloseButtonClick"));
        Assert.Contains("EditorNotices.SizeChanged += (_, _) => SizeStageLayout();", code);
        Assert.Contains("+ EditorNotices.ActualHeight +", File.ReadAllText(Path.Combine(app, "Pages/EditorPage.Integration.cs")));
    }

    /// <summary>The editor's restore InfoBar as the page binds it (r23 C1): IsOpen follows ShowsRestoreWarning one way, so it
    /// changes only when that property is raised, and its close button closes the control and dismisses the warning.</summary>
    private sealed class RestoreInfoBar
    {
        private readonly EditorViewModel editor;
        internal bool IsOpen { get; private set; }
        internal RestoreInfoBar(EditorViewModel editor)
        {
            this.editor = editor;
            IsOpen = editor.ShowsRestoreWarning;
            editor.PropertyChanged += (_, args) =>
            {
                if (args.PropertyName == nameof(EditorViewModel.ShowsRestoreWarning)) IsOpen = editor.ShowsRestoreWarning;
            };
        }
        internal void Close()
        {
            IsOpen = false;
            editor.DismissRestoreWarning();
        }
    }

    /// <summary>r18 (S7's twin), r23 C1: when Undo can't fit the chat from then, the warning shows on its own elements: the
    /// chat's row while the transcript shows, the editor's restore InfoBar while it is hidden. The chat's passing line and the
    /// editor's notice are untouched, and a decision that succeeds clears the warning everywhere.</summary>
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ARestoreThatCantFitSaysSoUntilTheNextDecision(bool chatShown)
    {
        var ct = TestContext.Current.CancellationToken;
        var (editor, chat) = await ChatWhoseUndoCantFitAsync(ct);
        var bar = new RestoreInfoBar(editor);
        editor.ChatShown = chatShown;
        editor.Undo();
        Assert.DoesNotContain(editor.Project.AgentThread!.Turns, turn => turn.Id == "p1");
        Assert.Equal(EditorViewModel.RestoreRoomNotice, chat.RestoreWarningLine?.Text);
        Assert.Equal(!chatShown, bar.IsOpen);
        Assert.NotEqual(EditorViewModel.RestoreRoomNotice, chat.Notice?.Text);
        Assert.Equal("", editor.Notice);
        chat.Keep("p2");
        Assert.Equal(AgentTurnState.Kept, editor.Project.AgentThread!.Turns.Single(turn => turn.Id == "p2").State);
        Assert.Null(chat.RestoreWarning);
        Assert.Null(chat.RestoreWarningLine);
        Assert.False(bar.IsOpen);
    }

    /// <summary>r23 C1 (REGRESSIONS1, FF1): the warning never shares a line, so no other line is lost or outranked. An older
    /// open editor notice and the chat's passing line both stay through a refusal and the transcript hiding and showing. Then
    /// the editor posts the same words again on both sides of a second refusal (FF1's two close refusals around an Undo), and
    /// the Changes tab leaves that newer line in place beside the warning's own InfoBar.</summary>
    [Fact]
    public async Task ARefusalLeavesTheEditorNoticeAndTheChatLineAlone()
    {
        var ct = TestContext.Current.CancellationToken;
        var (editor, chat) = await ChatWhoseUndoCantFitAsync(ct);
        var bar = new RestoreInfoBar(editor);
        const string missing = "The video file is missing. Locate it to keep editing.";
        editor.Notice = missing;
        chat.PictureUnavailable(AgentAim.Clip("fq-clip-1"));
        editor.Undo();
        Assert.Equal(missing, editor.Notice);
        Assert.True(editor.HasEditorNotice);
        Assert.Equal(AgentChatViewModel.PictureUnavailableNotice, chat.Notice?.Text);
        Assert.Equal(EditorViewModel.RestoreRoomNotice, chat.RestoreWarningLine?.Text);
        Assert.False(bar.IsOpen);
        chat.ShowChanges = true;
        Assert.True(bar.IsOpen);
        Assert.Equal(missing, editor.Notice);
        chat.ShowChanges = false;
        Assert.False(bar.IsOpen);
        Assert.Equal(missing, editor.Notice);
        Assert.True(editor.HasEditorNotice);

        const string leave = "Finish or cancel the current task before leaving this project.";
        editor.Notice = leave;
        editor.Undo();
        editor.Notice = leave;
        chat.ShowChanges = true;
        Assert.Equal(leave, editor.Notice);
        Assert.True(editor.HasEditorNotice);
        Assert.True(bar.IsOpen);
    }

    /// <summary>r23 C1 (REGRESSIONS2): a dismissed warning stays closed whatever the layout does: showing and hiding the chat
    /// column, the Changes tab, refreshes and project updates. The warning itself stays until a send, a decision or a Run on.</summary>
    [Fact]
    public async Task ADismissedRestoreWarningStaysClosedThroughLayoutChanges()
    {
        var ct = TestContext.Current.CancellationToken;
        var (editor, chat) = await ChatWhoseUndoCantFitAsync(ct);
        var bar = new RestoreInfoBar(editor);
        editor.ChatShown = false;
        editor.Undo();
        Assert.True(bar.IsOpen);
        bar.Close();
        Assert.False(editor.ShowsRestoreWarning);
        editor.ChatShown = true;
        Assert.Null(chat.RestoreWarningLine);
        chat.ShowChanges = true;
        Assert.False(bar.IsOpen);
        chat.ShowChanges = false;
        editor.ChatShown = false;
        chat.Refresh();
        chat.UpdateProject();
        Assert.False(bar.IsOpen);
        Assert.False(editor.ShowsRestoreWarning);
        Assert.Equal(EditorViewModel.RestoreRoomNotice, chat.RestoreWarning);
    }

    /// <summary>r23 C1: each refusal opens the warning again after a dismiss, on the editor's InfoBar or the chat's row, and
    /// says it once per refusal.</summary>
    [Fact]
    public async Task ANewRefusalReopensADismissedWarningAndSaysItOnce()
    {
        var ct = TestContext.Current.CancellationToken;
        var (editor, chat) = await ChatWhoseUndoCantFitAsync(ct);
        var bar = new RestoreInfoBar(editor);
        var said = new List<string>();
        chat.Announced += (_, announcement) => { if (announcement.Activity == "chat.restore") said.Add(announcement.Text); };
        editor.ChatShown = false;
        editor.Undo();
        bar.Close();
        editor.Undo();
        Assert.True(bar.IsOpen);
        Assert.Equal([EditorViewModel.RestoreRoomNotice, EditorViewModel.RestoreRoomNotice], said);
        editor.ChatShown = true;
        Assert.False(bar.IsOpen);
        chat.DismissRestoreWarning();
        Assert.Null(chat.RestoreWarningLine);
        editor.Undo();
        Assert.Equal(EditorViewModel.RestoreRoomNotice, chat.RestoreWarningLine?.Text);
        Assert.Equal(3, said.Count);
    }

    /// <summary>r20 (Z7), r23 C1: the warning shows where the transcript is. On the chat's row while the transcript shows;
    /// on the editor's InfoBar while the Changes tab is up or the chat column is hidden; a refusal on the Changes tab is said.</summary>
    [Fact]
    public async Task TheRestoreWarningFollowsTheTranscript()
    {
        var ct = TestContext.Current.CancellationToken;
        var (editor, chat) = await ChatWhoseUndoCantFitAsync(ct);
        var bar = new RestoreInfoBar(editor);
        var said = new List<string>();
        chat.Announced += (_, announcement) => said.Add(announcement.Text);
        chat.ShowChanges = true;
        editor.Undo();
        Assert.True(bar.IsOpen);
        Assert.Contains(EditorViewModel.RestoreRoomNotice, said);
        chat.ShowChanges = false;
        Assert.False(bar.IsOpen);
        Assert.Equal(EditorViewModel.RestoreRoomNotice, chat.RestoreWarningLine?.Text);
        editor.ChatShown = false;
        Assert.True(bar.IsOpen);
        editor.ChatShown = true;
        Assert.False(bar.IsOpen);
        Assert.Equal("", editor.Notice);
        // WARNINGSCARDS2: an editor line posted after the refusal and cleared since doesn't keep the warning off the editor.
        editor.Notice = "Select words to make a clip first.";
        editor.Notice = "";
        chat.ShowChanges = true;
        Assert.True(bar.IsOpen);
    }

    /// <summary>r20 (Z5), r23 C1: only a send, a decision that succeeds or a Run on that goes ahead clears the warning. A
    /// newer passing line, a refresh, a project update, a hand edit, a decision that fails and a Run on the session refuses
    /// all leave it; then a Run on that goes ahead clears it. A decision that lands is in the first test.</summary>
    [Fact]
    public async Task NothingButADecisionOrARunOnClearsTheRestoreWarning()
    {
        var ct = TestContext.Current.CancellationToken;
        var (editor, chat) = await ChatWhoseUndoCantFitAsync(ct);
        var approval = Assert.IsType<AgentChatApproval>(chat.Approval);
        await chat.RespondAsync(approval, false, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.True(chat.NeedsResumeQueued);
        editor.Undo();
        chat.PictureUnavailable(AgentAim.Clip("fq-clip-1"));
        chat.Refresh();
        chat.UpdateProject();
        Assert.True(editor.Apply(new EditOperation.Correct("fq-3", "hand edit")));
        chat.UpdateProject();
        Assert.False(chat.Decide(() => false));
        await chat.ResumeQueuedAsync("a binding from before the agent changed", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.True(chat.NeedsResumeQueued);
        Assert.Equal(AgentChatSession.AgentChangedReason, chat.Notice?.Text);
        Assert.Equal(EditorViewModel.RestoreRoomNotice, chat.RestoreWarningLine?.Text);
        await chat.ResumeQueuedAsync(chat.QueueRunOn?.Binding, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.False(chat.NeedsResumeQueued);
        Assert.Null(chat.RestoreWarning);
    }

    /// <summary>r23 C1: a send clears the warning, and so does an answer or Try Again, each of which is a send.</summary>
    [Fact]
    public async Task ASendClearsTheRestoreWarning()
    {
        var ct = TestContext.Current.CancellationToken;
        var (editor, chat) = await ChatWhoseUndoCantFitAsync(ct, fails: true);
        var bar = new RestoreInfoBar(editor);
        editor.ChatShown = false;
        editor.Undo();
        Assert.True(bar.IsOpen);
        await chat.SendAsync(new AgentRequest("Trim the ending.", []), ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Null(chat.RestoreWarning);
        Assert.False(bar.IsOpen);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        editor.Undo();
        Assert.True(bar.IsOpen);
        Assert.Equal("Try Again", chat.Notice?.Action);
        await chat.RetryAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Null(chat.RestoreWarning);
        Assert.False(bar.IsOpen);
    }

    /// <summary>r23 C7 (EE3's Windows check): with the recording unavailable the editor is read-only, and a queued row's ×
    /// still reaches the document, so a reopen doesn't bring the removed request back.</summary>
    [Fact]
    public void RemovingAQueuedRequestWithTheRecordingUnavailableReachesTheFile()
    {
        static AgentChatViewModel Open(EditorViewModel editor)
        {
            var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
            editor.Changed += (_, _) => chat.UpdateProject();
            chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, new ScriptedConnector(Array.Empty<JsonNode?>(), ConnectorId.ClaudeCode), "fixture"));
            return chat;
        }
        var rows = new[] { "Saved A", "Saved B" }.Select((text, index) => new AgentTurn($"t{index + 1}", AgentTurnKind.Agent,
            DateTimeOffset.UnixEpoch.AddSeconds(index), new(text, []), "claude-code", "fixture", "", [], AgentTurnState.Queued, [], [], []));
        var editor = new EditorViewModel(FiveQuestions() with { AgentThread = new("held", AgentMode.Propose, [.. rows]) });
        var chat = Open(editor);
        editor.SetMediaUnavailable(true);
        Assert.Equal(["Saved A", "Saved B"], chat.QueuedBubbles.Select(bubble => bubble.Text));
        Assert.True(chat.RemoveQueued(chat.QueuedBubbles.First().Id));
        Assert.Equal(["Saved B"], chat.QueuedBubbles.Select(bubble => bubble.Text));
        Assert.Equal(["Saved B"], editor.Project.AgentThread!.Turns.Where(turn => turn.State == AgentTurnState.Queued).Select(turn => turn.Request.Text));
        var reopened = Open(new EditorViewModel(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project))));
        Assert.Equal(["Saved B"], reopened.QueuedBubbles.Select(bubble => bubble.Text));
    }

    private static (EditorViewModel Editor, AgentChatViewModel Chat, AgentChatSession Session) OpenHeldQueue(Project project)
    {
        var editor = new EditorViewModel(project);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            editReason: () => editor.IsReadOnly ? "This project opened read-only, so the chat can't change it. Save a copy to edit." : null)
        { IsRelinking = () => editor.IsRelinking, WorkspaceEditor = editor };
        editor.Chat = chat;
        editor.Changed += (_, _) => chat.UpdateProject();
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, new ScriptedConnector(Array.Empty<JsonNode?>(), ConnectorId.ClaudeCode), "fixture");
        chat.AttachSession(session);
        return (editor, chat, session);
    }

    private static AgentTurn HeldRow(string id, string text, int second, params AgentEvent[] events) => new(id, AgentTurnKind.Agent,
        DateTimeOffset.UnixEpoch.AddSeconds(second), new(text, []), "claude-code", "fixture", "", [], AgentTurnState.Queued, [], [], events);

    private static IEnumerable<string> QueuedTexts(Project project)
        => project.AgentThread?.Turns.Where(turn => turn.State == AgentTurnState.Queued).Select(turn => turn.Request.Text) ?? [];

    private static async Task<Project?> Written(PendingProjectSave writes)
    {
        Project? written = null;
        await writes.FlushAsync((project, _) => { written = project; return Task.CompletedTask; }, TestContext.Current.CancellationToken);
        return written;
    }

    private static async Task<Project> ReopenAutosave(PendingProjectSave writes)
    {
        var directory = Directory.CreateTempSubdirectory("voxclip-chat-autosave-");
        try
        {
            var ct = TestContext.Current.CancellationToken;
            var path = Path.Combine(directory.FullName, "saved.voxclip");
            var store = new ProjectStore();
            await writes.FlushAsync((project, token) => store.SaveAsync(project, path, token), ct);
            return (await store.LoadAsync(path, ct)).Project;
        }
        finally { directory.Delete(recursive: true); }
    }

    private static MediaInfo Located(string path, Project project)
        => new(path, project.Media.Source.DurationSeconds, null, null, new(16, 9), null, null, false, 0, 0, 0);

    /// <summary>r24 D1 (HH1): while Locate waits for its "looks different" confirmation, a queued row's × waits too, disabled
    /// with its reason. A queue change the chat makes meanwhile, and the relink's cancel, still reach the file through the
    /// page's pending save, so a reopen finds the queue the chat shows.</summary>
    [Fact]
    public async Task TheQueuesXWaitsForALocateConfirmationAndACancelSavesTheQueueAsShown()
    {
        var (editor, chat, session) = OpenHeldQueue(FiveQuestions() with
        {
            AgentThread = new("held", AgentMode.Propose, [HeldRow("t1", "Saved A", 1), HeldRow("t2", "Saved B", 2), HeldRow("t3", "Saved C", 3)]),
        });
        editor.SetMediaUnavailable(true);
        var writes = new PendingProjectSave(editor.Project, editor.MarkSaved);
        var picks = new Queue<string?>(["chosen.mp4", null]);
        string? reason = null;
        var removed = true;
        var relinked = await editor.RelinkAsync(new global::VoxClip.Ui.Tests.RelinkViewModelTests.Store(different: true), "project.voxclip",
            () => Task.FromResult(picks.Dequeue()), selected => Task.FromResult(Located(selected, editor.Project)), () =>
            {
                reason = chat.RemoveQueuedReason("t1");
                removed = chat.RemoveQueued("t1");
                // A change the chat makes on its own while the confirmation waits.
                Assert.True(session.RemoveQueued("t3"));
                return Task.FromResult(false);
            }, TestContext.Current.CancellationToken);
        Assert.False(relinked);
        Assert.Equal(AgentChatViewModel.RelinkingQueueReason, reason);
        Assert.False(removed);
        Assert.Null(chat.RemoveQueuedReason("t1"));
        Assert.Equal(["Saved A", "Saved B"], chat.QueuedBubbles.Select(bubble => bubble.Text));
        writes = editor.WritesAfterRelink(writes, relinked);
        var file = Assert.IsType<Project>(await Written(writes));
        Assert.Equal(["Saved A", "Saved B"], QueuedTexts(file));
        var (_, reopened, _) = OpenHeldQueue(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(file)));
        Assert.Equal(["Saved A", "Saved B"], reopened.QueuedBubbles.Select(bubble => bubble.Text));
    }

    /// <summary>r24 D1 (HH1): a queue change the chat makes while the relink's own save is awaited survives its success, and
    /// the page's pending save writes it after that save.</summary>
    [Fact]
    public async Task AQueueChangeDuringASuccessfulRelinkSurvivesAndIsSaved()
    {
        var (editor, chat, session) = OpenHeldQueue(FiveQuestions() with
        {
            AgentThread = new("held", AgentMode.Propose, [HeldRow("t1", "Saved A", 1), HeldRow("t2", "Saved B", 2)]),
        });
        editor.SetMediaUnavailable(true);
        var writes = new PendingProjectSave(editor.Project, editor.MarkSaved);
        var picks = new Queue<string?>(["chosen.mp4"]);
        var store = new global::VoxClip.Ui.Tests.RelinkViewModelTests.Store(different: false, whileSaving: () => Assert.True(session.RemoveQueued("t1")));
        var relinked = await editor.RelinkAsync(store, "project.voxclip", () => Task.FromResult(picks.Dequeue()),
            selected => Task.FromResult(Located(selected, editor.Project)), () => throw new InvalidOperationException(), TestContext.Current.CancellationToken);
        Assert.True(relinked);
        Assert.False(editor.IsReadOnly);
        Assert.Equal(["Saved B"], chat.QueuedBubbles.Select(bubble => bubble.Text));
        Assert.Equal(["Saved B"], QueuedTexts(editor.Project));
        writes = editor.WritesAfterRelink(writes, relinked);
        var file = Assert.IsType<Project>(await Written(writes));
        Assert.Equal("chosen.mp4", file.Media.Source.AbsolutePath);
        Assert.Equal(["Saved B"], QueuedTexts(file));
        var (_, reopened, _) = OpenHeldQueue(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(file)));
        Assert.Equal(["Saved B"], reopened.QueuedBubbles.Select(bubble => bubble.Text));
    }

    [Fact]
    public async Task LocateKeepsTheFirstReceiptOnItsLiveRow()
    {
        var (editor, _, _) = OpenHeldQueue(FiveQuestions() with
        {
            AgentThread = new("held", AgentMode.Propose, [HeldRow("q1", "Saved A", 1)]),
        });
        editor.SetMediaUnavailable(true);
        var writes = new PendingProjectSave(editor.Project, editor.MarkSaved);
        string? liveId = null;
        var store = new global::VoxClip.Ui.Tests.RelinkViewModelTests.Store(different: false, whileSaving: () =>
        {
            var charged = AgentOffers.RecordCharge(editor.Project, "gone", "Learning for music-bed", 0.03m, DateTimeOffset.UtcNow, AgentMode.Propose);
            liveId = Assert.Single(charged.AgentThread!.Turns, row => row.Events.Count > 0).Id;
            Assert.True(editor.ReplaceChatProject(charged, "Chat purchase"));
        });
        var relinked = await editor.RelinkAsync(store, "project.voxclip", () => Task.FromResult<string?>("chosen.mp4"),
            selected => Task.FromResult(Located(selected, editor.Project)), () => throw new InvalidOperationException(), TestContext.Current.CancellationToken);
        Assert.True(relinked);
        var saved = await ReopenAutosave(editor.WritesAfterRelink(writes, relinked));
        Assert.Equal(liveId, Assert.Single(saved.AgentThread!.Turns, row => row.Events.Count > 0).Id);
    }

    [Fact]
    public async Task LocateKeepsWaitingRowsInterleavedWithHistory()
    {
        var history = HeldRow("h1", "Finished", 2) with { State = AgentTurnState.Kept };
        var (editor, _, _) = OpenHeldQueue(FiveQuestions() with
        {
            AgentThread = new("held", AgentMode.Propose, [HeldRow("q1", "Saved A", 1), history, HeldRow("q2", "Saved B", 3)]),
        });
        editor.SetMediaUnavailable(true);
        Assert.True(await editor.RelinkAsync(new global::VoxClip.Ui.Tests.RelinkViewModelTests.Store(different: false), "project.voxclip",
            () => Task.FromResult<string?>("chosen.mp4"), selected => Task.FromResult(Located(selected, editor.Project)),
            () => throw new InvalidOperationException(), TestContext.Current.CancellationToken));
        Assert.Equal(["q1", "h1", "q2"], editor.Project.AgentThread!.Turns.Select(row => row.Id));
    }

    /// <summary>r26 F4 (LL2): a learning's receipt and a run's stop row reach the editor while Locate's own save is awaited.
    /// The relink keeps both when it installs its result, as the chat's row merge takes them, and the page's save writes
    /// them: each is in the file once, and again after a reopen.</summary>
    [Fact]
    public async Task AReceiptAndAStopRowDuringASuccessfulRelinkSurviveAndAreSaved()
    {
        var running = HeldRow("r1", "Tighten clip one", 0) with { State = AgentTurnState.Running };
        var (editor, chat, _) = OpenHeldQueue(FiveQuestions() with
        {
            AgentThread = new("held", AgentMode.Propose, [running, HeldRow("t1", "Saved A", 1)]),
        });
        static int Receipts(Project project) => project.AgentThread!.Turns.SelectMany(turn => turn.Events).Count(item => item.Kind == AgentEventKind.Bought);
        static AgentTurnState First(Project project) => project.AgentThread!.Turns.Single(turn => turn.Id == "r1").State;
        editor.SetMediaUnavailable(true);
        var writes = new PendingProjectSave(editor.Project, editor.MarkSaved);
        var picks = new Queue<string?>(["chosen.mp4"]);
        var store = new global::VoxClip.Ui.Tests.RelinkViewModelTests.Store(different: false, whileSaving: () =>
        {
            ((ILearningsChat)chat).RecordCharge(editor.Project.Id, "r1", "music-bed", 0.03m);
            var thread = editor.Project.AgentThread!;
            var stopped = editor.Project with
            {
                AgentThread = thread with { Turns = [.. thread.Turns.Select(turn => turn.Id == "r1" ? turn with { State = AgentTurnState.Stopped } : turn)] },
            };
            Assert.True(editor.ReplaceChatProject(stopped, "Chat update"));
        });
        var relinked = await editor.RelinkAsync(store, "project.voxclip", () => Task.FromResult(picks.Dequeue()),
            selected => Task.FromResult(Located(selected, editor.Project)), () => throw new InvalidOperationException(), TestContext.Current.CancellationToken);
        Assert.True(relinked);
        Assert.Equal(1, Receipts(editor.Project));
        Assert.Equal(AgentTurnState.Stopped, First(editor.Project));
        writes = editor.WritesAfterRelink(writes, relinked);
        var reopened = await ReopenAutosave(writes);
        Assert.Equal("chosen.mp4", reopened.Media.Source.AbsolutePath);
        Assert.Equal(1, Receipts(reopened));
        Assert.Equal(AgentTurnState.Stopped, First(reopened));
        Assert.Equal(["Saved A"], QueuedTexts(reopened));
    }

    /// <summary>r26 F2 (LL3): Locate succeeds, then Run on sends the waiting request. The chat's session has the relinked
    /// project before anything goes out, though the writability change already rendered it, so the run's row is written on
    /// the relinked project: the editor and the saved file keep the new path, and the file has the run's row.</summary>
    [Fact]
    public async Task RunOnAfterLocateKeepsTheNewRecordingPath()
    {
        var ct = TestContext.Current.CancellationToken;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(Completion(model))) { AuthMethod = "plan" };
        var (editor, chat) = OpenWired(FiveQuestions() with
        {
            AgentThread = new("held", AgentMode.Propose, [HeldRow("t1", "Saved A", 1)]),
        }, connector);
        editor.SetMediaUnavailable(true);
        var picks = new Queue<string?>(["chosen.mp4"]);
        var store = new global::VoxClip.Ui.Tests.RelinkViewModelTests.Store(different: false);
        Assert.True(await editor.RelinkAsync(store, "project.voxclip", () => Task.FromResult(picks.Dequeue()),
            selected => Task.FromResult(Located(selected, editor.Project)), () => throw new InvalidOperationException(), ct));
        Assert.Equal("chosen.mp4", editor.Project.Media.Source.AbsolutePath);

        var writes = new PendingProjectSave(editor.Project, editor.MarkSaved);
        await chat.ResumeQueuedAsync(ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct);
        Assert.Single(connector.Requests);
        Assert.Equal("chosen.mp4", editor.Project.Media.Source.AbsolutePath);
        writes.Mark(editor.Project);
        var file = await ReopenAutosave(writes);
        Assert.Equal("chosen.mp4", file.Media.Source.AbsolutePath);
        Assert.Contains(file.AgentThread!.Turns, turn => turn.Request.Text == "Saved A" && turn.State != AgentTurnState.Queued);
    }

    /// <summary>r26 F3 (LL4): a thread whose only rows are waiting requests still takes a mode change. The first request is
    /// stopped in its check, the mode becomes Claude does it all, and Run on sends the request in that mode; the file keeps
    /// the mode. The same holds on that thread reopened from its file.</summary>
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AModeChangeOnAQueueOnlyThreadIsSavedAndUsed(bool reopen)
    {
        var ct = TestContext.Current.CancellationToken;
        const string ClaudeRule = "Claude mode: answer any questions yourself.";
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checkedIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(Completion(model)))
        {
            AuthMethod = "plan",
            StatusProbe = async (call, token) =>
            {
                if (call == 1)
                {
                    checking.TrySetResult();
                    await checkedIn.Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        var (editor, chat) = OpenWired(FiveQuestions() with { AgentThread = null }, connector);
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        var sending = chat.SendAsync("Tighten clip one", ct);
        try
        {
            await checking.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.Stop();
        }
        finally { checkedIn.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct);
        Assert.Equal(["Tighten clip one"], QueuedTexts(editor.Project));
        Assert.Equal(AgentMode.Propose, editor.Project.AgentThread!.Mode);
        if (reopen)
            (editor, chat) = OpenWired(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project)), connector);

        Assert.True(chat.SetMode(AgentMode.Claude));
        Assert.Equal(AgentMode.Claude, editor.Project.AgentThread!.Mode);
        await chat.ResumeQueuedAsync(ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct);
        var sent = Assert.Single(connector.Requests);
        Assert.Contains(ClaudeRule, sent.Instruction, StringComparison.Ordinal);
        var file = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project));
        Assert.Equal(AgentMode.Claude, file.AgentThread!.Mode);
    }

    /// <summary>An editor and its chat wired as the page wires them (r25 E1): the chat reads the editor's one predicate, and
    /// the editor tells the chat when it may have changed.</summary>
    private static (EditorViewModel Editor, AgentChatViewModel Chat) OpenWired(Project project, ScriptedConnector connector, int stepBudget = 8)
    {
        var editor = new EditorViewModel(project);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            editReason: () => editor.IsReadOnly ? "This project opened read-only, so the chat can't change it. Save a copy to edit." : null)
        { IsRelinking = () => editor.IsRelinking, WorkspaceEditor = editor };
        editor.Chat = chat;
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: stepBudget));
        return (editor, chat);
    }

    private const string RecordingMissingReason = "Locate the recording to chat. Your edits are all here.";
    private const string StoppedRecordingMissing = "Stopped: the recording is missing.";

    /// <summary>r25 E1 (MERGE1, ACCEPTANCE1; replaces r24 D8's admission undo): R runs and Q waits behind it when the
    /// recording goes missing. The chat pauses at once: R stops, with "Stopped: the recording is missing.", and its stopped
    /// row reaches the document; Q never goes out and waits behind Run on, which waits with the reason. A save keeps both.
    /// Locate clears the line, and Run on sends Q once.</summary>
    [Fact]
    public async Task AMissingRecordingPausesTheChatUntilLocate()
    {
        var ct = TestContext.Current.CancellationToken;
        const string Q = "Then trim the ending";
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var calls = new List<string>();
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, cancellation) =>
        {
            lock (calls) calls.Add(request.Instruction);
            if (request.Instruction.Contains("Tighten Clip 1", StringComparison.Ordinal))
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(cancellation);
            }
            return Completion(model);
        }) { AuthMethod = "plan" };
        int SentQ() { lock (calls) return calls.Count(call => call.Contains($"\"{Q}\"", StringComparison.Ordinal)); }
        AgentTurnState? First(Project project) => project.AgentThread?.Turns.Single(turn => turn.Request.Text == "Tighten Clip 1").State;
        var (editor, chat) = OpenWired(FiveQuestions(), connector);
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        var first = chat.SendAsync("Tighten Clip 1", ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.SetAim(AgentAim.Clip("fq-clip-1"));
            await chat.SendAsync(Q, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Equal([Q], chat.QueuedBubbles.Select(bubble => bubble.Text));
            editor.SetMediaUnavailable(true);
            // It stops at once, as Stop does: the reply still on its way is never used.
            Assert.Equal(StoppedRecordingMissing, chat.Notice?.Text);
        }
        finally { release.TrySetResult(); }
        await first.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct);
        Assert.Equal(0, SentQ());
        Assert.Equal(StoppedRecordingMissing, chat.Notice?.Text);
        Assert.Equal([Q], chat.QueuedBubbles.Select(bubble => bubble.Text));
        Assert.True(chat.NeedsResumeQueued);
        Assert.Equal(RecordingMissingReason, chat.SendReason);
        Assert.Equal(AgentTurnState.Stopped, First(editor.Project));
        Assert.Equal([Q], QueuedTexts(editor.Project));
        await chat.ResumeQueuedAsync(ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct);
        Assert.Equal(0, SentQ());
        var file = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project));
        Assert.Equal(AgentTurnState.Stopped, First(file));
        Assert.Equal([Q], QueuedTexts(file));

        editor.SetMediaUnavailable(false);
        Assert.DoesNotContain(StoppedRecordingMissing, chat.Notice?.Text ?? "");
        Assert.NotEqual(RecordingMissingReason, chat.SendReason);
        await chat.ResumeQueuedAsync(ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct);
        Assert.Equal(1, SentQ());
        Assert.Empty(chat.QueuedBubbles);
    }

    /// <summary>r25 E1 (II8): a request still in its connector check when the recording goes missing goes back behind Run on
    /// with its queued row. It isn't consumed, quoted or removed, and after Locate, Run on sends it once.</summary>
    [Fact]
    public async Task ACheckInFlightGoesBehindRunOnWhenTheRecordingGoesMissing()
    {
        var ct = TestContext.Current.CancellationToken;
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checkedIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(Completion(model)))
        {
            AuthMethod = "plan",
            StatusProbe = async (call, token) =>
            {
                if (call == 1)
                {
                    checking.TrySetResult();
                    await checkedIn.Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        var (editor, chat) = OpenWired(FiveQuestions(), connector);
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        var sending = chat.SendAsync("Tighten clip one", ct);
        try
        {
            await checking.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            editor.SetMediaUnavailable(true);
        }
        finally { checkedIn.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct);
        Assert.Empty(connector.Requests);
        Assert.Equal(["Tighten clip one"], chat.QueuedBubbles.Select(bubble => bubble.Text));
        Assert.True(chat.NeedsResumeQueued);
        Assert.Equal(["Tighten clip one"], QueuedTexts(editor.Project));
        Assert.Empty(chat.QuoteRows);

        editor.SetMediaUnavailable(false);
        await chat.ResumeQueuedAsync(ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct);
        Assert.Single(connector.Requests);
        Assert.Empty(chat.QueuedBubbles);
    }

    /// <summary>r25 JJ2: the first request of a project that never had a chat is held in its check when the recording goes
    /// missing. Creating a thread that holds only that waiting row is a queue change, so the editor takes the row: a save
    /// and a reopen with the recording back still hold the request, and Run on sends it once.</summary>
    [Fact]
    public async Task AHeldFirstCheckReachesTheFileThroughSaveAndReopen()
    {
        var ct = TestContext.Current.CancellationToken;
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checkedIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(Completion(model)))
        {
            AuthMethod = "plan",
            StatusProbe = async (call, token) =>
            {
                if (call == 1)
                {
                    checking.TrySetResult();
                    await checkedIn.Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        var (editor, chat) = OpenWired(FiveQuestions() with { AgentThread = null }, connector);
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        var sending = chat.SendAsync("Tighten clip one", ct);
        try
        {
            await checking.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            editor.SetMediaUnavailable(true);
        }
        finally { checkedIn.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct);
        Assert.Empty(connector.Requests);
        Assert.Equal(["Tighten clip one"], QueuedTexts(editor.Project));
        var file = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project));
        Assert.Equal(["Tighten clip one"], QueuedTexts(file));

        var (_, reopened) = OpenWired(file, connector);
        Assert.Equal(["Tighten clip one"], reopened.QueuedBubbles.Select(bubble => bubble.Text));
        await reopened.ResumeQueuedAsync(ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await reopened.WaitUntilIdleAsync(ct);
        Assert.Single(connector.Requests);
    }

    /// <summary>r25 E1 (JJ6): a turn stops at its step limit and shows Continue. Continue's check is still out when the
    /// recording goes missing. The chat doesn't call itself full and offers no Try Again: the turn keeps its checkpoint and
    /// its Continue, which waits with the reason. After Locate, Continue in the same session sends once more.</summary>
    [Fact]
    public async Task ContinueAfterLocateResumesTheTurnInTheSameSession()
    {
        var ct = TestContext.Current.CancellationToken;
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checkedIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(Completion(model, done: false)))
        {
            AuthMethod = "plan",
            StatusProbe = async (call, token) =>
            {
                if (call == 2)
                {
                    checking.TrySetResult();
                    await checkedIn.Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        var (editor, chat) = OpenWired(FiveQuestions(), connector, stepBudget: 1);
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        await chat.SendAsync("Tighten clip one", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct);
        Assert.Equal("Continue", chat.Notice?.Action);
        Assert.Single(connector.Requests);

        var resuming = chat.ContinueAsync(ct);
        try
        {
            await checking.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            editor.SetMediaUnavailable(true);
        }
        finally { checkedIn.TrySetResult(); }
        await resuming.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct);
        Assert.Single(connector.Requests);
        Assert.NotEqual(AgentChatSession.ChatFullReason, chat.Notice?.Text);
        Assert.Equal("Continue", chat.Notice?.Action);
        Assert.Equal(RecordingMissingReason, chat.SendReason);
        Assert.Contains(AgentChatViewModel.StoppedRecordingMissing, chat.Notice?.Text);
        Assert.Equal(RecordingMissingReason, chat.Notice?.ActionReason);

        editor.SetMediaUnavailable(false);
        Assert.Equal("Continue", chat.Notice?.Action);
        Assert.DoesNotContain(AgentChatViewModel.StoppedRecordingMissing, chat.Notice?.Text ?? "");
        Assert.Null(chat.Notice?.ActionReason);
        await chat.ContinueAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct);
        Assert.Equal(2, connector.Requests.Count);
    }

    /// <summary>Continue is held by a missing recording and comes back with Locate. A later request then fails after it went out,
    /// and another one works: the Continue that remains is the held turn's, and it never sends the failed request again.</summary>
    [Fact]
    public async Task ContinueAfterLocateNeverResendsALaterFailedRequest()
    {
        var ct = TestContext.Current.CancellationToken;
        var limit = TimeSpan.FromSeconds(60);
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checkedIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int held = 0, failed = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, _) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("Tighten clip one", StringComparison.Ordinal))
                return Task.FromResult(Completion(model, done: Interlocked.Increment(ref held) > 1));
            if (!message.Contains("Tighten clip two", StringComparison.Ordinal)) return Task.FromResult(Completion(model));
            Interlocked.Increment(ref failed);
            return Task.FromException<RawCompletion>(new InvalidOperationException("The agent dropped the connection."));
        })
        {
            StatusProbe = async (call, token) =>
            {
                if (call == 2)
                {
                    checking.TrySetResult();
                    await checkedIn.Task.WaitAsync(limit, token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        var (editor, chat) = OpenWired(FiveQuestions(), connector, stepBudget: 1);
        async Task IdleAsync(Task work)
        {
            await work.WaitAsync(limit, ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(limit, ct);
        }
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        await IdleAsync(chat.SendAsync("Tighten clip one", ct));
        var resuming = chat.ContinueAsync(ct);
        try
        {
            await checking.Task.WaitAsync(limit, ct);
            editor.SetMediaUnavailable(true);
        }
        finally { checkedIn.TrySetResult(); }
        await IdleAsync(resuming);
        editor.SetMediaUnavailable(false);
        Assert.Equal("Continue", chat.Notice?.Action);

        chat.SetAim(AgentAim.Clip("fq-clip-2"));
        await IdleAsync(chat.SendAsync("Tighten clip two", ct));
        Assert.Equal("Try Again", chat.Notice?.Action);
        chat.SetAim(AgentAim.Clip("fq-clip-3"));
        await IdleAsync(chat.SendAsync("Tighten clip three", ct));
        Assert.Equal("Continue", chat.Notice?.Action);
        await IdleAsync(chat.ContinueAsync(ct));
        Assert.Equal((2, 1), (held, failed));
        Assert.Null(chat.Notice?.Action);
    }

    /// <summary>r25 E1 (MERGE2; replaces r24 D7's receipt-row hold): an older project's waiting row can hold a receipt. Its ×
    /// works with the recording unavailable: the receipt moves into the history, and the file and a reopen count it once.</summary>
    [Fact]
    public void AQueuedRowWithAReceiptLeavesWithTheRecordingMissing()
    {
        var kept = new AgentTurn("h1", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Add music", []), "claude-code", "fixture", "Added.", [],
            AgentTurnState.Kept, [], [], []);
        var receipt = new AgentEvent(AgentEventKind.Bought, "Add music", "Clip 1", DateTimeOffset.UnixEpoch);
        var (editor, chat, _) = OpenHeldQueue(FiveQuestions() with
        {
            AgentThread = new("held", AgentMode.Propose, [kept, HeldRow("t1", "Saved A", 1, receipt), HeldRow("t2", "Saved B", 2)]),
        });
        static int Receipts(Project project) => project.AgentThread!.Turns.SelectMany(turn => turn.Events).Count(item => item.Kind == AgentEventKind.Bought);
        editor.SetMediaUnavailable(true);
        Assert.Null(chat.RemoveQueuedReason("t1"));
        Assert.True(chat.RemoveQueued("t1"));
        Assert.Equal(["Saved B"], chat.QueuedBubbles.Select(bubble => bubble.Text));
        Assert.Equal(["Saved B"], QueuedTexts(editor.Project));
        Assert.Equal(1, Receipts(editor.Project));
        var file = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project));
        Assert.Equal(1, Receipts(file));
        Assert.Single(file.AgentThread!.Turns.Single(turn => turn.Id == "h1").Events);
        var (_, reopened, _) = OpenHeldQueue(file);
        Assert.Equal(["Saved B"], reopened.QueuedBubbles.Select(bubble => bubble.Text));
    }

    /// <summary>r25 E5: a waiting row's × follows its reason while the row is shown. The row carries the reason, so a changed
    /// reason is a changed row and the list replaces the button on screen; the keyed working list sets it on every update.
    /// A missing recording doesn't hold the ×, a relink waiting for its confirmation does.</summary>
    [Fact]
    public async Task AQueuedRowsRemoveReasonFollowsTheRelinkAndTheRecording()
    {
        var (editor, chat, _) = OpenHeldQueue(FiveQuestions() with
        {
            AgentThread = new("held", AgentMode.Propose, [HeldRow("t1", "Saved A", 1)]),
        });
        var shown = Assert.Single(chat.QueuedBubbles);
        Assert.Null(shown.RemoveReason);
        editor.SetMediaUnavailable(true);
        Assert.Equal(shown, Assert.Single(chat.QueuedBubbles));
        AgentQueuedBubble? relinking = null;
        var picks = new Queue<string?>(["chosen.mp4", null]);
        await editor.RelinkAsync(new global::VoxClip.Ui.Tests.RelinkViewModelTests.Store(different: true), "project.voxclip",
            () => Task.FromResult(picks.Dequeue()), selected => Task.FromResult(Located(selected, editor.Project)), () =>
            {
                relinking = Assert.Single(chat.QueuedBubbles);
                return Task.FromResult(false);
            }, TestContext.Current.CancellationToken);
        Assert.NotNull(relinking);
        Assert.NotEqual(shown, relinking);
        Assert.Equal(AgentChatViewModel.RelinkingQueueReason, relinking.RemoveReason);
        Assert.Equal(shown, Assert.Single(chat.QueuedBubbles));
    }

    /// <summary>r18 (WINFIXES3), r17 R1 in the chat: a promoted marked steer stopped while its frame is taken comes back in
    /// the quote. Dismissed, it is gone from the quote, and its text still never goes out in the next request.</summary>
    [Fact]
    public async Task ADismissedStoppedSteerNeverGoesOutWithTheNextMessage()
    {
        var ct = TestContext.Current.CancellationToken;
        const string steer = "Blur the logo.";
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(JsonNode.Parse("""{"say":"Tidied the clip.","calls":[],"done":true}""")!, model);
            },
            (_, model, _) => Task.FromResult(Completion(JsonNode.Parse("""{"say":"The ending is already tight.","calls":[],"done":true}""")!, model)),
        }) { SupportsImages = true };
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 1);
        session.MarkedFrame = async (_, token) =>
        {
            framing.TrySetResult();
            await framed.Task.WaitAsync(token);
            return new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        };
        chat.AttachSession(session);
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        var sending = chat.SendAsync("Tidy this clip.", ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            var mark = Assert.IsType<AgentAim>(AgentAim.Mark("fq-clip-1", 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), editor.Project));
            await chat.SendAsync(new AgentRequest(steer, [], mark), steer: true, ct: ct);
            // The turn ends at its one step, so the steer goes out as its own request and is stopped while its frame is taken.
            release.TrySetResult();
            await framing.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.Stop();
        }
        finally
        {
            release.TrySetResult();
            framed.TrySetResult();
        }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Single(connector.Requests);
        Assert.Equal([steer], QuoteTexts(chat));
        Assert.True(chat.DismissQuoted(chat.QuoteRows[0].Entry.Key));
        Assert.Empty(chat.QuoteRows);
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        await chat.SendAsync("Tighten the ending.", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("Tighten the ending.", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(steer, connector.Requests[^1].Instruction, StringComparison.Ordinal);
    }

    /// <summary>r18 (RULEHOLES5): a card blocked by a running request names that request's scope. A full-take question,
    /// open while a Clip 2 request takes its marked picture and hasn't gone out, says Claude is working on Clip 2, not on
    /// the full take.</summary>
    [Fact]
    public async Task ABlockedCardNamesTheScopeOfTheRequestRunning()
    {
        var ct = TestContext.Current.CancellationToken;
        var framing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector([asking, done]) { SupportsImages = true };
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture");
        chat.AttachSession(session);
        chat.SetAim(null);
        await chat.SendAsync("Tighten the opening.", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.UpdateProject();
        var card = Assert.Single(chat.OpenQuestions);
        Assert.IsType<AgentChatScope.WholeProject>(card.Scope);
        session.MarkedFrame = async (_, token) =>
        {
            framing.TrySetResult();
            await framed.Task.WaitAsync(token);
            return null;
        };
        chat.SetAim(AgentAim.Mark("fq-clip-2", 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), editor.Project));
        var blurring = chat.SendAsync("Blur this.", ct);
        try
        {
            await framing.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Equal(["Clip 2"], chat.WorkingRows.Select(row => row.ScopeLabel));
            chat.UpdateProject();
            Assert.Contains(chat.OpenQuestions, open => open.Turn == card.Turn);
            Assert.Equal("Claude is working on Clip 2.", chat.QuestionReason(card.Turn));
        }
        finally { framed.TrySetResult(); }
        await blurring.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
    }

    /// <summary>r19 (W2): an answer that failed before it went out holds its card while Try Again offers it: the card says
    /// why and can't answer, Try Again sends the answer once with its question, and the card closes. Once Try Again isn't
    /// offered any more (another request ended after it), the card answers again (r18 V4).</summary>
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AnAnswerThatFailedBeforeItWentOutHoldsItsCardForTryAgain(bool tryAgain)
    {
        var ct = TestContext.Current.CancellationToken;
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector([asking, done, done]) { SupportsImages = true };
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture");
        chat.AttachSession(session);
        chat.SetAim(AgentAim.Clip("fq-clip-2"));
        await chat.SendAsync("Tighten the opening.", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.UpdateProject();
        var card = Assert.Single(chat.OpenQuestions);
        session.MarkedFrame = (_, _) => Task.FromException<LlmImage?>(new IOException("The frame couldn't be read."));
        chat.SetAim(AgentAim.Mark("fq-clip-2", 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), editor.Project));
        var answer = Assert.IsType<AgentRequest>(chat.TakeAnswer(card.Turn, "Warm"));
        await chat.SendAsync(answer, ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        session.MarkedFrame = null;
        chat.UpdateProject();
        Assert.Single(connector.Requests);
        Assert.Equal(AgentTurnState.Failed, editor.Project.AgentThread!.Turns[^1].State);
        Assert.Equal("Try Again", chat.Notice?.Action);
        Assert.Equal(AgentChatViewModel.AnswerAwaitsTryAgainReason, chat.QuestionReason(card.Turn));
        Assert.DoesNotContain(chat.AnswerableQuestions, open => open.Turn == card.Turn);
        Assert.Null(chat.TakeAnswer(card.Turn, "Crisp"));
        if (tryAgain)
        {
            await chat.RetryAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.UpdateProject();
            Assert.Equal(2, connector.Requests.Count);
            Assert.Contains("You asked: \u201CPick a tone\u201D My answer: Warm", connector.Requests[^1].Instruction, StringComparison.Ordinal);
            Assert.Equal("A later request came after this question.", chat.QuestionReason(card.Turn));
            return;
        }
        // Another request ends after it: Try Again isn't offered any more, so the card answers again.
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        await chat.SendAsync("Trim the pauses.", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.UpdateProject();
        Assert.NotEqual("Try Again", chat.Notice?.Action);
        Assert.Null(chat.QuestionReason(card.Turn));
        var again = Assert.IsType<AgentRequest>(chat.TakeAnswer(card.Turn, "Crisp"));
        await chat.SendAsync(again, ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(3, connector.Requests.Count);
        Assert.Contains("You asked: \u201CPick a tone\u201D My answer: Crisp", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain("Warm", connector.Requests[^1].Instruction.Split("My answer:")[^1], StringComparison.Ordinal);
    }

    /// <summary>r19 (W1 U2): a pending marked steer never moves its row. Clip 2 has a question open; a send on Clip 1 is
    /// steered with a picture mark on Clip 2. A hand edit during the picture capture, then Stop before the steer goes out,
    /// and Undo of the edit: the steer is quoted, the stopped row keeps Clip 1, and Clip 2's card stays answerable. A hand
    /// edit's Undo keeps the live chat here, so the row Undo leaves is the one Stop saved.</summary>
    [Fact]
    public async Task AMarkedSteerStoppedDuringItsCaptureNeverMovesTheRowThroughUndo()
    {
        var ct = TestContext.Current.CancellationToken;
        var stepping = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var stepped = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var working = JsonNode.Parse("""{"say":"Working.","calls":[],"done":false}""")!;
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector([
            (_, model, _) => Task.FromResult(new RawCompletion(null, asking, model, new StopKind.Complete(), null, null)),
            async (_, model, token) =>
            {
                stepping.TrySetResult();
                await stepped.Task.WaitAsync(token);
                return new RawCompletion(null, working, model, new StopKind.Complete(), null, null);
            },
            (_, model, _) => Task.FromResult(new RawCompletion(null, done, model, new StopKind.Complete(), null, null))]) { SupportsImages = true };
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture");
        chat.AttachSession(session);
        chat.SetAim(AgentAim.Clip("fq-clip-2"));
        await chat.SendAsync("Tighten the opening.", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.UpdateProject();
        var card = Assert.Single(chat.OpenQuestions);
        session.MarkedFrame = async (_, token) =>
        {
            framing.TrySetResult();
            await framed.Task.WaitAsync(token);
            return null;
        };
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        var sending = chat.SendAsync("Trim the pauses.", ct);
        try
        {
            await stepping.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            var row = editor.Project.AgentThread!.Turns[^1];
            Assert.Equal(AgentAim.Clip("fq-clip-1"), row.Request.Aim);
            var mark = AgentAim.Mark("fq-clip-2", 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), editor.Project);
            await chat.SendAsync(new AgentRequest("Blur this.", [], mark), steer: true, ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            stepped.TrySetResult();
            await framing.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            // A hand edit while the marked picture is taken, then Stop before the steer goes out.
            Assert.True(editor.Apply(new EditOperation.Correct("fq-3", "hand edit")));
            chat.UpdateProject();
            chat.StopFromComposer();
            framed.TrySetResult();
            await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Equal(2, connector.Requests.Count);
            Assert.Equal(["Blur this."], QuoteTexts(chat));
            Assert.Equal(AgentAim.Clip("fq-clip-1"), editor.Project.AgentThread!.Turns.Single(turn => turn.Id == row.Id).Request.Aim);

            editor.Undo();
            chat.UpdateProject();
            Assert.False(editor.Project.Edits.Corrections.ContainsKey("fq-3"));
            var restored = editor.Project.AgentThread!.Turns.Single(turn => turn.Id == row.Id);
            Assert.Equal(AgentAim.Clip("fq-clip-1"), restored.Request.Aim);
            Assert.Equal(AgentTurnState.Stopped, restored.State);
            Assert.Equal(["Blur this."], QuoteTexts(chat));
            Assert.Contains(chat.OpenQuestions, open => open.Turn == card.Turn);
            Assert.Null(chat.QuestionReason(card.Turn));
        }
        finally { stepped.TrySetResult(); framed.TrySetResult(); }
    }

    /// <summary>r20 Z1 (Y1, CREATORVIEW3): a steer delivered at the gate is on the row while its request is out. Clip 2 has a
    /// question open; a send on Clip 1 is steered to Clip 2 and the next check passes. While step 2's reply is held, the
    /// transcript, the Working row and the clip highlight say Clip 2 and Clip 2's card is closed. A hand edit there, Stop
    /// and Undo keep the row on Clip 2.</summary>
    [Fact]
    public async Task ADeliveredSteerIsOnTheRowAndTheWorkingRowWhileItsRequestIsOut()
    {
        var ct = TestContext.Current.CancellationToken;
        var firstEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var firstRelease = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var secondEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var secondRelease = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var working = JsonNode.Parse("""{"say":"Working.","calls":[],"done":false}""")!;
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector([
            (_, model, _) => Task.FromResult(new RawCompletion(null, asking, model, new StopKind.Complete(), null, null)),
            async (_, model, token) =>
            {
                firstEntered.TrySetResult();
                await firstRelease.Task.WaitAsync(token);
                return new RawCompletion(null, working, model, new StopKind.Complete(), null, null);
            },
            async (_, model, token) =>
            {
                secondEntered.TrySetResult();
                await secondRelease.Task.WaitAsync(token);
                return new RawCompletion(null, working, model, new StopKind.Complete(), null, null);
            },
            (_, model, _) => Task.FromResult(new RawCompletion(null, done, model, new StopKind.Complete(), null, null))]);
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture");
        chat.AttachSession(session);
        chat.SetAim(AgentAim.Clip("fq-clip-2"));
        await chat.SendAsync("Tighten the opening.", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.UpdateProject();
        var card = Assert.Single(chat.OpenQuestions);
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        var sending = chat.SendAsync("Trim the pauses.", ct);
        try
        {
            await firstEntered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            var row = editor.Project.AgentThread!.Turns[^1];
            Assert.Equal(AgentAim.Clip("fq-clip-1"), row.Request.Aim);
            await chat.SendAsync(new AgentRequest("Work on this clip instead.", [], AgentAim.Clip("fq-clip-2")), steer: true, ct: ct)
                .WaitAsync(TimeSpan.FromSeconds(5), ct);
            firstRelease.TrySetResult();
            await secondEntered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            for (var spins = 0; spins < 200 && editor.Project.AgentThread!.Turns.Single(turn => turn.Id == row.Id).Request.Aim
                     != AgentAim.Clip("fq-clip-2"); spins++)
                await Task.Delay(10, ct);
            Assert.Equal(AgentAim.Clip("fq-clip-2"), editor.Project.AgentThread!.Turns.Single(turn => turn.Id == row.Id).Request.Aim);
            Assert.DoesNotContain(chat.OpenQuestions, open => open.Turn == card.Turn);
            Assert.Equal([row.Id], chat.WorkingRows.Select(line => line.Id));
            Assert.Equal([chat.ScopeLabel(new AgentChatScope.Clip("fq-clip-2"))], chat.WorkingRows.Select(line => line.ScopeLabel));
            Assert.Equal(["fq-clip-2"], chat.ActiveWorkerClipIds);
            // A hand edit while that request is out, then Stop and Undo.
            Assert.True(editor.Apply(new EditOperation.Correct("fq-3", "hand edit")));
            chat.UpdateProject();
            chat.StopFromComposer();
            secondRelease.TrySetResult();
            await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Equal(3, connector.Requests.Count);
            Assert.Equal(AgentAim.Clip("fq-clip-2"), editor.Project.AgentThread!.Turns.Single(turn => turn.Id == row.Id).Request.Aim);

            editor.Undo();
            chat.UpdateProject();
            Assert.False(editor.Project.Edits.Corrections.ContainsKey("fq-3"));
            Assert.Equal(AgentAim.Clip("fq-clip-2"), editor.Project.AgentThread!.Turns.Single(turn => turn.Id == row.Id).Request.Aim);
            Assert.DoesNotContain(chat.OpenQuestions, open => open.Turn == card.Turn);
        }
        finally { firstRelease.TrySetResult(); secondRelease.TrySetResult(); }
    }

    /// <summary>r20 Z4 (X6): an answer that went out keeps its card closed. Clip 1's card is answered; while the answer's
    /// first step is out, a steer moves the run to Clip 2 and goes out with step 2, and the run finishes. Clip 1's card
    /// stays closed and a second click on it sends no second answer.</summary>
    [Fact]
    public async Task AnAnswerThatWentOutKeepsItsCardClosedAfterASteerMovesItsRow()
    {
        var ct = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var working = JsonNode.Parse("""{"say":"Working.","calls":[],"done":false}""")!;
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector([
            (_, model, _) => Task.FromResult(new RawCompletion(null, asking, model, new StopKind.Complete(), null, null)),
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return new RawCompletion(null, working, model, new StopKind.Complete(), null, null);
            },
            (_, model, _) => Task.FromResult(new RawCompletion(null, done, model, new StopKind.Complete(), null, null)),
            (_, model, _) => Task.FromResult(new RawCompletion(null, done, model, new StopKind.Complete(), null, null))]);
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture");
        chat.AttachSession(session);
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        await chat.SendAsync("Tighten the opening.", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.UpdateProject();
        var card = Assert.Single(chat.OpenQuestions);
        var answering = chat.AnswerQuestionAsync(card.Turn, "Crisp", ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.SendAsync(new AgentRequest("Do the other clip too.", [], AgentAim.Clip("fq-clip-2")), steer: true, ct: ct)
                .WaitAsync(TimeSpan.FromSeconds(5), ct);
        }
        finally { release.TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.UpdateProject();
        Assert.Equal(3, connector.Requests.Count);
        Assert.Equal(AgentAim.Clip("fq-clip-2"), editor.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == "Crisp").Request.Aim);
        Assert.DoesNotContain(chat.OpenQuestions, open => open.Turn == card.Turn);
        await chat.AnswerQuestionAsync(card.Turn, "Warm", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        // The closed card sends nothing: no second request answers that question.
        Assert.Equal(3, connector.Requests.Count);
        Assert.DoesNotContain(chat.OpenQuestions, open => open.Turn == card.Turn);
    }

    /// <summary>r21 A3 (AA4, ANSWERSWARNINGS1 twin): a running answer keeps its card closed, even across Undo. Clip 1's card is
    /// answered; a steer moves the answer to Clip 2 and goes out with step 2. Ctrl-Z while step 2 is out: the card stays
    /// blocked, a second click sends nothing, and a message typed on Clip 1 waits as an ordinary message rather than
    /// answering the question again. Nothing else goes out until the answer's step ends. A Windows Undo keeps the rows the
    /// live thread still has, so the answer's row stays linked to the question; the Core twin drops the row.</summary>
    [Fact]
    public Task UndoAfterASteerMovesARunningAnswerKeepsItsCardBlocked() => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var enteredSecond = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseSecond = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var working = JsonNode.Parse("""{"say":"Working.","calls":[],"done":false}""")!;
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector([
            (_, model, _) => Task.FromResult(new RawCompletion(null, asking, model, new StopKind.Complete(), null, null)),
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return new RawCompletion(null, working, model, new StopKind.Complete(), null, null);
            },
            async (_, model, token) =>
            {
                enteredSecond.TrySetResult();
                await releaseSecond.Task.WaitAsync(token);
                return new RawCompletion(null, done, model, new StopKind.Complete(), null, null);
            },
            (_, model, _) => Task.FromResult(new RawCompletion(null, done, model, new StopKind.Complete(), null, null)),
            (_, model, _) => Task.FromResult(new RawCompletion(null, done, model, new StopKind.Complete(), null, null))]);
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture");
        chat.AttachSession(session);
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        await chat.SendAsync("Tighten the opening.", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.UpdateProject();
        var card = Assert.Single(chat.OpenQuestions);
        var cuts = editor.Project.Edits.CutWordIds;
        var word = editor.Project.Transcript!.Words[0].Id;
        Assert.True(editor.ReplaceProject(editor.Project with { Edits = editor.Project.Edits with { CutWordIds = [.. cuts, word] } }, "Cut word"));
        var answering = chat.AnswerQuestionAsync(card.Turn, "Crisp", ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.SendAsync(new AgentRequest("Do the other clip too.", [], AgentAim.Clip("fq-clip-2")), steer: true, ct: ct)
                .WaitAsync(TimeSpan.FromSeconds(5), ct);
            release.TrySetResult();
            await enteredSecond.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.UpdateProject();
            // r22 B5 (DD4): the card names where its own answer works, before and after Undo.
            var workingOn = $"Claude is working on {chat.ScopeLabel(new AgentChatScope.Clip("fq-clip-2"))}.";
            Assert.Equal(workingOn, chat.QuestionReason(card.Turn));
            editor.Undo();
            chat.UpdateProject();
            Assert.Equal(cuts, editor.Project.Edits.CutWordIds);
            Assert.Equal(workingOn, chat.QuestionReason(card.Turn));
            Assert.Empty(chat.AnswerableQuestions);
            await chat.AnswerQuestionAsync(card.Turn, "Warm", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.False(session.IsAnswerWaiting(card.Turn));
            Assert.Equal(3, connector.Requests.Count);
            chat.SetAim(AgentAim.Clip("fq-clip-1"));
            await chat.SendAsync("Make it warmer.", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            // The answer has moved to Clip 2 (#145), so Clip 1 is free: the new message goes out, and it is not another answer.
            Assert.Equal(4, connector.Requests.Count);
        }
        finally { release.TrySetResult(); releaseSecond.TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(4, connector.Requests.Count);
        chat.UpdateProject();
        Assert.Equal("A later request came after this question.", chat.QuestionReason(card.Turn));
        Assert.DoesNotContain(connector.Requests, request => request.Instruction.Contains("My answer: Warm", StringComparison.Ordinal));
        Assert.Contains("Make it warmer.", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain("You asked:", connector.Requests[^1].Instruction, StringComparison.Ordinal);
    });

    /// <summary>r21 A2 (AA1, BB6): a request the full chat refuses at its first gate comes back in the quote with its text and
    /// the chat-full reason, where Edit sends it again. Nothing reached the agent, and the failed line offers no Try Again,
    /// which would have nothing to resend. r22 (B2, DD3): after an earlier ordinary failure in the same chat, Try Again isn't
    /// offered either, so the older request can't be resent in its place.</summary>
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ARequestRefusedAtItsFirstGateIsQuotedWithoutTryAgain(bool earlierFailure)
    {
        var ct = TestContext.Current.CancellationToken;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        // A frame that sits at 0.8 s on its clip: once the earlier word is cut it sits at 0.64 s, one byte longer.
        request = request with { Aim = request.Aim! with { SourceSeconds = 6.58 } };
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, _, _) =>
            {
                await Task.Yield();
                throw new InvalidOperationException("The agent dropped the connection.");
            },
        }) { SupportsImages = true };
        var editor = new EditorViewModel(ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip")));
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture");
        chat.AttachSession(session);
        if (earlierFailure)
        {
            await chat.SendAsync(new AgentRequest("Polish the take.", []), ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.UpdateProject();
            Assert.Equal("Try Again", chat.Notice?.Action);
        }
        var sentBefore = connector.Requests.Count;
        session.MarkedFrame = (_, _) =>
        {
            // While the picture is taken: the thread fills to its limit and a cut before the frame moves the mark.
            var project = session.Project;
            var thread = project.AgentThread!;
            var pad = new AgentTurn("pad", AgentTurnKind.Agent, DateTimeOffset.FromUnixTimeSeconds(1), new("", []), "claude-code", "fixture",
                "Padded.", [], AgentTurnState.Pending, [], [], [], CompletedAt: DateTimeOffset.FromUnixTimeSeconds(1));
            var padded = thread with { Turns = [pad, .. thread.Turns] };
            var size = AgentThreadWire.Size(padded);
            padded = padded with { Turns = [pad with { Request = new(new string('x', AgentThreadWire.MaxBytes - size), []) }, .. thread.Turns] };
            session.UpdateProject(project with { AgentThread = padded, Edits = project.Edits with { CutWordIds = [.. project.Edits.CutWordIds, "w11"] } });
            return Task.FromResult<LlmImage?>(null);
        };
        await chat.SendAsync(request, ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        session.MarkedFrame = null;
        chat.UpdateProject();
        Assert.Equal(sentBefore, connector.Requests.Count);
        var entry = Assert.Single(chat.QuoteRows).Entry;
        Assert.Equal((request.Text, AgentChatSession.ChatFullReason), (entry.Request.Text, entry.Reason));
        Assert.Null(session.FailedRequest);
        Assert.NotNull(chat.Notice);
        Assert.Null(chat.Notice!.Action);
        await chat.RetryAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(sentBefore, connector.Requests.Count);
    }

    /// <summary>r18 (T4): a chat-decision Undo restores the snapshot's own rows: a stale Running row no run owns and two
    /// Queued rows, beside live ones. The running row ends Stopped, and of the queued rows only the one still waiting comes
    /// back, which is all that serializes.</summary>
    [Fact]
    public void AChatDecisionUndoStopsAStaleRunningRowAndKeepsOnlyTheWaitingQueuedRow()
    {
        static AgentTurn Row(string id, string text, string clip, AgentTurnState state) => new(id, AgentTurnKind.Agent,
            DateTimeOffset.FromUnixTimeSeconds(1_795_790_000), new(text, [], AgentAim.Clip(clip)), "claude-code", "fixture", "", [],
            state, [], [], []);
        var turns = new[]
        {
            Row("p", "Polish the opening.", "fq-clip-1", AgentTurnState.Pending),
            Row("r", "Tighten the ending.", "fq-clip-1", AgentTurnState.Running),
            Row("q1", "Make it shorter.", "fq-clip-1", AgentTurnState.Queued),
            Row("q2", "Add captions.", "fq-clip-2", AgentTurnState.Queued),
        };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(Completion(model)));
        var editor = new EditorViewModel(FiveQuestions() with { AgentThread = new("snapshot", AgentMode.Propose, turns) });
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Chat = chat;
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        Assert.Equal(["Make it shorter.", "Add captions."], chat.QueuedBubbles.Select(bubble => bubble.Text));
        chat.Keep("p");
        Assert.Equal(AgentTurnState.Running, editor.Project.AgentThread!.Turns.Single(turn => turn.Id == "r").State);
        Assert.True(chat.RemoveQueued(chat.QueuedBubbles.Single(bubble => bubble.Text == "Add captions.").Id));
        editor.Undo();
        var thread = editor.Project.AgentThread!;
        Assert.True(thread.Turns.Single(turn => turn.Id == "p").IsPending);
        Assert.Equal(AgentTurnState.Stopped, thread.Turns.Single(turn => turn.Id == "r").State);
        Assert.Equal(["q1"], thread.Turns.Where(turn => turn.State == AgentTurnState.Queued).Select(turn => turn.Id));
        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project)).AgentThread!;
        Assert.Equal(["q1"], saved.Turns.Where(turn => turn.State == AgentTurnState.Queued).Select(turn => turn.Id));
        Assert.DoesNotContain(saved.Turns, turn => turn.State == AgentTurnState.Running);
        Assert.Equal(["Make it shorter."], chat.QueuedBubbles.Select(bubble => bubble.Text));
    }

    /// <summary>r17 (R3, Q1): Ctrl-Z while a queued request is in its check keeps that request's saved row. Stop then holds it
    /// behind Run on with its row in the project, so after a reopen it is there once and Run on sends it once.</summary>
    [Fact]
    public async Task UndoDuringAQueuedRequestsCheckKeepsItsSavedRowThroughStopAndReopen()
    {
        var ct = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var finishCheck = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(done, model);
            },
            (_, model, _) => Task.FromResult(Completion(done, model)),
        })
        {
            // The second check is the queued request's own, once it is promoted.
            StatusProbe = async (count, token) =>
            {
                if (count == 2)
                {
                    checking.TrySetResult();
                    await finishCheck.Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var editor = new EditorViewModel(ProjectSerialization.Deserialize(replay["project"]!.ToJsonString()));
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        var running = chat.SendAsync(new AgentRequest("Tighten the opening.", []), ct: ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.SendAsync(new AgentRequest("Make it shorter.", []), ct: ct);
            chat.UpdateProject();
            var cuts = editor.Project.Edits.CutWordIds;
            Assert.True(editor.ReplaceProject(editor.Project with { Edits = editor.Project.Edits with { CutWordIds = [.. cuts, "w3"] } }, "Cut word"));
            release.TrySetResult();
            // The send may return only once the queue drains, so wait for the promoted request's check instead.
            await checking.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            editor.Undo();
            chat.Stop();
        }
        finally
        {
            release.TrySetResult();
            finishCheck.TrySetResult();
        }
        await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        chat.UpdateProject();
        Assert.Single(editor.Project.AgentThread!.Turns, turn => turn.State == AgentTurnState.Queued && turn.Request.Text == "Make it shorter.");
        Assert.Equal(["Make it shorter."], chat.QueuedBubbles.Select(bubble => bubble.Text));
        Assert.NotNull(chat.QueueRunOn);
        Assert.Single(connector.Requests);

        // Reopened from what it saved, the held row is there once and Run on sends it once.
        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project));
        var reopenedEditor = new EditorViewModel(saved);
        var reopened = new AgentChatViewModel(() => reopenedEditor.Project, reopenedEditor.ReplaceChatProject);
        reopenedEditor.Chat = reopened;
        var fresh = new ScriptedConnector([done]);
        reopened.AttachSession(new AgentChatSession(reopenedEditor.Project, FixtureLoader.SharedRoot, fresh, "fixture"));
        Assert.Equal(["Make it shorter."], reopened.QueuedBubbles.Select(bubble => bubble.Text));
        await reopened.ResumeQueuedAsync(reopened.QueueRunOn?.Binding, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await reopened.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Contains("Make it shorter.", Assert.Single(fresh.Requests).Instruction, StringComparison.Ordinal);
    }

    /// <summary>r17 (R12): the page closes the chat before it cancels the lifetime its sends are bound to, so closing never
    /// cancels a queued request: its saved row stays, and after a reopen Run on sends it once.</summary>
    [Fact]
    public async Task ClosingKeepsAQueuedRequestsRowAndReopenRunsItOnce()
    {
        var ct = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await Task.Delay(Timeout.Infinite, token);
                return Completion(done, model);
            },
        });
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var editor = new EditorViewModel(ProjectSerialization.Deserialize(replay["project"]!.ToJsonString()));
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        using var lifetime = new CancellationTokenSource();
        var running = chat.SendAsync(new AgentRequest("Tighten the opening.", []), ct: lifetime.Token);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.SendAsync(new AgentRequest("Make it shorter.", []), ct: lifetime.Token);
        chat.UpdateProject();

        // EditorPage.CloseAsync's order.
        chat.CloseSession();
        await lifetime.CancelAsync();
        chat.UpdateProject();
        try { await running.WaitAsync(TimeSpan.FromSeconds(5), ct); } catch (OperationCanceledException) { }
        Assert.Single(editor.Project.AgentThread!.Turns, turn => turn.State == AgentTurnState.Queued && turn.Request.Text == "Make it shorter.");

        var reopenedEditor = new EditorViewModel(ProjectSerialization.Deserialize(ProjectSerialization.Serialize(editor.Project)));
        var reopened = new AgentChatViewModel(() => reopenedEditor.Project, reopenedEditor.ReplaceChatProject);
        reopenedEditor.Chat = reopened;
        var fresh = new ScriptedConnector([done]);
        reopened.AttachSession(new AgentChatSession(reopenedEditor.Project, FixtureLoader.SharedRoot, fresh, "fixture"));
        Assert.Equal(["Make it shorter."], reopened.QueuedBubbles.Select(bubble => bubble.Text));
        await reopened.ResumeQueuedAsync(reopened.QueueRunOn?.Binding, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await reopened.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Contains("Make it shorter.", Assert.Single(fresh.Requests).Instruction, StringComparison.Ordinal);
    }

    /// <summary>r17 (R12): EditorPage.CloseAsync closes the chat session before it cancels the page's lifetime.</summary>
    [Fact]
    public void ThePageClosesTheChatBeforeItCancelsTheLifetime()
    {
        var page = File.ReadAllText(Path.Combine(Path.GetDirectoryName(SharedResources.ResolveRoot())!, "apps", "windows", "src", "VoxClip.WinUI", "Pages", "EditorPage.xaml.cs"));
        var close = page[page.IndexOf("internal async Task CloseAsync()", StringComparison.Ordinal)..];
        var session = close.IndexOf("agentChat?.CloseSession();", StringComparison.Ordinal);
        var lifetime = close.IndexOf("await lifetime.CancelAsync();", StringComparison.Ordinal);
        Assert.True(session >= 0 && lifetime >= 0);
        Assert.True(session < lifetime, "CloseAsync must close the chat session before it cancels the lifetime.");
    }

    /// <summary>#114 round 7 (control): a snapshot taken while a turn ran, restored after it finished, never brings the turn
    /// back running: no session runs it any more.</summary>
    [Fact]
    public async Task UndoToASnapshotTakenWhileATurnRanStopsIt()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(done, model);
            },
        });
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var editor = new EditorViewModel(ProjectSerialization.Deserialize(replay["project"]!.ToJsonString()));
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        var running = chat.SendAsync(new AgentRequest("Tighten the opening.", []), ct: cancellation);
        string turnId;
        IReadOnlyList<string> cuts;
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            chat.UpdateProject();
            var turn = editor.Project.AgentThread!.Turns[^1];
            Assert.Equal(AgentTurnState.Running, turn.State);
            turnId = turn.Id;
            cuts = editor.Project.Edits.CutWordIds;
            Assert.True(editor.ReplaceProject(editor.Project with { Edits = editor.Project.Edits with { CutWordIds = [.. cuts, "w3"] } }, "Cut word"));
        }
        finally { release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), cancellation);

        editor.Undo();
        Assert.Equal(cuts, editor.Project.Edits.CutWordIds);
        Assert.NotEqual(AgentTurnState.Running, editor.Project.AgentThread!.Turns.Single(turn => turn.Id == turnId).State);
    }

    /// <summary>#114 round 7, 8: steers live only in the session; one typed while the turn ran is quoted when it ends with a
    /// question, and what a save writes holds none of it.</summary>
    [Fact]
    public async Task AutosaveNeverHoldsAWaitingSteer()
    {
        var (editor, chat, _, _, _) = await EditorAskedAsync(steer: true);
        Assert.Equal(AgentChatSession.NotSentNotice([Steer()]), QuoteText(chat));
        Assert.DoesNotContain(Steer(), ProjectSerialization.Serialize(editor.Project), StringComparison.Ordinal);
    }

    /// <summary>#114 round 8: a question ends its turn, so leaving saves it as it ended; nothing is left running and nothing
    /// stops it first.</summary>
    [Fact]
    public async Task LeavingSavesTheQuestionTurnAsItEnded()
    {
        var (editor, _, _, _, said) = await EditorAskedAsync();
        var asked = editor.Project.AgentThread!.Turns[^1];
        Assert.Equal(AgentTurnState.Kept, asked.State);
        string? saved = null;
        await new ProjectLeaveBoundary(editor).BeginAsync(() =>
        {
            saved = ProjectSerialization.Serialize(editor.Project);
            return Task.CompletedTask;
        });
        Assert.Equal(AgentTurnState.Kept, ProjectSerialization.Deserialize(saved!).AgentThread!.Turns.Single(turn => turn.Id == asked.Id).State);
        Assert.DoesNotContain("Claude stopped.", said);
    }

    /// <summary>#114 R4: a post caption written in Export reaches the chat's copy of the project, so the answer is built from
    /// it and no chat update writes the old caption back; the steer quoted when the question ended never leaves.</summary>
    [Fact]
    public async Task APostCaptionWrittenInExportReachesTheAnswer()
    {
        var (editor, chat, session, connector, _) = await EditorAskedAsync(steer: true);
        editor.SetShareCaption("full", "A post caption the creator wrote.");
        Assert.Equal("A post caption the creator wrote.", session.Project.Share.Captions["full"]);

        await chat.SendAsync(new AgentRequest("Takeaway", []), ct: TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("You asked:", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(connector.Requests, sent => sent.Instruction.Contains(Steer(), StringComparison.Ordinal));
        Assert.Equal("A post caption the creator wrote.", editor.Project.Share.Captions["full"]);
    }

    /// <summary>#114 R14: the notice that quotes a steer dropped when the question ended stays through a provider change, so
    /// it is still shown after the chat refreshes. r16 (decision 8): #112 keeps one session per chat, so the change swaps the
    /// provider in place instead of detaching the session.</summary>
    [Fact]
    public async Task AProviderChangeKeepsTheDroppedSteerNotice()
    {
        var (_, chat, _, _, said) = await EditorAskedAsync(steer: true);
        chat.Provider = new(ConnectorId.Codex, "Codex", "on your plan", UsesApiKey: false);
        chat.Refresh();
        var quoted = AgentChatSession.NotSentNotice([Steer()]);
        Assert.Equal(quoted, QuoteText(chat));
        Assert.Single(chat.QuoteRows);
        Assert.Single(said, text => text.Contains(quoted, StringComparison.Ordinal));
    }

    /// <summary>#114 R2, round 8: the question card answers only while its turn is the latest and nothing runs. While the
    /// answer is out, and after it, the card stays under its turn with its buttons disabled and a reason.</summary>
    [Fact]
    public async Task TheQuestionCardIsDisabledAfterALaterRequest()
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var done = JsonNode.Parse("""{"say":"Opening on the takeaway.","calls":[],"done":true}""")!;
        var (_, chat, session, connector, _) = await EditorAskedAsync(answer: async (_, model, token) =>
        {
            entered.TrySetResult();
            await release.Task.WaitAsync(token);
            return Completion(done, model);
        });
        var asked = session.Project.AgentThread!.Turns[^1];
        var key = AgentChatSession.TurnKey.Of(asked);
        Assert.Null(chat.QuestionReason(key));
        var cancellation = TestContext.Current.CancellationToken;
        var answering = chat.SendAsync(new AgentRequest("Takeaway", []), ct: cancellation);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            // While its own answer is out, the card says where that answer works (r22 B5); after it, the closed reason.
            Assert.Equal("Claude is working on this clip.", chat.QuestionReason(key));
            Assert.Null(chat.Question);
        }
        finally { release.TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        chat.UpdateProject();
        Assert.Equal(2, connector.Requests.Count);
        Assert.Equal("A later request came after this question.", chat.QuestionCard(asked)?.Reason);
        Assert.Null(chat.Question);
        Assert.Equal("A later request came after this question.", chat.QuestionReason(key));
    }

    /// <summary>#114 T5, round 8: a typed answer with a picture mark, a word selection and a second clip meets the key
    /// approval. The composer clears as for any send, the request waits in the queue as it was sent, and after Allow it goes
    /// out carrying all three and the question.</summary>
    [Fact]
    public async Task AnAnswersMarkWordsAndClipGoOutAfterTheKeyApproval()
    {
        var (editor, chat, session, connector, _) = await EditorAskedAsync();
        connector.AuthMethod = "api_key";
        var project = editor.Project;
        var clip = project.Edits.Clips[0];
        var other = project.Edits.Clips.First(candidate => candidate.Id != clip.Id);
        var words = new AgentContext(AgentContextKind.Words, ClipId: clip.Id, StartWordId: clip.StartWordId, EndWordId: clip.StartWordId);
        var second = new AgentContext(AgentContextKind.Clip, ClipId: other.Id);
        var word = ProjectClock.Build(project).Words.First(item => item.Id == clip.StartWordId);
        var mark = new AgentAim(AgentAimKind.Mark, ClipId: clip.Id, Seconds: 0, RecordingKey: project.Media.Source.FootageKey,
            Shape: new FrameMark(FrameMarkKind.Box, X: 0.25, Y: 0.25, W: 0.5, H: 0.5), SourceSeconds: word.Start + 0.05);
        chat.SetAim(mark);
        chat.AttachSelection([words], adding: false);
        chat.Attach(second);
        chat.Draft = "Takeaway";
        var request = chat.TakeDraft()!;
        await chat.SendAsync(request, ct: TestContext.Current.CancellationToken);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;
        Assert.True(string.IsNullOrEmpty(chat.Draft));
        Assert.Empty(chat.Attachments);
        Assert.Single(connector.Requests);

        await chat.RespondAsync(approval, allow: true, TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        var sent = connector.Requests[^1].Instruction;
        Assert.Contains("You asked: “Open on the takeaway or the result?” My answer: Takeaway", sent, StringComparison.Ordinal);
        Assert.Contains("\"kind\":\"mark\"", sent, StringComparison.Ordinal);
        Assert.Contains("\"kind\":\"words\"", sent, StringComparison.Ordinal);
        var saved = session.Project.AgentThread!.Turns[^1].Request;
        Assert.Equal([words, second], saved.Context);
        Assert.Equal(mark.ResolvingMark(session.Project), saved.Aim);
    }

    /// <summary>#114 V3: a question belongs to its turn instance. A project change that removes its turn, as a revert or a
    /// reload does, then an unrelated request that becomes the new first turn and finishes: no card, no inbox entry.</summary>
    [Fact]
    public async Task AnUndoneQuestionLeavesNoCardOnALaterTurnWithItsId()
    {
        var tick = 0;
        var done = JsonNode.Parse("""{"say":"Added a warm bed.","calls":[],"done":true}""")!;
        var (editor, chat, _, connector, _) = await EditorAskedAsync(answer: (_, model, _) => Task.FromResult(Completion(done, model)),
            now: () => DateTimeOffset.FromUnixTimeSeconds(1_800_000_000 + Interlocked.Increment(ref tick)));
        var asked = editor.Project.AgentThread!.Turns[^1];
        Assert.True(editor.ReplaceProject(editor.Project with { AgentThread = null }, "Revert"));
        chat.UpdateProject();
        Assert.Null(chat.Question);

        await chat.SendAsync(new AgentRequest("Add a warm music bed.", []), ct: TestContext.Current.CancellationToken);
        chat.UpdateProject();
        // r16: #112's session never hands a turn ID out twice, so the next turn can't take the asking turn's ID; either way
        // no card attaches to it.
        var reused = editor.Project.AgentThread!.Turns[^1];
        Assert.True(reused.Id != asked.Id || reused.CreatedAt != asked.CreatedAt);
        Assert.Equal(2, connector.Requests.Count);
        Assert.DoesNotContain("You asked:", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Null(chat.QuestionCard(reused));
        Assert.Null(chat.Question);
        Assert.Equal(chat.ReviewRows.Count(row => row.State == AgentReviewState.NeedsYou), chat.NeedsYouCount);
    }

    /// <summary>#114 V4, XW1: a card answer is an ordinary send of the option with the composer's aim and attachments; the
    /// draft stays. Through the key approval, the request that goes out carries all of it and the question.</summary>
    [Fact]
    public async Task ACardAnswerCarriesTheAimAndAttachmentsThroughTheKeyApproval()
    {
        var (editor, chat, session, connector, _) = await EditorAskedAsync();
        connector.AuthMethod = "api_key";
        var project = editor.Project;
        var asked = project.AgentThread!.Turns[^1];
        var clip = project.Edits.Clips[0];
        var other = project.Edits.Clips.First(candidate => candidate.Id != clip.Id);
        var words = new AgentContext(AgentContextKind.Words, ClipId: clip.Id, StartWordId: clip.StartWordId, EndWordId: clip.StartWordId);
        var second = new AgentContext(AgentContextKind.Clip, ClipId: other.Id);
        var word = ProjectClock.Build(project).Words.First(item => item.Id == clip.StartWordId);
        var mark = new AgentAim(AgentAimKind.Mark, ClipId: clip.Id, Seconds: 0, RecordingKey: project.Media.Source.FootageKey,
            Shape: new FrameMark(FrameMarkKind.Box, X: 0.25, Y: 0.25, W: 0.5, H: 0.5), SourceSeconds: word.Start + 0.05);
        chat.SetAim(mark);
        chat.AttachSelection([words], adding: false);
        chat.Attach(second);
        chat.Draft = "A note I'm still writing";
        var answer = chat.TakeAnswer(AgentChatSession.TurnKey.Of(asked), "Takeaway");
        Assert.NotNull(answer);
        Assert.Equal("A note I'm still writing", chat.Draft);
        Assert.Empty(chat.Attachments);
        await chat.SendAsync(answer, ct: TestContext.Current.CancellationToken);
        var approval = Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status).Approval;
        Assert.Single(connector.Requests);

        await chat.RespondAsync(approval, allow: true, TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        var sent = connector.Requests[^1].Instruction;
        Assert.Contains("You asked: “Open on the takeaway or the result?” My answer: Takeaway", sent, StringComparison.Ordinal);
        Assert.Contains("\"kind\":\"mark\"", sent, StringComparison.Ordinal);
        Assert.Contains("\"kind\":\"words\"", sent, StringComparison.Ordinal);
        var saved = session.Project.AgentThread!.Turns[^1].Request;
        Assert.Equal("Takeaway", saved.Text);
        Assert.Equal([words, second], saved.Context);
        Assert.Equal(mark.ResolvingMark(session.Project), saved.Aim);
    }

    /// <summary>#114 V7: while an answer waits for the key approval, the question can't be answered again: the inbox neither
    /// shows nor counts it, and its card says why. r17 (R7, Q3, LOSTMAIN2): the inbox renders the list it counts.</summary>
    [Fact]
    public async Task AnAnswerWaitingForApprovalTakesTheQuestionOutOfTheInbox()
    {
        var inbox = File.ReadAllText(Path.Combine(Path.GetDirectoryName(SharedResources.ResolveRoot())!, "apps", "windows", "src", "VoxClip.WinUI", "Controls", "AgentChatView.Inbox.cs"));
        Assert.Contains("foreach (var open in model.InboxQuestions)", inbox, StringComparison.Ordinal);
        Assert.DoesNotContain("foreach (var open in model.OpenQuestions)", inbox, StringComparison.Ordinal);
        var (editor, chat, session, connector, _) = await EditorAskedAsync();
        var asked = editor.Project.AgentThread!.Turns[^1];
        Assert.Equal(1, chat.NeedsYouCount - chat.ReviewRows.Count(row => row.State == AgentReviewState.NeedsYou));
        Assert.Equal([AgentChatSession.TurnKey.Of(asked)], chat.InboxQuestions.Select(open => open.Turn));
        connector.AuthMethod = "api_key";
        await chat.SendAsync(new AgentRequest("Takeaway", []), ct: TestContext.Current.CancellationToken);
        Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);
        Assert.Null(chat.Question);
        Assert.Empty(chat.InboxQuestions);
        Assert.Equal(chat.ReviewRows.Count(row => row.State == AgentReviewState.NeedsYou), chat.NeedsYouCount);
        // The transcript keeps the card, disabled with its reason.
        Assert.NotNull(chat.QuestionCard(asked)?.Reason);
        Assert.Null(chat.TakeAnswer(AgentChatSession.TurnKey.Of(asked), "Result"));
    }

    /// <summary>#114 V8: a question is announced once when it is asked, not again on a refresh, a project update or a
    /// provider change (r16: #112 keeps one session per chat, so no other session takes it over).</summary>
    [Fact]
    public async Task AQuestionIsAnnouncedOnce()
    {
        var (_, chat, _, _, said) = await EditorAskedAsync();
        // r17 (R11): it names its clip, as the card's header does.
        var asks = AgentChatViewModel.QuestionAnnouncement("Claude", chat.ScopeLabel(Assert.Single(chat.OpenQuestions).Scope), "Open on the takeaway or the result?");
        Assert.StartsWith("Claude asks about Clip ", asks, StringComparison.Ordinal);
        Assert.Single(said, text => text == asks);
        chat.Refresh();
        chat.UpdateProject();
        chat.Provider = new(ConnectorId.Codex, "Codex", "on your plan", UsesApiKey: false);
        chat.Refresh();
        Assert.Single(said, text => text == asks);
    }

    /// <summary>#114 V2, V6: every question keeps its card under its turn. The card's reason is part of the row, so the row
    /// renders again when the card stops being answerable; an earlier card stays, disabled with its reason.</summary>
    [Fact]
    public async Task EveryQuestionKeepsItsCardAndItsRowChangesWithItsReason()
    {
        var again = JsonNode.Parse("""{"say":"Opening on the takeaway.","calls":[],"done":false,"question":{"text":"Louder?","answers":["Yes","No"]}}""")!;
        var (editor, chat, _, _, _) = await EditorAskedAsync(answer: (_, model, _) => Task.FromResult(Completion(again, model)));
        var first = editor.Project.AgentThread!.Turns[^1];
        var before = chat.QuestionCard(first);
        Assert.Null(before?.Reason);

        await chat.SendAsync(new AgentRequest("Takeaway", []), ct: TestContext.Current.CancellationToken);
        chat.UpdateProject();
        var second = editor.Project.AgentThread!.Turns[^1];
        var after = chat.QuestionCard(first);
        Assert.Equal("A later request came after this question.", after?.Reason);
        Assert.NotEqual(before, after);
        Assert.Equal("Louder?", chat.QuestionCard(second)?.Question.Text);
        Assert.Null(chat.QuestionCard(second)?.Reason);
        Assert.Equal("Louder?", chat.Question?.Text);
        Assert.Contains("model.QuestionCard(turnRow.Turn)", AppSource("Controls", "AgentChatView.xaml.cs"), StringComparison.Ordinal);
        // #112: an inbox option answers its own card through the page, which takes the chat's lease (TakeAnswer checks the card).
        Assert.Contains("answerQuestion(card.Turn, option.Answer)", AppSource("Controls", "AgentChatView.Inbox.cs"), StringComparison.Ordinal);
    }

    /// <summary>#114 W5: a card needs the project's copy of its turn to have ended with the question. A project holding the
    /// same turn stopped before it asked, as a restored in-flight snapshot does, shows no card and no inbox entry, and the
    /// next send carries no question.</summary>
    [Fact]
    public async Task ARestoredCopyOfTheTurnFromBeforeItAskedShowsNoCard()
    {
        var done = JsonNode.Parse("""{"say":"Added a warm bed.","calls":[],"done":true}""")!;
        var (editor, chat, _, connector, _) = await EditorAskedAsync(answer: (_, model, _) => Task.FromResult(Completion(done, model)));
        var thread = editor.Project.AgentThread!;
        var asked = thread.Turns[^1];
        Assert.NotNull(chat.QuestionCard(asked));
        var before = asked with { State = AgentTurnState.Stopped, CompletedAt = null, Summary = "" };
        Assert.True(editor.ReplaceProject(editor.Project with { AgentThread = thread with { Turns = [.. thread.Turns.SkipLast(1), before] } }, "Undo"));
        chat.UpdateProject();
        Assert.Null(chat.QuestionCard(editor.Project.AgentThread!.Turns[^1]));
        Assert.Null(chat.Question);
        Assert.Equal(chat.ReviewRows.Count(row => row.State == AgentReviewState.NeedsYou), chat.NeedsYouCount);

        await chat.SendAsync(new AgentRequest("Add a warm music bed.", []), ct: TestContext.Current.CancellationToken);
        Assert.Equal(2, connector.Requests.Count);
        Assert.DoesNotContain("You asked:", connector.Requests[^1].Instruction, StringComparison.Ordinal);
    }

    /// <summary>#114 W4: a question is said when its card first can answer. One a queued request supersedes at once is never
    /// said.</summary>
    [Fact]
    public async Task AQuestionSupersededByAQueuedRequestIsNeverAnnounced()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var section = replay["answerAfterChange"]!;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var question = section["question"]!.DeepClone();
        var done = JsonNode.Parse("""{"say":"Added a warm bed.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(question, model);
            },
            (_, model, _) => Task.FromResult(Completion(done, model)),
        });
        var editor = new EditorViewModel(ProjectSerialization.Deserialize(replay["project"]!.ToJsonString()));
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        var said = new List<string>();
        chat.Announced += (_, announcement) => said.Add(announcement.Text);
        var cancellation = TestContext.Current.CancellationToken;
        var asking = chat.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), ct: cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try { await chat.SendAsync(new AgentRequest("Add a warm music bed.", []), ct: cancellation); }
        finally { release.TrySetResult(); }
        await asking.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        chat.UpdateProject();
        Assert.Equal(2, connector.Requests.Count);
        Assert.Null(chat.Question);
        Assert.DoesNotContain(said, text => text.Contains(" asks: ", StringComparison.Ordinal));
    }

    /// <summary>#114 XR5: a question card's buttons are keyed by their turn and answer and stay focusable while disabled, and
    /// focus returns to them, or to the composer, when the card renders again.</summary>
    [Fact]
    public void AQuestionCardKeepsKeyboardFocusWhenItRendersAgain()
    {
        var view = AppSource("Controls", "AgentChatView.xaml.cs");
        var inbox = AppSource("Controls", "AgentChatView.Inbox.cs");
        Assert.Contains("var cardFocus = focused is null ? null : FocusedCard(focused);", view, StringComparison.Ordinal);
        Assert.Contains("if (cardFocus is { } held) RestoreCardFocus(held.Turn, held.ActionId, held.State);", view, StringComparison.Ordinal);
        Assert.Contains("else Composer.Focus(focus);", view, StringComparison.Ordinal);
        Assert.Contains("\"Chat.Question.\")}{card.Turn.Id}.{card.Turn.CreatedAtMs}.{index}", inbox, StringComparison.Ordinal);
        Assert.Contains("button.AllowFocusWhenDisabled = true;", inbox, StringComparison.Ordinal);
    }

    /// <summary>#114 A1: a question turn's card stays answerable through row review. Undo one of its two rows, Redo it, then
    /// undo both: the card answers each time, and the answer carries the question.</summary>
    [Fact]
    public async Task AQuestionTurnKeepsItsCardThroughRowUndo()
    {
        var cancellation = TestContext.Current.CancellationToken;
        var editor = new EditorViewModel(Basis());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        static JsonObject Proposal(string title, int start) => new() { ["tool"] = "propose_timeline",
            ["args"] = new JsonObject { ["newClip"] = new JsonObject { ["kind"] = "stretch", ["title"] = title },
                ["parts"] = new JsonArray(new JsonObject { ["startWord"] = start, ["endWord"] = start + 2 }), ["reason"] = title } };
        var asking = new JsonObject
        {
            ["say"] = "Two clips are on the card.", ["done"] = false, ["calls"] = new JsonArray(Proposal("Copper", 14), Proposal("Lantern", 9)),
            ["question"] = new JsonObject { ["text"] = "Add captions?", ["answers"] = new JsonArray("Yes", "No") },
        };
        var connector = new ScriptedConnector([asking, JsonNode.Parse("""{"say":"Noted.","calls":[],"done":true}""")]);
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        await chat.SendAsync("Make two clips", cancellation);
        chat.UpdateProject();
        var asked = editor.Project.AgentThread!.Turns[^1];
        Assert.Single(connector.Requests);
        Assert.Equal(2, asked.Changes.Count);

        chat.Undo(asked.Id, asked.Changes[0].Id);
        var partly = editor.Project.AgentThread!.Turns[^1];
        Assert.Equal(AgentTurnState.Partial, partly.State);
        Assert.Equal("Add captions?", chat.QuestionCard(partly)?.Question.Text);
        Assert.Null(chat.QuestionCard(partly)?.Reason);
        chat.Redo(asked.Id, asked.Changes[0].Id);
        Assert.NotNull(chat.QuestionCard(editor.Project.AgentThread!.Turns[^1]));
        chat.Undo(asked.Id, asked.Changes[0].Id);
        chat.Undo(asked.Id, asked.Changes[1].Id);
        var undone = editor.Project.AgentThread!.Turns[^1];
        Assert.Equal(AgentTurnState.Undone, undone.State);
        Assert.Equal("Add captions?", chat.Question?.Text);

        var answer = chat.TakeAnswer(AgentChatSession.TurnKey.Of(undone), "Yes");
        Assert.NotNull(answer);
        await chat.SendAsync(answer, ct: cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("You asked: “Add captions?” My answer: Yes", connector.Requests[^1].Instruction, StringComparison.Ordinal);
    }

    /// <summary>#114 A4, r16: a message queued behind a stopped chip outlasts the chip's own send as a held row (#112), and the
    /// chip's skill fallback notice still shows.</summary>
    [Fact]
    public async Task AMessageQueuedBehindAStoppedChipSendIsHeld()
    {
        var cancellation = TestContext.Current.CancellationToken;
        using var data = new ShapeSkillData();
        var folder = Path.Combine(data.Locations.Root, "skills", "showreel");
        Directory.CreateDirectory(folder);
        File.WriteAllText(Path.Combine(folder, "SKILL.md"),
            "---\nname: showreel\ndescription: An invented override\ncategory: Clips\nextends: missing-base\n---\nUse the alternate beat.\n");
        var editor = new EditorViewModel(Basis());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject, data: data.Locations) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector([JsonNode.Parse("""{"say":"Cut a reel.","calls":[],"done":true}""")])
        {
            StatusProbe = async (count, token) =>
            {
                if (count == 1)
                {
                    entered.TrySetResult();
                    await release.Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        chat.Refresh();
        var chip = Assert.Single(chat.Chips, chip => chip.Id == "shape-showreel");
        var usingChip = chat.UseChipAsync(chip, (request, steer) => chat.SendAsync(request, steer, cancellation));
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await chat.SendAsync("Make it shorter.", cancellation);
            chat.Stop();
        }
        finally { release.TrySetResult(); }
        await usingChip.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        // r16 (decision 2): Stop holds what hadn't gone out. The chip's request and the message behind it are held rows behind
        // Run on; nothing is quoted.
        Assert.Empty(chat.QuoteRows);
        Assert.Equal(2, chat.QueuedBubbles.Count);
        Assert.Equal("Make it shorter.", chat.QueuedBubbles[^1].Text);
        Assert.NotNull(chat.QueueRunOn);
        Assert.Contains("because your skill is unavailable", chat.Notice?.Text ?? "", StringComparison.Ordinal);
        Assert.Empty(connector.Requests);
    }

    /// <summary>#114 C3, XT1: a refusal under the quote is a passing line. A successful decision removes it and the quote
    /// stays until the creator dismisses it.</summary>
    [Fact]
    public async Task ADecisionClearsTheRefusalAndKeepsTheQuote()
    {
        var (editor, chat, _, _, _) = await EditorAskedAsync(steer: true);
        var basis = editor.Project;
        var next = basis with { Captions = basis.Captions with { StyleId = "off" } };
        var change = Assert.IsType<AgentChange>(AgentTurns.Change(basis, next, "style", "Captions", "Caption style"));
        Assert.True(editor.ReplaceChatProject(AgentTurns.Record(Turn() with { Changes = [change] }, next, basis.AgentThread!.Id), "Record a change"));
        chat.UpdateProject();
        chat.Undo("t-missing");
        Assert.NotNull(chat.Notice);
        chat.Keep("turn");
        Assert.Equal(AgentTurnState.Kept, editor.Project.AgentThread!.Turns.Single(turn => turn.Id == "turn").State);
        Assert.Null(chat.Notice);
        Assert.Equal(AgentChatSession.NotSentNotice([Steer()]), QuoteText(chat));
        Assert.True(chat.DismissQuoted(chat.QuoteRows[0].Entry.Key));
        Assert.Null(QuoteText(chat));
    }

    /// <summary>#114 C5, r16: two requests that weren't sent are both kept, even when they say the same thing: Stop holds each
    /// as its own row (#112).</summary>
    [Fact]
    public async Task TwoUnsentRequestsWithTheSameWordsAreBothHeld()
    {
        var cancellation = TestContext.Current.CancellationToken;
        using var data = new ShapeSkillData();
        var editor = new EditorViewModel(Basis());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject, data: data.Locations) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        var (entered, release) = (NewSignal(), NewSignal());
        var connector = new ScriptedConnector(Array.Empty<ScriptedConnector.Reply>())
        {
            StatusProbe = async (count, token) =>
            {
                if (count == 1)
                {
                    entered.TrySetResult();
                    await release.Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        chat.Refresh();
        var chip = Assert.Single(chat.Chips, chip => chip.Id == "shape-showreel");
        var usingChip = chat.UseChipAsync(chip, (request, steer) => chat.SendAsync(request, steer, cancellation));
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await chat.SendAsync("Shorten this.", cancellation);
            await chat.SendAsync("Shorten this.", cancellation);
            chat.Stop();
        }
        finally { release.TrySetResult(); }
        await usingChip.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Empty(chat.QuoteRows);
        var held = chat.QueuedBubbles.Where(bubble => bubble.Text == "Shorten this.").ToArray();
        Assert.Equal(2, held.Length);
        Assert.Equal(2, held.Select(bubble => bubble.Id).Distinct().Count());
        Assert.Empty(connector.Requests);
    }

    /// <summary>#114 C2: the quote never hides an action. A steer quoted by a question, then the message queued behind it runs
    /// out of steps: Continue shows, and the quote stays.</summary>
    [Fact]
    public async Task ContinueStaysVisibleWithAQuoteShowing()
    {
        var (chat, session) = await BudgetWithAQuoteAsync();
        Assert.IsType<AgentChatSession.SessionStatus.Budget>(session.Status);
        Assert.Equal("Continue", chat.Notice?.Action);
        Assert.Equal(AgentChatSession.NotSentNotice([Steer()]), QuoteText(chat));
    }

    /// <summary>#114 D4: Continue starts from a fresh passing line, as a send does, so a busy error from an earlier attempt
    /// doesn't outlive a continuation that went through.</summary>
    [Fact]
    public async Task ContinueClearsAnEarlierBusyMessage()
    {
        const string busy = "Another AI request on this project is still running. Try again when it finishes.";
        var (chat, session) = await BudgetWithAQuoteAsync(JsonNode.Parse("""{"say":"Opened on the result.","calls":[],"done":true}""")!);
        chat.SetNotice(busy);
        Assert.Contains(busy, chat.Notice?.Text ?? "", StringComparison.Ordinal);
        await chat.ContinueAsync(TestContext.Current.CancellationToken);
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        Assert.DoesNotContain(busy, chat.Notice?.Text ?? "", StringComparison.Ordinal);
        Assert.Equal(AgentChatSession.NotSentNotice([Steer()]), QuoteText(chat));
    }

    /// <summary>r17 (TESTS4, twin of the Mac aStoppedAnswerHoldsTheCardUntilItsRowIsRemoved): Stop while an answer is checked
    /// holds the answer behind Run on. The card is disabled and says why, and the inbox lists none; removing the held row
    /// makes it answerable again, and its next answer carries the question.</summary>
    [Fact]
    public async Task AStoppedAnswerHoldsTheCardUntilItsRowIsRemoved()
    {
        var ct = TestContext.Current.CancellationToken;
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var finishCheck = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector([asking, done])
        {
            StatusProbe = async (count, token) =>
            {
                if (count == 2)
                {
                    checking.TrySetResult();
                    await finishCheck.Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        await chat.SendAsync("Tighten the opening.", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        var card = Assert.Single(chat.OpenQuestions).Turn;
        var answering = chat.AnswerQuestionAsync(card, "Crisp", ct);
        try
        {
            await checking.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.StopFromComposer();
        }
        finally { finishCheck.TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Empty(chat.QuoteRows);
        var held = Assert.Single(chat.QueuedBubbles, bubble => bubble.Text == "Crisp");
        Assert.Equal(AgentChatViewModel.AnswerHeldReason, chat.QuestionReason(card));
        Assert.Empty(chat.AnswerableQuestions);
        Assert.Empty(chat.InboxQuestions);
        await chat.AnswerQuestionAsync(card, "Warm", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Single(connector.Requests);

        Assert.True(chat.RemoveQueued(held.Id));
        Assert.Null(chat.QuestionReason(card));
        await chat.AnswerQuestionAsync(card, "Warm", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("You asked: \u201CPick a tone\u201D My answer: Warm", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Empty(chat.OpenQuestions);
    }

    /// <summary>r17 (P12 twin): two steers with the same words, stopped together, are two quote entries with their own keys;
    /// Dismiss on one and Edit on the other each act on their own entry.</summary>
    [Fact]
    public async Task TwoIdenticalSteersStoppedTogetherAreTwoEntries()
    {
        var ct = TestContext.Current.CancellationToken;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var done = JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}""")!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(done, model);
            },
        });
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        var running = chat.SendAsync("Tighten the opening.", ct);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.SendAsync(new AgentRequest("Keep the joke.", []), steer: true, ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.SendAsync(new AgentRequest("Keep the joke.", []), steer: true, ct: ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.StopFromComposer();
        }
        finally { release.TrySetResult(); }
        await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(["Keep the joke.", "Keep the joke."], chat.QuoteRows.Select(row => row.Entry.Request.Text));
        var keys = chat.QuoteRows.Select(row => row.Entry.Key).ToArray();
        Assert.Equal(2, keys.Distinct().Count());
        Assert.True(chat.DismissQuoted(keys[0]));
        Assert.Equal([keys[1]], chat.QuoteRows.Select(row => row.Entry.Key));
        Assert.True(chat.EditQuoted(keys[1]));
        Assert.Empty(chat.QuoteRows);
        Assert.Equal("Keep the joke.", chat.Draft);
        Assert.Single(connector.Requests);
    }

    /// <summary>r17 (R10, LOSTMAIN1): Try Again starts from a fresh passing line, as a send and Continue do, so a busy
    /// message from an earlier attempt doesn't outlive a retry that went through.</summary>
    [Fact]
    public async Task RetryClearsAnEarlierBusyMessage()
    {
        var ct = TestContext.Current.CancellationToken;
        const string busy = "Another AI request on this project is still running. Try again when it finishes.";
        var calls = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, _) =>
        {
            await Task.Yield();
            if (Interlocked.Increment(ref calls) == 1) throw new InvalidOperationException("The agent dropped the connection.");
            return new RawCompletion(null, JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}"""), model, new StopKind.Complete(), null, null);
        });
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        await chat.SendAsync("Polish the open clip", ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Equal("Try Again", chat.Notice?.Action);
        chat.SetNotice(busy);
        Assert.Contains(busy, chat.Notice?.Text ?? "", StringComparison.Ordinal);
        await chat.RetryAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Equal(2, connector.Requests.Count);
        Assert.DoesNotContain(busy, chat.Notice?.Text ?? "", StringComparison.Ordinal);
    }

    /// <summary>A steer quoted by a question, then the message queued behind it runs out of its one step.</summary>
    private static async Task<(AgentChatViewModel Chat, AgentChatSession Session)> BudgetWithAQuoteAsync(params JsonNode[] more)
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var section = replay["answerAfterChange"]!;
        var entered = NewSignal();
        var release = NewSignal();
        var question = section["question"]!.DeepClone();
        var working = JsonNode.Parse("""{"say":"Working.","calls":[],"done":false}""")!;
        ScriptedConnector.Reply[] script =
        [
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(question, model);
            },
            .. new[] { working }.Concat(more).Select(reply => (ScriptedConnector.Reply)((_, model, _) => Task.FromResult(Completion(reply, model)))),
        ];
        var editor = new EditorViewModel(ProjectSerialization.Deserialize(replay["project"]!.ToJsonString()));
        var session = new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, new ScriptedConnector(script), "fixture", stepBudget: 1);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Chat = chat;
        chat.AttachSession(session);
        var cancellation = TestContext.Current.CancellationToken;
        var asking = chat.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), ct: cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        try
        {
            await chat.SendAsync(new AgentRequest(Steer(), []), steer: true, ct: cancellation);
            await chat.SendAsync(new AgentRequest("Make it shorter.", []), ct: cancellation);
        }
        finally { release.TrySetResult(); }
        await asking.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        chat.UpdateProject();
        return (chat, session);
    }

    /// <summary>#114 H1, decision 1: the picture warning is about the message that went out, not the composer's aim. Picking
    /// new words leaves it, and deleting those words shows the missing-words reset in its place.</summary>
    [Fact]
    public async Task APictureWarningStaysWhenNewWordsArePickedAndGivesWayToTheirReset()
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (_, _) => true);
        var other = project.Edits.Clips.First(entry => entry.Id != project.Edits.ActiveClipId).Id;
        var mark = Assert.IsType<AgentAim>(AgentAim.Mark(other, 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), project));
        chat.SetAim(mark);
        Assert.Null(await chat.MarkedImageAsync(mark, new FrameMarkComposer(), null, TestContext.Current.CancellationToken));
        chat.PictureUnavailable(mark);
        Assert.Equal(AgentChatViewModel.PictureUnavailableNotice, chat.Notice?.Text);
        var clip = project.Edits.Clips.First(entry => entry.Id == project.Edits.ActiveClipId);
        var ids = project.Transcript!.Words.Select(word => word.Id).ToList();
        var word = ids[ids.IndexOf(clip.StartWordId) + 2];
        chat.SetAim(Assert.IsType<AgentAim>(chat.WordAim([word])));
        Assert.Equal(AgentChatViewModel.PictureUnavailableNotice, chat.Notice?.Text);
        var transcript = project.Transcript!;
        project = project with { Transcript = transcript with { Words = transcript.Words.Where(entry => entry.Id != word).ToArray() } };
        chat.UpdateProject();
        Assert.Equal("The words you pointed at are gone. Aiming at the clip.", chat.Notice?.Text);
    }

    /// <summary>#114 ZW1: a queued message with a restored mark goes out after the composer moved on to words. Its picture
    /// can't be taken, and the line says so, whatever the composer points at now.</summary>
    [Fact]
    public async Task AQueuedMarksPictureWarningShowsAfterTheComposerMovedOn()
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (next, _) => { project = next; return true; });
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        RawCompletion Completion(JsonNode reply, string model) => new(null, reply, model, new StopKind.Complete(), null, null);
        JsonObject Done() => new() { ["say"] = "Done.", ["done"] = true, ["calls"] = new JsonArray() };
        var connector = new VoxClip.Core.Tests.Tracks.WinAi.ScriptedConnector(new VoxClip.Core.Tests.Tracks.WinAi.ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Done(), model);
            },
            (_, model, _) => Task.FromResult(Completion(Done(), model)),
        }) { SupportsImages = true };
        var session = chat.NewSession(project, FixtureLoader.SharedRoot, Fixed(connector));
        chat.AttachSession(session);
        var clip = project.Edits.Clips.First(entry => entry.Id == project.Edits.ActiveClipId);
        var other = project.Edits.Clips.First(entry => entry.Id != clip.Id).Id;
        var cancellation = TestContext.Current.CancellationToken;
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(clip.Id)), cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Task queued;
        try
        {
            // As after Ask again on a turn whose mark is on another clip: the message waits behind the running turn.
            var restored = Assert.IsType<AgentAim>(AgentAim.Mark(other, 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), project));
            queued = session.SendAsync(new("Blur this.", [], restored), cancellation);
            var ids = project.Transcript!.Words.Select(word => word.Id).ToList();
            chat.SetAim(Assert.IsType<AgentAim>(chat.WordAim([ids[ids.IndexOf(clip.StartWordId) + 2]])));
        }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        await queued.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Empty(connector.Requests[^1].Images);
        Assert.Equal(AgentChatViewModel.PictureUnavailableNotice, chat.Notice?.Text);
    }

    /// <summary>#114 ZM1: the mark-cut reset is about the composer's mark as it was. Once the creator marks again, the reset is
    /// gone for good: clearing the new mark doesn't bring it back.</summary>
    [Fact]
    public void AMarkCutResetNeverComesBackOnceTheCreatorMarksAgain()
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (_, _) => true);
        var clipId = project.Edits.ActiveClipId!;
        var shape = FrameMark.Box(new(0.25, 0.25, 0.5, 0.5));
        var mark = Assert.IsType<AgentAim>(AgentAim.Mark(clipId, 1, shape, project));
        chat.SetAim(mark);
        var later = project.Transcript!.Words.First(word => word.Start > mark.SourceSeconds!.Value + 0.5);
        project = project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
            ? clip with { StartWordId = later.Id } : clip).ToArray() } };
        chat.UpdateProject();
        Assert.Null(chat.Aim);
        Assert.Equal(AgentChatViewModel.MarkCutNotice, chat.Notice?.Text);
        chat.SetAim(AgentAim.Mark(clipId, 1, shape, project));
        Assert.Null(chat.Notice);
        chat.SetAim(null);
        Assert.Null(chat.Notice);
    }

    /// <summary>#114 ZM1: the missing-words reset goes once the composer points elsewhere, at other words or a moment, and
    /// never comes back when that aim is cleared.</summary>
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void AMissingWordsResetNeverComesBackOnceTheAimMoved(bool atAMoment)
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (_, _) => true);
        var clip = project.Edits.Clips.First(entry => entry.Id == project.Edits.ActiveClipId);
        var ids = project.Transcript!.Words.Select(word => word.Id).ToList();
        var word = ids[ids.IndexOf(clip.StartWordId) + 2];
        chat.SetAim(Assert.IsType<AgentAim>(chat.WordAim([word])));
        var transcript = project.Transcript!;
        project = project with { Transcript = transcript with { Words = transcript.Words.Where(entry => entry.Id != word).ToArray() } };
        chat.UpdateProject();
        Assert.Equal("The words you pointed at are gone. Aiming at the clip.", chat.Notice?.Text);
        chat.SetAim(atAMoment ? AgentAim.Moment(clip.Id, 1) : Assert.IsType<AgentAim>(chat.WordAim([ids[ids.IndexOf(clip.StartWordId) + 3]])));
        Assert.Null(chat.Notice);
        chat.SetAim(null);
        Assert.Null(chat.Notice);
    }

    /// <summary>#114 H5: words removed after the scope moved to Full Take leave the composer aiming at the full take, and the
    /// reset says so.</summary>
    [Fact]
    public void AResetInFullTakeNamesTheFullTake()
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (_, _) => true);
        var clip = project.Edits.Clips.First(entry => entry.Id == project.Edits.ActiveClipId);
        var ids = project.Transcript!.Words.Select(word => word.Id).ToList();
        var word = ids[ids.IndexOf(clip.StartWordId) + 2];
        chat.SetAim(Assert.IsType<AgentAim>(chat.WordAim([word])));
        project = project with { Edits = project.Edits with { ActiveClipId = null } };
        chat.UpdateProject();
        Assert.Equal(AgentAimKind.Words, chat.Aim?.Kind);
        var transcript = project.Transcript!;
        project = project with { Transcript = transcript with { Words = transcript.Words.Where(entry => entry.Id != word).ToArray() } };
        chat.UpdateProject();
        Assert.Equal("The words you pointed at are gone. Aiming at the full take.", chat.Notice?.Text);
    }

    /// <summary>#114 H2: a reset belongs to its project. Windows has no document reload, but a project with another ID on the
    /// same scope doesn't show it either.</summary>
    [Fact]
    public void AResetStaysWithItsProject()
    {
        var project = Basis() with { Edits = Basis().Edits with { ActiveClipId = null } };
        var chat = new AgentChatViewModel(() => project, (_, _) => true);
        var ids = project.Transcript!.Words.Select(word => word.Id).ToList();
        var word = ids[2];
        chat.SetAim(Assert.IsType<AgentAim>(chat.WordAim([word])));
        var transcript = project.Transcript!;
        project = project with { Transcript = transcript with { Words = transcript.Words.Where(entry => entry.Id != word).ToArray() } };
        chat.UpdateProject();
        Assert.NotNull(chat.Notice);
        project = project with { Id = Guid.NewGuid().ToString() };
        chat.UpdateProject();
        Assert.Null(chat.Notice);
    }

    /// <summary>#114 F3: a reset notice is about the clip the composer fell back to. Switching to Full Take moves the aim, so
    /// the notice goes.</summary>
    [Fact]
    public void AResetNoticeGoesWhenTheScopeMovesToFullTake()
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (_, _) => true);
        var clip = project.Edits.Clips.First(entry => entry.Id == project.Edits.ActiveClipId);
        var ids = project.Transcript!.Words.Select(word => word.Id).ToList();
        var word = ids[ids.IndexOf(clip.StartWordId) + 2];
        chat.SetAim(Assert.IsType<AgentAim>(chat.WordAim([word])));
        var transcript = project.Transcript!;
        project = project with { Transcript = transcript with { Words = transcript.Words.Where(entry => entry.Id != word).ToArray() } };
        chat.UpdateProject();
        Assert.Equal("The words you pointed at are gone. Aiming at the clip.", chat.Notice?.Text);
        project = project with { Edits = project.Edits with { ActiveClipId = null } };
        chat.UpdateProject();
        Assert.Null(chat.Notice);
    }

    /// <summary>#114 YM1: the picture warning is about its mark wherever its frame is placed. An edit before the mark re-places
    /// it, and the warning stays.</summary>
    [Fact]
    public async Task APictureWarningStaysWhenAnEditBeforeTheMarkRePlacesIt()
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (_, _) => true);
        var other = project.Edits.Clips.First(entry => entry.Id != project.Edits.ActiveClipId);
        var mark = Assert.IsType<AgentAim>(AgentAim.Mark(other.Id, 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), project));
        chat.SetAim(mark);
        Assert.Null(await chat.MarkedImageAsync(mark, new FrameMarkComposer(), null, TestContext.Current.CancellationToken));
        chat.PictureUnavailable(mark);
        Assert.Equal(AgentChatViewModel.PictureUnavailableNotice, chat.Notice?.Text);
        var ids = project.Transcript!.Words.Select(word => word.Id).ToList();
        var before = ids[ids.IndexOf(other.StartWordId) + 1];
        project = project with { Edits = project.Edits with { CutWordIds = [.. project.Edits.CutWordIds, before] } };
        chat.UpdateProject();
        var placed = Assert.IsType<AgentAim>(chat.Aim);
        Assert.True(placed.IsSameMark(mark) && placed != mark, $"{placed}");
        Assert.Equal(AgentChatViewModel.PictureUnavailableNotice, chat.Notice?.Text);
    }

    /// <summary>#114 YW1: keeping version B, which drops the aimed frame, resets the aim to the clip and says so. The edit
    /// clears the old line before it lands, so the reset its own update posts stays.</summary>
    [Fact]
    public async Task KeepingAVersionThatDropsTheAimedFrameSaysTheMarkWasCut()
    {
        var (chat, project) = await HookVersionsAsync();
        var words = project().Transcript!.Words;
        var second = words.First(word => word.Id == "w2");
        var seconds = (second.Start + second.End) / 2 - words.First(word => word.Id == "w1").Start;
        chat.SetAim(Assert.IsType<AgentAim>(AgentAim.Mark("clip-main", seconds, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), project())));
        Assert.Equal(AgentAimKind.Mark, chat.CurrentAim.Kind);
        chat.KeepAlternateRow(Assert.Single(chat.ReviewRows, row => row.Change.Alternates is { Count: > 0 }), "B");
        Assert.Equal(AgentChatViewModel.MarkCutNotice, chat.Notice?.Text);
        Assert.Equal(AgentAim.Clip("clip-main"), chat.CurrentAim);
    }

    /// <summary>#114 YW1: undoing the change that brought the aimed frame in resets the aim to the clip and says so. (A words
    /// aim follows the recording, so only a transcript edit can drop it; a frame follows the clip's parts.)</summary>
    [Fact]
    public async Task UndoingAChangeThatDropsTheAimedFrameSaysTheMarkWasCut()
    {
        var (chat, project) = await HookVersionsAsync();
        chat.KeepAlternateRow(Assert.Single(chat.ReviewRows, row => row.Change.Alternates is { Count: > 0 }), "B");
        var words = project().Transcript!.Words;
        var aimed = words.First(word => word.Id == "w14");
        var seconds = (aimed.Start + aimed.End) / 2 - words.First(word => word.Id == "w13").Start;
        chat.SetAim(Assert.IsType<AgentAim>(AgentAim.Mark("clip-main", seconds, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), project())));
        Assert.Equal(AgentAimKind.Mark, chat.CurrentAim.Kind);
        Assert.Null(chat.Notice);
        var turn = project().AgentThread!.Turns[^1];
        chat.Undo(turn.Id, turn.Changes[0].Id, confirmed: true);
        Assert.Equal(AgentChatViewModel.MarkCutNotice, chat.Notice?.Text);
        Assert.Equal(AgentAim.Clip("clip-main"), chat.CurrentAim);
    }

    /// <summary>The hook versions proposal with A applied and B on offer. The project replace runs the composer's project update
    /// at once, as the page does.</summary>
    private static async Task<(AgentChatViewModel Chat, Func<Project> Project)> HookVersionsAsync()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["proposeHooks"]!;
        AgentChatViewModel chat = null!;
        chat = new AgentChatViewModel(() => project, (next, _) =>
        {
            project = next;
            chat.UpdateProject();
            return true;
        });
        chat.AttachSession(new(project, FixtureLoader.SharedRoot, new ScriptedConnector(section["replies"]!.AsArray()), "fixture"));
        await chat.SendAsync(new AgentRequest(section["request"]!.GetValue<string>(), []), ct: TestContext.Current.CancellationToken);
        chat.UpdateProject();
        return (chat, () => project);
    }

    private static TaskCompletionSource NewSignal() => new(TaskCreationOptions.RunContinuationsAsynchronously);

    /// <summary>#114 A5: the inbox keeps focus on a question's answer when it renders again, and hands focus to the composer
    /// when the card has left the inbox.</summary>
    [Fact]
    public void AnInboxAnswerKeepsKeyboardFocusWhenTheInboxRendersAgain()
    {
        var inbox = AppSource("Controls", "AgentChatView.Inbox.cs");
        Assert.Contains("if (inbox) inboxButtons[actionId] = button;", inbox, StringComparison.Ordinal);
        Assert.Contains("else if (focusedId?.StartsWith(InboxQuestionPrefix, StringComparison.Ordinal) == true) Composer.Focus(FocusState.Programmatic);",
            inbox, StringComparison.Ordinal);
    }

    /// <summary>#114 R8: “Revising…” follows the request actually being checked: a clip-only request queued behind a Revise
    /// doesn't keep the Revise's row revising while its own check runs.</summary>
    [Fact]
    public async Task RevisingFollowsTheQueuedRequestBeingChecked()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/alternates.json"))!;
        var basis = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var section = replay["reviseAfterKeep"]!;
        var done = replay["steerAfterKeep"]!["reviseReplies"]![0]!.DeepClone();
        done["done"] = true;
        var replying = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var replied = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checking = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checkedStatus = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var first = section["initialReplies"]![0]!.DeepClone();
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(first, model)),
            async (_, model, token) =>
            {
                replying.TrySetResult();
                await replied.Task.WaitAsync(token);
                return Completion(done.DeepClone(), model);
            },
            (_, model, _) => Task.FromResult(Completion(done.DeepClone(), model)),
        })
        {
            StatusProbe = async (index, token) =>
            {
                if (index == 3)
                {
                    checking.TrySetResult();
                    await checkedStatus.Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        var session = new AgentChatSession(basis, FixtureLoader.SharedRoot, connector, "fixture");
        var cancellation = TestContext.Current.CancellationToken;
        await session.SendAsync(new(section["initialRequest"]!.GetValue<string>(), []), cancellation);
        var live = session.Project;
        var chat = new AgentChatViewModel(() => live, (next, _) => { live = next; return true; });
        chat.AttachSession(session);
        var row = Assert.Single(chat.ReviewRows, item => item.Change.HasAlternates);
        try
        {
            var revising = chat.SendAsync(new AgentRequest(section["reviseRequest"]!.GetValue<string>(), [], AgentAim.Change(row.Entry.Turn.Id, row.Change.Id)),
                ct: cancellation);
            await replying.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            Assert.Equal(AgentReviewState.Revising, Assert.Single(chat.ReviewRows, item => item.Change.Id == row.Change.Id).DisplayState);
            await chat.SendAsync(new AgentRequest("Tidy the ending.", [], AgentAim.Clip(live.Edits.Clips[0].Id)), ct: cancellation);
            replied.SetResult();
            await checking.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            Assert.NotEqual(AgentReviewState.Revising, Assert.Single(chat.ReviewRows, item => item.Change.Id == row.Change.Id).DisplayState);
            checkedStatus.SetResult();
            await revising.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        }
        finally
        {
            replied.TrySetResult();
            checkedStatus.TrySetResult();
        }
    }

    [Fact]
    public void AlternateVersionsCardTabCompareKeepAndDoneRow()
    {
        var basis = Basis();
        var clipId = basis.Edits.Clips[0].Id;
        var words = basis.Transcript!.Words.Where(word => word.Kind == WordKind.Word).ToArray();
        Assert.True(words.Length >= 4);

        var projectA = basis with { Edits = basis.Edits with { CutWordIds = [words[0].Id] } };
        var projectB = basis with { Edits = basis.Edits with { CutWordIds = [words[1].Id] } };
        var projectC = basis with { Edits = basis.Edits with { CutWordIds = [words[2].Id] } };
        var patchA = Assert.IsType<AgentChange>(AgentTurns.Change(basis, projectA, "a", "A", "Cut")).Patch;
        var patchB = Assert.IsType<AgentChange>(AgentTurns.Change(basis, projectB, "b", "B", "Cut")).Patch;
        var patchC = Assert.IsType<AgentChange>(AgentTurns.Change(basis, projectC, "c", "C", "Cut")).Patch;

        var change = new AgentChange("t1-c1", "Hook", "Agent edit", AgentChangeState.Applied, patchA,
            Review: AgentReviewState.NeedsYou, Version: 1, ClipId: clipId,
            Alternates: [
                new("A", "First opening line", patchA),
                new("B", "Second opening line", patchB),
                new("C", "Third opening line", patchC),
            ],
            ChosenAlternate: "A");
        var turn = new AgentTurn("t1", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Three hooks", []),
            "fixture", "fixture", "Three hooks", [], AgentTurnState.Pending, [change], [], []);
        var proposed = AgentTurns.Record(turn, projectA, "fixture");

        var editor = new EditorViewModel(proposed);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Changed += (_, _) => chat.UpdateProject();
        var announcements = new List<string>();
        chat.Announced += (_, announcement) => announcements.Add(announcement.Text);

        var row = Assert.Single(chat.ReviewRows);
        Assert.Equal("3 versions", chat.ReviewRowDetails(row).Marker);
        chat.ShowChanges = true;
        chat.OpenReviewRow(row);
        Assert.False(chat.ShowChanges);
        Assert.True(chat.HandleChangeKey("escape"));
        Assert.True(chat.ShowChanges);
        chat.OpenTimelineChangeCard(change.Id);
        Assert.False(chat.ShowChanges);
        chat.CloseChangeCard();
        Assert.Equal("Version A of 3, First opening line", AgentChatViewModel.VersionSpoken(change.Alternates![0], 3));
        chat.OpenReviewRow(row);
        chat.PlaybackReason = () => "Locate the recording.";
        Assert.False(chat.HandleChangeKey("tab", focusInCard: true));
        chat.SelectChangeAlternate(row, "B");
        Assert.Equal("Provisional A", chat.ChangePlaybackLabel);
        chat.PlaybackReason = () => null;
        chat.OpenChangeCard(row.Entry, AgentChatViewModel.ChangeCardSource.Turn);
        Assert.Equal("A", chat.ActiveAlternateId(row));
        Assert.Equal("Keep A  K", chat.KeepCardTitle(row));
        Assert.Equal("Keep A, K", chat.KeepCardSpoken(row));

        // Tab cycles A -> B only while focus is inside the card, without mutating the saved project.
        Assert.False(chat.HandleChangeKey("tab"));
        Assert.Equal("A", chat.ActiveAlternateId(row));
        Assert.True(chat.HandleChangeKey("tab", focusInCard: true));
        Assert.Equal("B", chat.ActiveAlternateId(row));
        Assert.Equal("Keep B  K", chat.KeepCardTitle(row));
        Assert.Equal("Keep B, K", chat.KeepCardSpoken(row));
        Assert.Contains("Version B of 3, Second opening line", announcements);
        Assert.Equal("Preview B", chat.ChangePlaybackLabel);
        Assert.Equal(AgentChangeContext.Build(change with { Patch = patchB }, projectB).After, chat.SelectedContext(row).After);
        Assert.Equal(projectA.Edits.CutWordIds, editor.Project.Edits.CutWordIds);
        Assert.True(chat.UsesTemporaryPreview);
        var previewB = chat.PreviewProject();
        Assert.Equal(projectB.Edits.CutWordIds, previewB.Edits.CutWordIds);
        Assert.True(chat.IsSelectedPreview(previewB));
        Assert.False(chat.ShowsAfter(previewB));
        var spanB = chat.ChangePreviewSpan(row.Entry, RenderCallerInputs.Timeline(previewB, clipId), clipId);
        Assert.True(spanB.End > spanB.Start);

        // Before/After on B toggles between Before (basis) and B's temporary preview.
        Assert.True(chat.HandleChangeKey("\\"));
        Assert.True(chat.ComparingBefore);
        Assert.Equal(basis.Edits.CutWordIds, chat.PreviewProject().Edits.CutWordIds);
        Assert.True(chat.HandleChangeKey("\\"));
        Assert.False(chat.ComparingBefore);
        Assert.Equal("B", chat.PreviewAlternateId);
        Assert.Equal(projectB.Edits.CutWordIds, chat.PreviewProject().Edits.CutWordIds);

        // Pill click jumps directly to C, then back to B.
        chat.SelectChangeAlternate(row, "C");
        Assert.Equal("C", chat.ActiveAlternateId(row));
        Assert.Equal("Keep C  K", chat.KeepCardTitle(row));
        chat.SelectChangeAlternate(row, "B");
        Assert.Equal("B", chat.ActiveAlternateId(row));

        // Keep B applies B, keeps it, and withdraws the others in one undo step.
        Assert.True(chat.HandleChangeKey("k"));
        Assert.Equal(projectB.Edits.CutWordIds, editor.Project.Edits.CutWordIds);
        Assert.Null(editor.Project.AgentThread!.Turns[0].Changes[0].Alternates);
        Assert.Contains("You kept version B of Hook.", announcements);

        // Editor Undo restores A and all 3 alternates in one undo step.
        editor.Undo();
        Assert.Equal(projectA.Edits.CutWordIds, editor.Project.Edits.CutWordIds);
        Assert.Equal(3, editor.Project.AgentThread!.Turns[0].Changes[0].Alternates?.Count);

        // Keep B again, then non-alternate card does not steal Tab, and Undo X removes B cleanly.
        var reopened = Assert.Single(chat.ReviewRows);
        chat.OpenReviewRow(reopened);
        chat.SelectChangeAlternate(reopened, "B");
        Assert.True(chat.HandleChangeKey("k"));
        var doneRow = Assert.Single(chat.ReviewRows);
        chat.OpenReviewRow(doneRow);
        Assert.False(chat.HandleChangeKey("tab", focusInCard: true));
        Assert.False(chat.HandleChangeKey("tab", focusInCard: true, isRepeat: true));
        Assert.True(chat.HandleChangeKey("x"));
        Assert.Equal(basis.Edits.CutWordIds, editor.Project.Edits.CutWordIds);

        // Verify WinUI page wiring for pills, Tab and temporary preview override.
        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var editCard = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.EditCard.cs"));
        Assert.Contains("VirtualKey.Tab => \"tab\"", editCard);
        Assert.DoesNotContain("CreateVersionPillButton", editCard);
        Assert.Contains("Replay", ChangeCardPresentation.ControlKeys(true));
        Assert.Contains("ChangeCardPresentation.VersionRowAutomationId", editCard);
        Assert.Contains("Next version, Tab", editCard);
        Assert.Contains("chat.KeepCardTitle(row)", editCard);
        var editorPage = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.xaml.cs"));
        Assert.Contains("UsesTemporaryPreview", editorPage);
    }

    [Fact]
    public void ClaudeModeDoneRowShowsOtherVersions()
    {
        var basis = Basis();
        var clipId = basis.Edits.Clips[0].Id;
        var words = basis.Transcript!.Words.Where(word => word.Kind == WordKind.Word).ToArray();
        Assert.True(words.Length >= 4);

        var projectA = basis with { Edits = basis.Edits with { CutWordIds = [words[0].Id] } };
        var projectB = basis with { Edits = basis.Edits with { CutWordIds = [words[1].Id] } };
        var projectC = basis with { Edits = basis.Edits with { CutWordIds = [words[2].Id] } };
        var patchA = Assert.IsType<AgentChange>(AgentTurns.Change(basis, projectA, "a", "A", "Cut")).Patch;
        var patchB = Assert.IsType<AgentChange>(AgentTurns.Change(basis, projectB, "b", "B", "Cut")).Patch;
        var patchC = Assert.IsType<AgentChange>(AgentTurns.Change(basis, projectC, "c", "C", "Cut")).Patch;
        var claudeChange = new AgentChange("t1-c1", "Hook", "Agent edit", AgentChangeState.Applied, patchA,
            Review: AgentReviewState.Kept, Version: 1, ClipId: clipId,
            Alternates: [
                new("A", "First hook", patchA),
                new("B", "Second hook", patchB),
                new("C", "Third hook", patchC),
            ],
            ChosenAlternate: "A");
        var turn = new AgentTurn("t1", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Pick a hook", []),
            "fixture", "fixture", "Picked A", [], AgentTurnState.Kept, [claudeChange], [], [], WasKept: true);
        var saved = AgentTurns.Record(turn, projectA, "fixture");

        var editor = new EditorViewModel(saved);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject, openOffer: (_, _) => Task.CompletedTask);
        editor.Changed += (_, _) => chat.UpdateProject();

        var doneRow = Assert.Single(chat.ReviewRows);
        Assert.Equal(AgentReviewState.Kept, doneRow.State);
        var (time, marker) = chat.ReviewRowDetails(doneRow);
        Assert.Equal("2 other versions", marker);
        Assert.Equal($"{time}, Hook, Kept, 2 other versions", doneRow.AccessibilityName(time, marker));

        // Previewing B then going back to the applied A ends B's temporary preview.
        chat.OpenReviewRow(doneRow);
        chat.SelectChangeAlternate(doneRow, "B");
        Assert.True(chat.UsesTemporaryPreview);
        chat.SelectChangeAlternate(doneRow, "A");
        Assert.False(chat.UsesTemporaryPreview);

        // Switching to free B from Done enables Keep B in one undo step.
        chat.SelectChangeAlternate(doneRow, "B");
        Assert.Null(chat.KeepCardReason(doneRow));
        Assert.True(chat.HandleChangeKey("k"));
        Assert.Equal(projectB.Edits.CutWordIds, editor.Project.Edits.CutWordIds);
        Assert.Equal("Kept", chat.ReviewRowDetails(Assert.Single(chat.ReviewRows)).Marker);
        editor.Undo();
        Assert.Equal(projectA.Edits.CutWordIds, editor.Project.Edits.CutWordIds);
        Assert.Equal("2 other versions", chat.ReviewRowDetails(Assert.Single(chat.ReviewRows)).Marker);
    }

    /// <summary>#114 A1: Tab cycles versions only while focus is inside a versioned card; outside the card or on a
    /// single-version card, including held Tab, it stays ordinary focus traversal.</summary>
    [Fact]
    public void TabCyclesVersionsOnlyWhileFocusIsInsideAVersionedCard()
    {
        var basis = Basis();
        var clipId = basis.Edits.Clips[0].Id;
        var words = basis.Transcript!.Words.Where(word => word.Kind == WordKind.Word).ToArray();
        Assert.True(words.Length >= 3);

        var projectA = basis with { Edits = basis.Edits with { CutWordIds = [words[0].Id] } };
        var projectB = basis with { Edits = basis.Edits with { CutWordIds = [words[1].Id] } };
        var patchA = Assert.IsType<AgentChange>(AgentTurns.Change(basis, projectA, "a", "A", "Cut")).Patch;
        var patchB = Assert.IsType<AgentChange>(AgentTurns.Change(basis, projectB, "b", "B", "Cut")).Patch;

        var multiChange = new AgentChange("t1-c1", "Hook", "Agent edit", AgentChangeState.Applied, patchA,
            Review: AgentReviewState.NeedsYou, Version: 1, ClipId: clipId,
            Alternates: [new("A", "Hook A", patchA), new("B", "Hook B", patchB)],
            ChosenAlternate: "A");
        var turn = new AgentTurn("t1", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Two hooks", []),
            "fixture", "fixture", "Two hooks", [], AgentTurnState.Pending, [multiChange], [], []);
        var proposed = AgentTurns.Record(turn, projectA, "fixture");

        var editor = new EditorViewModel(proposed);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Changed += (_, _) => chat.UpdateProject();

        var row = Assert.Single(chat.ReviewRows);
        chat.OpenReviewRow(row);

        // Outside the card: plain Tab and held Tab must not cycle or swallow focus traversal.
        var playButton = new Microsoft.UI.Xaml.DependencyObject();
        Assert.False(chat.HandleChangeKey("tab", focusedElement: playButton));
        Assert.Equal("A", chat.ActiveAlternateId(row));
        Assert.False(chat.HandleChangeKey("tab", focusedElement: playButton, isRepeat: true));
        Assert.Equal("A", chat.ActiveAlternateId(row));

        // Inside the versioned card: plain Tab cycles A -> B, held Tab stays absorbed on B.
        Assert.True(chat.HandleChangeKey("tab", focusedElement: playButton, focusInCard: true));
        Assert.Equal("B", chat.ActiveAlternateId(row));
        Assert.True(chat.HandleChangeKey("tab", focusedElement: playButton, isRepeat: true, focusInCard: true));
        Assert.Equal("B", chat.ActiveAlternateId(row));

        // On a single-version card, plain and held Tab never return handled, even with focus inside the card.
        chat.KeepChangeCard(row);
        var single = Assert.Single(chat.ReviewRows);
        chat.OpenReviewRow(single);
        Assert.False(chat.HandleChangeKey("tab", isRepeat: true, focusInCard: true));
        Assert.False(chat.HandleChangeKey("tab", focusInCard: true));
        Assert.False(chat.HandleChangeKey("tab", isRepeat: true));
        Assert.False(chat.HandleChangeKey("tab"));

        // Verify WinUI page checks ChangeCardHost ancestry, excludes Shift, and intercepts Tab on ChangeCardHost.
        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var editCard = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.EditCard.cs"));
        Assert.Contains("InputState.DescendsFrom(element, ChangeCardHost)", editCard);
        Assert.Contains("InputState.Down(VirtualKey.Shift)", editCard);
        Assert.Contains("ChangeCardPreviewKeyDown", editCard);
        var integration = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.Integration.cs"));
        Assert.DoesNotContain("ChangeCardHost", integration);
        Assert.Contains("ChangeCardHost.PreviewKeyDown += ChangeCardPreviewKeyDown;",
            File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.AgentChat.cs")));
    }

    /// <summary>#114 A6: each version shows only its own check reason; a clean alternate never inherits the applied
    /// version's warning.</summary>
    [Fact]
    public void CleanAlternateShowsNoWarningFromFlaggedAppliedVersion()
    {
        var basis = Basis();
        var clipId = basis.Edits.Clips[0].Id;
        var words = basis.Transcript!.Words.Where(word => word.Kind == WordKind.Word).ToArray();
        Assert.True(words.Length >= 4);

        var projectA = basis with { Edits = basis.Edits with { CutWordIds = [words[0].Id] } };
        var projectB = basis with { Edits = basis.Edits with { CutWordIds = [words[1].Id] } };
        var projectC = basis with { Edits = basis.Edits with { CutWordIds = [words[2].Id] } };
        var patchA = Assert.IsType<AgentChange>(AgentTurns.Change(basis, projectA, "a", "A", "Cut")).Patch;
        var patchB = Assert.IsType<AgentChange>(AgentTurns.Change(basis, projectB, "b", "B", "Cut")).Patch;
        var patchC = Assert.IsType<AgentChange>(AgentTurns.Change(basis, projectC, "c", "C", "Cut")).Patch;

        var change = new AgentChange("t1-c1", "Hook", "Agent edit", AgentChangeState.Applied, patchA,
            Check: "Ends mid-breath.", Review: AgentReviewState.NeedsYou, Version: 1, ClipId: clipId,
            Alternates: [
                new("A", "Flagged A", patchA, Check: "Ends mid-breath."),
                new("B", "Clean B", patchB, Check: null),
                new("C", "Own check C", patchC, Check: "Slightly rushed."),
            ],
            ChosenAlternate: "A");
        var turn = new AgentTurn("t1", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Three hooks", []),
            "fixture", "fixture", "Three hooks", [], AgentTurnState.Pending, [change], [], []);
        var proposed = AgentTurns.Record(turn, projectA, "fixture");

        var editor = new EditorViewModel(proposed);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Changed += (_, _) => chat.UpdateProject();

        var row = Assert.Single(chat.ReviewRows);
        chat.OpenReviewRow(row);
        Assert.Equal("Ends mid-breath.", chat.CardCheckReason(row));

        chat.SelectChangeAlternate(row, "B");
        Assert.Null(chat.CardCheckReason(row));

        chat.SelectChangeAlternate(row, "C");
        Assert.Equal("Slightly rushed.", chat.CardCheckReason(row));

        // Single-version row still displays its own check reason.
        chat.SelectChangeAlternate(row, "A");
        chat.KeepChangeCard(row);
        var single = Assert.Single(chat.ReviewRows);
        Assert.Equal("Ends mid-breath.", chat.CardCheckReason(single));

        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var editCard = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.EditCard.cs"));
        Assert.Contains("chat.CardCheckReason(row)", editCard);
    }

    /// <summary>#114 A8: reopening the same card resets any temporary alternate or Before preview back to the applied
    /// version so the card label and playback agree.</summary>
    [Fact]
    public void ReopeningSameCardResetsTemporaryPreviewToAppliedVersion()
    {
        var basis = Basis();
        var clipId = basis.Edits.Clips[0].Id;
        var words = basis.Transcript!.Words.Where(word => word.Kind == WordKind.Word).ToArray();
        Assert.True(words.Length >= 3);

        var projectA = basis with { Edits = basis.Edits with { CutWordIds = [words[0].Id] } };
        var projectB = basis with { Edits = basis.Edits with { CutWordIds = [words[1].Id] } };
        var patchA = Assert.IsType<AgentChange>(AgentTurns.Change(basis, projectA, "a", "A", "Cut")).Patch;
        var patchB = Assert.IsType<AgentChange>(AgentTurns.Change(basis, projectB, "b", "B", "Cut")).Patch;

        var claudeChange = new AgentChange("t1-c1", "Hook", "Agent edit", AgentChangeState.Applied, patchA,
            Review: AgentReviewState.Kept, Version: 1, ClipId: clipId,
            Alternates: [new("A", "First hook", patchA), new("B", "Second hook", patchB)],
            ChosenAlternate: "A");
        var turn = new AgentTurn("t1", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Pick a hook", []),
            "fixture", "fixture", "Picked A", [], AgentTurnState.Kept, [claudeChange], [], [], WasKept: true);
        var saved = AgentTurns.Record(turn, projectA, "fixture");

        var editor = new EditorViewModel(saved);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject);
        editor.Changed += (_, _) => chat.UpdateProject();
        var previewEnded = 0;
        chat.ChangePreviewEnded += () => previewEnded++;

        var doneRow = Assert.Single(chat.ReviewRows);
        chat.OpenReviewRow(doneRow);
        chat.SelectChangeAlternate(doneRow, "B");
        var previewB = chat.PreviewProject();
        Assert.Equal("B", chat.ActiveAlternateId(doneRow));
        Assert.True(chat.UsesTemporaryPreview);
        Assert.Equal("B", chat.PreviewAlternateId);
        Assert.True(chat.IsSelectedPreview(previewB));

        // Clicking the same Done row again resets both the card selection and the installed preview to applied A.
        chat.OpenReviewRow(doneRow);
        Assert.Equal("A", chat.ActiveAlternateId(doneRow));
        Assert.False(chat.UsesTemporaryPreview);
        Assert.Null(chat.PreviewAlternateId);
        Assert.Equal(1, previewEnded);
        Assert.False(chat.IsSelectedPreview(previewB));
        Assert.True(chat.IsSelectedPreview(editor.Project));

        // Reopening after toggling Before also clears the Before preview.
        Assert.True(chat.HandleChangeKey("\\"));
        Assert.True(chat.ComparingBefore);
        chat.OpenReviewRow(doneRow);
        Assert.False(chat.ComparingBefore);
        Assert.False(chat.UsesTemporaryPreview);
        Assert.Equal(2, previewEnded);
    }

    /// <summary>#114 A4: cycling versions updates keyed card parts in place and moves focus to the selected version pill
    /// (falling back to Next version) when the previously focused action becomes disabled.</summary>
    [Fact]
    public void ChangeCardUpdatesPartsInPlaceAndFallsBackFocusWhenCyclingDisablesAction()
    {
        // Reconciling card sections and buttons keeps identical instances across version cycles.
        var sections = new List<object>();
        var sectionParts = new Dictionary<string, object>(StringComparer.Ordinal);
        KeyedParts.Reconcile(sections, sectionParts,
            ChangeCardPresentation.SectionKeys(hasAlternates: true,
                hasCheck: false, hasDisabled: false, hasUndoConfirmation: false),
            _ => new object(), (_, _) => { });
        var headerInstance = sectionParts["header"];
        var versionsInstance = sectionParts["versions"];
        var controlsInstance = sectionParts["controls"];

        // Cycling from A to a flagged B that a later edit overlaps inserts the check and the disabled reason without
        // recreating header, versions, or controls.
        KeyedParts.Reconcile(sections, sectionParts,
            ChangeCardPresentation.SectionKeys(hasAlternates: true,
                hasCheck: true, hasDisabled: true, hasUndoConfirmation: false),
            _ => new object(), (_, _) => { });
        Assert.Contains("before", sectionParts.Keys);
        Assert.Contains("after", sectionParts.Keys);
        Assert.Same(headerInstance, sectionParts["header"]);
        Assert.Same(versionsInstance, sectionParts["versions"]);
        Assert.Same(controlsInstance, sectionParts["controls"]);
        Assert.True(sectionParts.ContainsKey("check"));
        Assert.True(sectionParts.ContainsKey("disabled"));

        // Focused Compare or Keep on A -> cycle to B where Compare & Keep are disabled: focus moves to the selected
        // version pill B.
        var blockedBEnabled = new Dictionary<string, bool>(StringComparer.Ordinal)
        {
            [ChangeCardPresentation.VersionRowAutomationId("A")] = true,
            [ChangeCardPresentation.VersionRowAutomationId("B")] = true,
            [ChangeCardPresentation.ControlAutomationId("Compare")] = false,
            [ChangeCardPresentation.NextVersionAutomationId] = true,
            [ChangeCardPresentation.ControlAutomationId("Revise")] = true,
            [ChangeCardPresentation.ControlAutomationId("Undo")] = true,
            [ChangeCardPresentation.ControlAutomationId("Keep")] = false,
        };
        Assert.Equal(ChangeCardPresentation.VersionRowAutomationId("B"),
            ChangeCardPresentation.ResolveFocusTarget(ChangeCardPresentation.ControlAutomationId("Compare"), blockedBEnabled, "B"));
        Assert.Equal(ChangeCardPresentation.VersionRowAutomationId("B"),
            ChangeCardPresentation.ResolveFocusTarget(ChangeCardPresentation.ControlAutomationId("Keep"), blockedBEnabled, "B"));

        // When the selected pill is also disabled (e.g. turn still publishing), focus falls back to Next version.
        var waitingEnabled = new Dictionary<string, bool>(blockedBEnabled, StringComparer.Ordinal)
        {
            [ChangeCardPresentation.VersionRowAutomationId("A")] = false,
            [ChangeCardPresentation.VersionRowAutomationId("B")] = false,
        };
        Assert.Equal(ChangeCardPresentation.NextVersionAutomationId,
            ChangeCardPresentation.ResolveFocusTarget(ChangeCardPresentation.ControlAutomationId("Keep"), waitingEnabled, "B"));

        // An enabled focused control stays focused; focus outside the card is never stolen.
        Assert.Equal(ChangeCardPresentation.ControlAutomationId("Revise"),
            ChangeCardPresentation.ResolveFocusTarget(ChangeCardPresentation.ControlAutomationId("Revise"), blockedBEnabled, "B"));
        Assert.Null(ChangeCardPresentation.ResolveFocusTarget(null, blockedBEnabled, "B"));

        // EditorPage.EditCard.cs updates in place via KeyedParts rather than replacing ChangeCardHost.Child every refresh.
        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var editCard = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.EditCard.cs"));
        Assert.Contains("KeyedParts.Reconcile", editCard);
        var page = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.xaml"));
        var thread = File.ReadAllText(Path.Combine(winui, "Controls", "AgentChatView.xaml.cs"));
        Assert.DoesNotContain("x:Name=\"ChangeCardHost\"", page);
        Assert.Contains("ChangeCardHost", thread);
        Assert.DoesNotContain("ChangeCardHost", File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.Integration.cs")));
        Assert.Contains("ChangeCardPresentation.ResolveFocusTarget", editCard);
        Assert.DoesNotContain("ChangeCardHost.Child = layout;", editCard);
    }

    /// <summary>#114 A5: at a 220 px narrow stage (640 px window in Two-Pane Focus) and below 360 px, the change card's
    /// action row wraps with zero overlap or overflow, and version text wraps inside a star-column Grid.</summary>
    [Fact]
    public void NarrowStageChangeCardWrapsActionsAndVersionTextAt220Px()
    {
        // Five padded actions on a two-version card: Before·After, Tab next version, Revise, Undo, Keep A.
        (double Width, double Height)[] items = [(112, 26), (116, 26), (76, 26), (68, 26), (76, 26)];

        static void AssertNoOverlapOrOverflow(ChangeCardPresentation.CardItemRect[] rects, double maxWidth)
        {
            foreach (var rect in rects)
            {
                Assert.True(rect.X >= 0, $"Rect X={rect.X} is negative");
                Assert.True(rect.X + rect.Width <= maxWidth + 0.01, $"Rect right edge {rect.X + rect.Width} exceeds {maxWidth}");
            }
            for (var i = 0; i < rects.Length; i++)
                for (var j = i + 1; j < rects.Length; j++)
                {
                    var a = rects[i];
                    var b = rects[j];
                    var overlaps = a.X < b.X + b.Width && a.X + a.Width > b.X && a.Y < b.Y + b.Height && a.Y + a.Height > b.Y;
                    Assert.False(overlaps, $"Items {i} and {j} overlap");
                }
        }

        // At 220 px stage width (204 px inside ChangeCardHost's 8 px horizontal padding), actions wrap into rows without clipping.
        const double narrow220Inner = 220 - 16;
        var narrow = ChangeCardPresentation.WrapControls(items, narrow220Inner, spacing: 6, trailingStart: 2);
        Assert.True(narrow.Width <= narrow220Inner + 0.01);
        Assert.True(narrow.Rects.Select(rect => rect.Y).Distinct().Count() >= 3);
        AssertNoOverlapOrOverflow(narrow.Rects, narrow220Inner);

        // Below 360 px stage width (344 px inner), the compare/cycle cluster and Revise/Undo/Keep wrap onto two clean rows.
        const double compact360Inner = 360 - 16;
        var compact = ChangeCardPresentation.WrapControls(items, compact360Inner, spacing: 6, trailingStart: 2);
        Assert.True(compact.Width <= compact360Inner + 0.01);
        Assert.Equal(2, compact.Rects.Select(rect => rect.Y).Distinct().Count());
        Assert.Equal(compact.Rects[0].Y, compact.Rects[1].Y);
        Assert.True(compact.Rects[2].Y > compact.Rects[0].Y);
        Assert.Equal(compact.Rects[2].Y, compact.Rects[4].Y);
        AssertNoOverlapOrOverflow(compact.Rects, compact360Inner);

        // On a wide stage (600 px), all five fit on one row with Revise/Undo/Keep aligned to the trailing edge.
        const double wideInner = 600 - 16;
        var wide = ChangeCardPresentation.WrapControls(items, wideInner, spacing: 6, trailingStart: 2);
        Assert.Single(wide.Rects.Select(rect => rect.Y).Distinct());
        Assert.Equal(wideInner, wide.Rects[^1].X + wide.Rects[^1].Width, 2);
        AssertNoOverlapOrOverflow(wide.Rects, wideInner);

        // Verify EditorPage.EditCard.cs uses the wrapping panel for actions and a Star-column Grid for version text.
        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var editCard = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.EditCard.cs"));
        Assert.Contains("CardActionsPanel", editCard);
        Assert.Contains("FlowPanel UndoButtonsPanel", editCard);
        Assert.DoesNotContain("LeftControlsPanel", editCard);
        Assert.Contains("HorizontalContentAlignment = HorizontalAlignment.Stretch", editCard);
        Assert.Contains("lineGrid.ColumnDefinitions", editCard);
    }

    /// <summary>#114 A7: both version pills and version rows expose UI Automation SelectionItem (IsSelected) inside a
    /// single-selection container so Narrator reads "selected" on open and after cycling.</summary>
    [Fact]
    public void NamedVersionRowsExposeSelectionItemToUiAutomation()
    {
        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var controlPath = Path.Combine(winui, "Controls", "VersionOptionButton.cs");
        Assert.True(File.Exists(controlPath), "VersionOptionButton.cs must define the UIA SelectionItem control.");
        var control = File.ReadAllText(controlPath);
        Assert.Contains("ButtonAutomationPeer(owner), ISelectionItemProvider", control);
        Assert.Contains("PatternInterface.SelectionItem", control);
        Assert.Contains("public bool IsSelected => owner.Selected;", control);
        Assert.Contains("SelectionItemPatternIdentifiers.IsSelectedProperty", control);
        Assert.Contains("AutomationEvents.SelectionItemPatternOnElementSelected", control);
        Assert.Contains("ISelectionProvider", control);
        Assert.Contains("public bool CanSelectMultiple => false;", control);
        Assert.Contains("public bool IsSelectionRequired => true;", control);

        var editCard = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.EditCard.cs"));
        Assert.DoesNotContain("VersionSelectionPanel PillsPanel", editCard);
        Assert.Contains("VersionSelectionPanel VersionsPanel", editCard);
        Assert.Contains("card.VersionsPanel.SelectOption(activeId);", editCard);
        // #114 B4: the peer follows the single-selection, selection-required contract in VersionSelection.
        Assert.Contains("VersionSelection.Add(owner.Selected, owner.Container?.HasSelection == true)", control);
        Assert.Contains("VersionSelection.Remove(owner.Selected)", control);
        Assert.Contains("VersionSelection.Apply(", control);
    }

    private sealed class FakeVersion(string id, bool selected)
    {
        public string Id { get; } = id;
        public bool Selected { get; set; } = selected;
    }

    /// <summary>#114 B4: UIA single selection. Select replaces the selection with every state set before any event goes
    /// out; adding another version or removing the selected one is refused.</summary>
    [Fact]
    public void VersionSelectionKeepsExactlyOneVersionSelected()
    {
        FakeVersion[] versions = [new("A", true), new("B", false), new("C", false)];
        var selectedAtEvents = new List<int>();
        var changed = VersionSelection.Apply(versions, item => item.Id == "B", item => item.Selected,
            (item, selected) => item.Selected = selected);
        foreach (var _ in changed) selectedAtEvents.Add(versions.Count(item => item.Selected));
        Assert.Equal(["A", "B"], changed.Select(item => item.Id));
        Assert.Equal([1, 1], selectedAtEvents);
        Assert.Equal(["B"], versions.Where(item => item.Selected).Select(item => item.Id));
        Assert.Empty(VersionSelection.Apply(versions, item => item.Id == "B", item => item.Selected, (item, selected) => item.Selected = selected));

        Assert.Throws<InvalidOperationException>(() => VersionSelection.Add(itemSelected: false, anySelected: true));
        Assert.False(VersionSelection.Add(itemSelected: true, anySelected: true));
        Assert.True(VersionSelection.Add(itemSelected: false, anySelected: false));
        Assert.Throws<InvalidOperationException>(() => VersionSelection.Remove(itemSelected: true));
        VersionSelection.Remove(itemSelected: false);
    }

    /// <summary>#114 V5: Apply changes nothing unless exactly one version matches; none or several is refused.</summary>
    [Fact]
    public void VersionSelectionRefusesNoneOrSeveralMatchesAndChangesNothing()
    {
        FakeVersion[] versions = [new("A", true), new("B", false), new("C", false)];
        Assert.Throws<InvalidOperationException>(() => VersionSelection.Apply(versions, item => item.Id == "D", item => item.Selected,
            (item, selected) => item.Selected = selected));
        Assert.Equal(["A"], versions.Where(item => item.Selected).Select(item => item.Id));
        Assert.Throws<InvalidOperationException>(() => VersionSelection.Apply(versions, item => item.Id != "A", item => item.Selected,
            (item, selected) => item.Selected = selected));
        Assert.Equal(["A"], versions.Where(item => item.Selected).Select(item => item.Id));
    }

    [Fact]
    public void AgentToolDefinitionsInlineEffectSchemasAndIncludeBlurGuidance()
    {
        var definitions = VoxClip.Core.Services.Project.HarnessToolDefinition.AgentDefinitions(FixtureLoader.SharedRoot);
        var raw = definitions.ToJsonString();
        Assert.DoesNotContain("\"$ref\"", raw);
        var propose = Assert.Single(definitions.OfType<JsonObject>(), item => (string?)item["name"] == "propose_timeline");
        Assert.Contains("whoosh, pop and ding", (string)propose["description"]!);
        Assert.Contains("blur", (string)propose["description"]!);
    }

    private static JsonObject EffectProposal(string kind, string field, JsonNode value) => new()
    {
        ["kind"] = kind, ["startWord"] = 10, ["endWord"] = 11, ["reason"] = "Highlight the lantern.", [field] = value
    };

    private static async Task<(EditorViewModel Editor, AgentChatViewModel Chat)> OpenEffectChatAsync(JsonNode[] effects)
    {
        var editor = new EditorViewModel(Basis());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(new RawCompletion(null,
            new JsonObject { ["say"] = "Effects", ["done"] = true, ["calls"] = new JsonArray(new JsonObject
            {
                ["tool"] = "propose_timeline", ["args"] = new JsonObject
                {
                    ["clipId"] = editor.Project.Edits.Clips[0].Id, ["reason"] = "Highlight the lantern.", ["effects"] = new JsonArray(effects)
                }
            }) }, model, new StopKind.Complete(), null, null)));
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        await chat.SendAsync("Highlight the lantern", TestContext.Current.CancellationToken);
        return (editor, chat);
    }

    private static Project Basis() => ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));

    private static RawCompletion Completion(JsonNode reply, string model) => new(null, reply.DeepClone(), model, new StopKind.Complete(), null, null);

    private static RawCompletion Completion(string model, bool done = true) => new(null,
        new JsonObject { ["say"] = "Ready", ["done"] = done, ["calls"] = new JsonArray() }, model, new StopKind.Complete(), null, null);

    private static AgentTurn Turn() => new("turn", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Edit this", []),
        "claude-code", "fixture", "Changed the edit", [], AgentTurnState.Pending, [], [], []);

    private static string CurrentPromptMessage(string instruction)
    {
        const string marker = "CURRENT USER MESSAGE AND CONTEXT (data)\n";
        var index = instruction.IndexOf(marker, StringComparison.Ordinal);
        if (index < 0) return instruction;
        var start = index + marker.Length;
        var end = instruction.IndexOf('\n', start);
        return end < 0 ? instruction[start..] : instruction[start..end];
    }

    private static string[] QuoteTexts(AgentChatViewModel chat) => chat.QuoteRows.Select(row => row.Entry.Request.Text).ToArray();

    private static async Task WaitUntilAsync(Func<bool> condition, CancellationToken ct)
    {
        // Returns as soon as the condition holds; the 30 s bound only matters on a loaded 3-core runner.
        var deadline = DateTimeOffset.UtcNow + TimeSpan.FromSeconds(30);
        while (!condition())
        {
            ct.ThrowIfCancellationRequested();
            if (DateTimeOffset.UtcNow >= deadline) throw new TimeoutException("Condition was not met before deadline.");
            await Task.Delay(10, ct);
        }
    }

    /// <summary>Runs <paramref name="body"/> on one thread that owns a <see cref="SynchronizationContext"/>, as the WinUI app
    /// runs the chat on its UI thread (r26b G4). The session resumes its runs on the context it was called from, so two runs
    /// that finish together and the view model's callbacks for them take turns, as in the app. On the test host's thread pool
    /// they could overlap, and one callback's stale project could overwrite the other run's stop row.</summary>
    private static Task OnUiThread(Func<Task> body)
    {
        var finished = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thread = new Thread(() =>
        {
            var context = new UiThreadContext();
            SynchronizationContext.SetSynchronizationContext(context);
            Task task;
            try { task = body(); }
            catch (Exception error) { task = Task.FromException(error); }
            task.ContinueWith(_ => context.Complete(), CancellationToken.None, TaskContinuationOptions.None, TaskScheduler.Default);
            context.Run();
            if (context.Failure is { } failure) finished.TrySetException(failure);
            else if (task.Exception is { } faulted) finished.TrySetException(faulted.InnerExceptions);
            else if (task.IsCanceled) finished.TrySetCanceled();
            else finished.TrySetResult();
        }) { IsBackground = true, Name = "Test UI thread" };
        thread.Start();
        return finished.Task;
    }

    /// <summary>The one-thread context <see cref="OnUiThread"/> pumps until its body ends.</summary>
    private sealed class UiThreadContext : SynchronizationContext
    {
        private readonly Queue<(SendOrPostCallback Callback, object? State)> queue = new();
        private bool completed;

        internal Exception? Failure { get; private set; }

        public override void Post(SendOrPostCallback d, object? state)
        {
            lock (queue)
            {
                if (!completed)
                {
                    queue.Enqueue((d, state));
                    Monitor.Pulse(queue);
                    return;
                }
            }
            // Work posted after the body ended (a run still unwinding) has no pump left, so it runs on the pool.
            ThreadPool.QueueUserWorkItem(_ => d(state));
        }

        public override void Send(SendOrPostCallback d, object? state) => throw new NotSupportedException();

        public override SynchronizationContext CreateCopy() => this;

        internal void Complete()
        {
            lock (queue)
            {
                completed = true;
                Monitor.Pulse(queue);
            }
        }

        internal void Run()
        {
            while (true)
            {
                (SendOrPostCallback Callback, object? State) item;
                lock (queue)
                {
                    while (queue.Count == 0 && !completed) Monitor.Wait(queue);
                    if (queue.Count == 0) return;
                    item = queue.Dequeue();
                }
                try { item.Callback(item.State); }
                catch (Exception error) { Failure ??= error; }
            }
        }
    }

    private static Project FiveQuestions() =>
        ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/five-questions.voxclip"));

    /// <summary>#110's card acts on one change while another clip's turn runs: Keep, Revise and Undo stay on for Clip 1's change, the
    /// change a running Revise targets waits and reads Revising, and Clip 1's Undo survives the other turns finishing.</summary>
    [Fact]
    public Task ChangeCardActsOnOneChangeWhileAnotherClipsTurnRuns() => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2", clip3 = "fq-clip-3";
        var entered = 0;
        var bothIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        static RawCompletion Speed(string model, string clipId, string reason, double rate) => new(null, new JsonObject
        {
            ["say"] = reason,
            ["done"] = true,
            ["calls"] = new JsonArray(new JsonObject
            {
                ["tool"] = "propose_timeline",
                ["args"] = new JsonObject { ["clipId"] = clipId, ["reason"] = reason, ["speed"] = new JsonObject { ["rate"] = rate } },
            }),
        }, model, new StopKind.Complete(), null, null);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, cancellation) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("Slow it a little", StringComparison.Ordinal) || message.Contains("Warm Clip 3", StringComparison.Ordinal))
            {
                if (Interlocked.Increment(ref entered) == 2) bothIn.TrySetResult();
                await release.Task.WaitAsync(cancellation);
                return Completion(model);
            }
            return message.Contains("Speed up Clip 1", StringComparison.Ordinal)
                ? Speed(model, clip1, "Speed up Clip 1", 1.15) : Speed(model, clip2, "Speed up Clip 2", 1.2);
        });
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        try
        {
            chat.SetAim(AgentAim.Clip(clip1));
            await chat.SendAsync("Speed up Clip 1", ct);
            chat.SetAim(AgentAim.Clip(clip2));
            await chat.SendAsync("Speed up Clip 2", ct);
            var t1 = editor.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == "Speed up Clip 1");
            var t2 = editor.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == "Speed up Clip 2");
            var change1 = Assert.Single(t1.Changes);
            var change2 = Assert.Single(t2.Changes);

            chat.SetAim(AgentAim.Change(t2.Id, change2.Id));
            var revising = chat.SendAsync("Slow it a little", ct);
            await WaitUntilAsync(() => chat.WorkingRows.Count >= 1, ct);
            chat.SetAim(AgentAim.Clip(clip3));
            await chat.SendAsync("Warm Clip 3", ct);
            await bothIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);

            var row1 = chat.ReviewRows.Single(row => row.Entry.Turn.Id == t1.Id);
            var row2 = chat.ReviewRows.Single(row => row.Entry.Turn.Id == t2.Id);
            Assert.Equal(AgentReviewState.Revising, row2.DisplayState);
            Assert.NotEqual(AgentReviewState.Revising, row1.DisplayState);
            Assert.Null(chat.KeepCardReason(row1));
            Assert.Null(chat.ReviseCardReason(row1));
            Assert.Null(chat.UndoAction(t1.Id, change1.Id).Reason);
            Assert.Equal(AgentChatViewModel.RunningEditReason, chat.KeepCardReason(row2));
            Assert.NotNull(chat.UndoAction(t2.Id, change2.Id).Reason);

            chat.UndoChangeCard(row1);
            var undone = editor.Project.AgentThread!.Turns.Single(turn => turn.Id == t1.Id);
            Assert.Equal(AgentReviewState.Undone, undone.ReviewState(undone.Changes[0]));
            release.SetResult();
            await revising.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => !chat.IsRunning, ct);
            var after = editor.Project.AgentThread!.Turns.Single(turn => turn.Id == t1.Id);
            Assert.Equal(AgentReviewState.Undone, after.ReviewState(after.Changes[0]));
            Assert.NotNull(after.Changes[0].DecidedAt);
        }
        finally { release.TrySetResult(); }
    });

    /// <summary>A turn steered from Clip 1 onto Clip 2 still owns its Clip 1 change: its card waits with the running-turn reason,
    /// and so does an Undo Both that would take that change along. Another turn's own change on Clip 1 stays editable, and the
    /// steered turn saves everything it made.</summary>
    [Fact]
    public Task ASteeredTurnsOwnCardWaitsUntilTheTurnEnds() => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2";
        TaskCompletionSource Gate() => new(TaskCreationOptions.RunContinuationsAsynchronously);
        var secondIn = Gate();
        var releaseSecond = Gate();
        var steeredIn = Gate();
        var releaseSteered = Gate();
        var calls = 0;
        static RawCompletion Step(string model, string say, bool done, JsonObject? args = null) => new(null, new JsonObject
        {
            ["say"] = say, ["done"] = done,
            ["calls"] = args is null ? new JsonArray() : new JsonArray(new JsonObject { ["tool"] = "propose_timeline", ["args"] = args }),
        }, model, new StopKind.Complete(), null, null);
        static JsonObject Speed(string clip, double rate) => new() { ["clipId"] = clip, ["reason"] = "Speed", ["speed"] = new JsonObject { ["rate"] = rate } };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, cancellation) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("Set the pace", StringComparison.Ordinal)) return Step(model, "Set the pace.", true, Speed(clip1, 1.1));
            if (message.Contains("Warm the look", StringComparison.Ordinal))
                return Step(model, "Warmed.", true, new JsonObject
                {
                    ["clipId"] = clip1, ["reason"] = "Warm", ["look"] = new JsonObject { ["id"] = "softSkin", ["amount"] = 60 },
                });
            if (request.Instruction.Contains("Now Clip 2", StringComparison.Ordinal))
            {
                steeredIn.TrySetResult();
                await releaseSteered.Task.WaitAsync(cancellation);
                return Step(model, "Sped up Clip 2.", true, Speed(clip2, 1.15));
            }
            if (Interlocked.Increment(ref calls) == 1) return Step(model, "Sped up Clip 1.", false, Speed(clip1, 1.2));
            secondIn.TrySetResult();
            await releaseSecond.Task.WaitAsync(cancellation);
            return Step(model, "Looking again.", false);
        });
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        AgentTurn Turn(string text) => editor.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == text);
        AgentChatViewModel.ReviewRow Card(string text) => chat.ReviewRows.First(row => row.Entry.Turn.Request.Text == text);
        try
        {
            chat.SetAim(AgentAim.Clip(clip1));
            await chat.SendAsync("Set the pace", ct);
            await chat.SendAsync("Warm the look", ct);
            var running = chat.SendAsync("Speed it up more", ct);
            await secondIn.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);
            await chat.SendAsync(new AgentRequest("Now Clip 2", [], AgentAim.Clip(clip2)), steer: true, ct: ct);
            releaseSecond.TrySetResult();
            await steeredIn.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);

            var own = Card("Speed it up more");
            Assert.Equal(AgentChatViewModel.RunningEditReason, chat.KeepCardReason(own));
            Assert.Equal(AgentChatViewModel.RunningEditReason, chat.ReviseCardReason(own));
            Assert.Equal(AgentChatViewModel.RunningEditReason, chat.UndoAction(own.Entry.Turn.Id, own.Change.Id).Reason);
            chat.KeepChangeCard(own);
            chat.UndoChangeCard(own);
            Assert.Equal(AgentTurnState.Running, Turn("Speed it up more").State);

            // Undoing the earlier pace would take the running turn's speed along, so it waits too, at the click and at the commit.
            var pace = Card("Set the pace");
            var both = AgentTurns.PlanUndo(editor.Project, pace.Entry.Turn.Id, pace.Change.Id);
            Assert.Contains(both.Dependants, item => item.TurnId == own.Entry.Turn.Id);
            Assert.Equal(AgentChatViewModel.RunningEditReason, chat.UndoAction(pace.Entry.Turn.Id, pace.Change.Id).Reason);
            chat.UndoReviewed(both);
            Assert.Equal(AgentTurnState.Running, Turn("Speed it up more").State);
            Assert.Equal(AgentChangeState.Applied, Turn("Set the pace").Changes[0].State);

            // The look on Clip 1 belongs to a finished turn and overlaps nothing: it stays editable.
            var look = Card("Warm the look");
            Assert.Null(chat.KeepCardReason(look));
            Assert.Null(chat.UndoAction(look.Entry.Turn.Id, look.Change.Id).Reason);
            chat.UndoChangeCard(look);
            Assert.Equal(AgentChangeState.Undone, Turn("Warm the look").Changes[0].State);

            releaseSteered.TrySetResult();
            await running.WaitAsync(TimeSpan.FromSeconds(10), ct);
            await WaitUntilAsync(() => !chat.IsRunning, ct);
            Assert.Equal(AgentTurnState.Pending, Turn("Speed it up more").State);
            Assert.Equal(2, Turn("Speed it up more").Changes.Count);
            Assert.Null(chat.Notice?.Action);
            Assert.Null(chat.UndoAction(own.Entry.Turn.Id, own.Change.Id).Reason);
        }
        finally { releaseSecond.TrySetResult(); releaseSteered.TrySetResult(); }
    });

    /// <summary>Revise on a turn that ran out of steps, then Continue before the draft is sent: the draft waits behind the turn, and
    /// still waits once a steer moves the turn to Clip 2. The turn saves its Clip 2 edit, then the revision goes out and saves too.</summary>
    [Theory, InlineData(true), InlineData(false)]
    public Task ARevisedChangeWaitsForItsContinuedTurn(bool reviseReplyFirst) => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        var limit = TimeSpan.FromSeconds(60);
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2";
        TaskCompletionSource Gate() => new(TaskCreationOptions.RunContinuationsAsynchronously);
        TaskCompletionSource resumedIn = Gate(), releaseResumed = Gate(), steeredIn = Gate(), releaseSteered = Gate(), releaseRevise = Gate();
        int calls = 0, revises = 0;
        static RawCompletion Step(string model, bool done, string? clip = null, double rate = 1) => new(null, new JsonObject
        {
            ["say"] = "Working.", ["done"] = done,
            ["calls"] = clip is null ? new JsonArray() : new JsonArray(new JsonObject
            {
                ["tool"] = "propose_timeline",
                ["args"] = new JsonObject { ["clipId"] = clip, ["reason"] = "Speed", ["speed"] = new JsonObject { ["rate"] = rate } },
            }),
        }, model, new StopKind.Complete(), null, null);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            if (CurrentPromptMessage(request.Instruction).Contains("A little slower", StringComparison.Ordinal))
            {
                Interlocked.Increment(ref revises);
                await releaseRevise.Task.WaitAsync(limit, token);
                return Step(model, true, clip1, 1.1);
            }
            switch (Interlocked.Increment(ref calls))
            {
                case 1: return Step(model, false, clip1, 1.2);
                case 2: return Step(model, false);
                case 3:
                    resumedIn.TrySetResult();
                    await releaseResumed.Task.WaitAsync(limit, token);
                    return Step(model, false);
                default:
                    steeredIn.TrySetResult();
                    await releaseSteered.Task.WaitAsync(limit, token);
                    return Step(model, true, clip2, 1.15);
            }
        });
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject, saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 2));
        AgentTurn Turn(string text) => editor.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == text);
        chat.SetAim(AgentAim.Clip(clip1));
        await chat.SendAsync("Speed it up", ct).WaitAsync(limit, ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(limit, ct);
        chat.ReviseChangeCard(Assert.Single(chat.ReviewRows));
        Assert.Equal(AgentAimKind.Change, chat.CurrentAim.Kind);
        var resuming = chat.ContinueAsync(ct);
        await resumedIn.Task.WaitAsync(limit, ct);
        await chat.SendAsync("A little slower", ct).WaitAsync(limit, ct);
        chat.SetAim(AgentAim.Clip(clip2));
        await chat.SendAsync(new AgentRequest("Now Clip 2", [], AgentAim.Clip(clip2)), steer: true, ct: ct).WaitAsync(limit, ct);
        releaseResumed.SetResult();
        await steeredIn.Task.WaitAsync(limit, ct);
        if (reviseReplyFirst)
        {
            releaseRevise.SetResult();
            await Task.Delay(300, ct);
        }
        Assert.Equal((0, AgentTurnState.Running), (revises, Turn("Speed it up").State));
        releaseSteered.SetResult();
        await WaitUntilAsync(() => Turn("Speed it up").State != AgentTurnState.Running, ct);
        releaseRevise.TrySetResult();
        await resuming.WaitAsync(limit, ct);
        await WaitUntilAsync(() => !chat.IsRunning && revises == 1, ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(limit, ct);
        Assert.Equal((AgentTurnState.Pending, 2), (Turn("Speed it up").State, Turn("Speed it up").Changes.Count));
        Assert.Equal(1.1, editor.Project.ClipControls.Single(entry => entry.ClipId == clip1).Speed);
        Assert.Equal(1.15, editor.Project.ClipControls.Single(entry => entry.ClipId == clip2).Speed);
        Assert.Null(chat.Notice?.Action);
    });

    /// <summary>r18 V5 (WINFIXES2): one project-changing update brings back a failed queued message and lets the question it
    /// held answer. Everything is said in the Mac's order, the quote first and the question last, even though the refresh
    /// nested in the project update already finds that card answerable.</summary>
    [Fact]
    public async Task AFailedMessageThatFreesAQuestionIsQuotedBeforeTheQuestionIsSaid()
    {
        var ct = TestContext.Current.CancellationToken;
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2";
        const string question = "Claude asks about Clip 1: Open on the result?";
        var clip1In = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var clip2In = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var signedOut = 0;
        var asking = new JsonObject
        {
            ["say"] = "Before I start:", ["done"] = false, ["calls"] = new JsonArray(),
            ["question"] = new JsonObject { ["text"] = "Open on the result?", ["answers"] = new JsonArray("Yes", "No") },
        };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, cancellation) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("Tighten the opening.", StringComparison.Ordinal))
            {
                clip1In.TrySetResult();
                await releaseClip1.Task.WaitAsync(cancellation);
                // The creator signs out before the follow-up queued behind this request is checked.
                Interlocked.Exchange(ref signedOut, 1);
                return new RawCompletion(null, asking.DeepClone(), model, new StopKind.Complete(), null, null);
            }
            if (message.Contains("Work on Clip 2", StringComparison.Ordinal))
            {
                clip2In.TrySetResult();
                await releaseClip2.Task.WaitAsync(cancellation);
            }
            return Completion(model);
        })
        {
            StatusProbe = (_, _) => Task.FromResult<ConnectorStatus>(Volatile.Read(ref signedOut) == 1
                ? new ConnectorStatus.Unavailable("Sign in to Claude Code again.")
                : new ConnectorStatus.Ready()),
        };
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        var said = new List<string>();
        try
        {
            chat.SetAim(AgentAim.Clip(clip2));
            var working = chat.SendAsync("Work on Clip 2", ct);
            await clip2In.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.SetAim(AgentAim.Clip(clip1));
            await chat.SendAsync("Tighten the opening.", ct);
            await clip1In.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.SendAsync("Tidy the ending.", ct);
            Assert.Equal(["Tidy the ending."], chat.QueuedBubbles.Select(bubble => bubble.Text));
            chat.Announced += (_, announcement) => { lock (said) said.Add(announcement.Text); };
            releaseClip1.TrySetResult();
            await WaitUntilAsync(() => QuoteTexts(chat).Contains("Tidy the ending."), ct);
            await WaitUntilAsync(() => { lock (said) return said.Contains(question); }, ct);
            string[] lines;
            lock (said) lines = [.. said];
            var quoted = Array.FindIndex(lines, line => line.Contains("Tidy the ending.", StringComparison.Ordinal));
            var asked = Array.IndexOf(lines, question);
            Assert.True(quoted >= 0 && quoted < asked, string.Join(" | ", lines));
            Assert.Single(lines, line => line.Contains(" asks", StringComparison.Ordinal));
            releaseClip2.TrySetResult();
            await working.WaitAsync(TimeSpan.FromSeconds(5), ct);
        }
        finally
        {
            releaseClip1.TrySetResult();
            releaseClip2.TrySetResult();
        }
    }

    [Fact]
    public Task ParallelClipsShowWorkingRowsQueuedBubblesWithRemoveAndPerTurnStop() => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2";
        var entered = 0;
        var bothIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, cancellation) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("First on Clip 1", StringComparison.Ordinal))
            {
                if (Interlocked.Increment(ref entered) == 2) bothIn.TrySetResult();
                await releaseClip1.Task.WaitAsync(cancellation);
                return Completion(model);
            }
            if (message.Contains("Work on Clip 2", StringComparison.Ordinal))
            {
                if (Interlocked.Increment(ref entered) == 2) bothIn.TrySetResult();
                await releaseClip2.Task.WaitAsync(cancellation);
                return Completion(model);
            }
            return Completion(model);
        });
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));

        try
        {
            chat.SetAim(AgentAim.Clip(clip1));
            var sending = chat.SendAsync("First on Clip 1", ct);
            await WaitUntilAsync(() => chat.WorkingRows.Count >= 1, ct);
            chat.SetAim(AgentAim.Clip(clip2));
            await chat.SendAsync("Work on Clip 2", ct);
            await bothIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);

            Assert.Null(chat.SendReason);
            Assert.Equal(2, chat.WorkingRows.Count);
            Assert.Equal(new HashSet<string> { "Clip 1", "Clip 2" }, chat.WorkingRows.Select(row => row.ScopeLabel).ToHashSet());
            Assert.Contains(clip1, chat.ActiveWorkerClipIds);
            Assert.Contains(clip2, chat.ActiveWorkerClipIds);

            chat.SetAim(AgentAim.Clip(clip1));
            await chat.SendAsync("Second on Clip 1", ct);
            await chat.SendAsync("Third on Clip 1", ct);
            Assert.Equal(["Second on Clip 1", "Third on Clip 1"], chat.QueuedBubbles.Select(item => item.Text));
            Assert.Equal(["Up next", "Queued"], chat.QueuedBubbles.Select(item => item.StatusLabel));
            Assert.Equal("Queued · Clip 1", chat.QueuedBubbles[0].WorkingRowLabel);

            var third = chat.QueuedBubbles[^1];
            Assert.True(chat.RemoveQueued(third.Id));
            Assert.Equal(["Second on Clip 1"], chat.QueuedBubbles.Select(item => item.Text));

            var clip1Row = Assert.Single(chat.WorkingRows, row => row.ScopeLabel == "Clip 1");
            chat.Stop(clip1Row.Id);
            releaseClip1.TrySetResult();
            await WaitUntilAsync(() => chat.QueuedBubbles.Count == 0, ct);
            Assert.Contains(chat.WorkingRows, row => row.ScopeLabel == "Clip 2");

            releaseClip2.TrySetResult();
            await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct);

            Assert.Empty(chat.WorkingRows);
            Assert.Contains(chat.Turns, row => row.Turn.Request.Text == "First on Clip 1" && row.Turn.State == AgentTurnState.Stopped);
            Assert.Contains(chat.Turns, row => row.Turn.Request.Text == "Second on Clip 1" && row.Turn.State == AgentTurnState.Kept);
            Assert.Contains(chat.Turns, row => row.Turn.Request.Text == "Work on Clip 2" && row.Turn.State == AgentTurnState.Kept);
            Assert.DoesNotContain(chat.Turns, row => row.Turn.Request.Text == "Third on Clip 1");
        }
        finally
        {
            releaseClip1.TrySetResult();
            releaseClip2.TrySetResult();
        }
    });

    [Fact]
    public Task ParallelTurnsOnOtherClipsSkipPreviewRebuildAndKeepActiveTimelineFast() => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2", clip3 = "fq-clip-3";
        var entered = 0;
        var bothIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        static RawCompletion ProposalReply(string model, string clipId, string reason, string field, JsonNode value, JsonObject? extra = null)
        {
            var args = new JsonObject { ["clipId"] = clipId, ["reason"] = reason, [field] = value };
            if (extra is not null)
                foreach (var (key, node) in extra) args[key] = node?.DeepClone();
            return new(null,
                new JsonObject
                {
                    ["say"] = reason,
                    ["done"] = true,
                    ["calls"] = new JsonArray(new JsonObject
                    {
                        ["tool"] = "propose_timeline",
                        ["args"] = args
                    })
                }, model, new StopKind.Complete(), null, null);
        }

        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, cancellation) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("Edit Clip 2", StringComparison.Ordinal) || message.Contains("Edit Clip 3", StringComparison.Ordinal))
            {
                var isClip2 = message.Contains("Edit Clip 2", StringComparison.Ordinal);
                for (var index = 1; index <= 20; index++)
                {
                    if (request.OnThought is { } onThought)
                        await onThought($"Streaming {(isClip2 ? "Clip 2" : "Clip 3")} step {index}");
                }
                if (Interlocked.Increment(ref entered) == 2) bothIn.TrySetResult();
                await release.Task.WaitAsync(cancellation);
                return isClip2
                    ? ProposalReply(model, clip2, "Reorder Clip 2 parts and speed it up", "speed", new JsonObject { ["rate"] = 1.2 },
                        new JsonObject
                        {
                            ["parts"] = new JsonArray(
                                new JsonObject { ["startWord"] = 32, ["endWord"] = 43 },
                                new JsonObject { ["startWord"] = 22, ["endWord"] = 31 })
                        })
                    : ProposalReply(model, clip3, "Warm up Clip 3", "look", new JsonObject { ["id"] = "softSkin", ["amount"] = 60 });
            }
            if (message.Contains("Shared part", StringComparison.Ordinal))
            {
                return ProposalReply(model, clip2, "Cut a word in a part shared with Clip 1", "parts",
                    new JsonArray(
                        new JsonObject { ["startWord"] = 8, ["endWord"] = 14 },
                        new JsonObject { ["startWord"] = 22, ["endWord"] = 31 }),
                    new JsonObject { ["cuts"] = new JsonArray(new JsonObject { ["startWord"] = 10, ["endWord"] = 10, ["kind"] = "other", ["reason"] = "Trim shared word" }) });
            }
            return ProposalReply(model, clip1, "Speed up Clip 1", "speed", new JsonObject { ["rate"] = 1.15 });
        });

        var editor = new EditorViewModel(FiveQuestions());
        Assert.True(editor.SetScope(clip1));
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        var previewRebuilds = 0;
        var paragraphRebuilds = 0;
        editor.Paragraphs.CollectionChanged += (_, args) =>
        {
            if (args.Action == System.Collections.Specialized.NotifyCollectionChangedAction.Reset) paragraphRebuilds++;
        };
        editor.Changed += (_, _) =>
        {
            if (editor.PreviewUpdateNeeded) previewRebuilds++;
            chat.UpdateProject();
        };
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));

        try
        {
            var stopwatch = System.Diagnostics.Stopwatch.StartNew();
            chat.SetAim(AgentAim.Clip(clip2));
            var sending = chat.SendAsync("Edit Clip 2", ct);
            await WaitUntilAsync(() => chat.WorkingRows.Count >= 1, ct);
            chat.SetAim(AgentAim.Clip(clip3));
            await chat.SendAsync("Edit Clip 3", ct);
            await bothIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            release.TrySetResult();
            await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct);
            stopwatch.Stop();

            Assert.True(stopwatch.Elapsed < TimeSpan.FromSeconds(5), $"Parallel turns took {stopwatch.Elapsed.TotalMilliseconds:F0} ms");
            Assert.Equal(0, previewRebuilds);
            Assert.Equal(0, paragraphRebuilds);
            Assert.Equal(1.2, editor.Project.ClipControls.First(item => item.ClipId == clip2).Speed);
            Assert.Equal(2, editor.Project.Edits.Clips.First(item => item.Id == clip2).Parts?.Count);
            Assert.Contains(editor.Project.ClipControls, item => item.ClipId == clip3);

            // A change to a part/word shared with the active clip MUST rebuild active transcript layout and preview.
            chat.SetAim(AgentAim.Clip(clip2));
            await chat.SendAsync("Shared part edit on Clip 2", ct);
            await chat.WaitUntilIdleAsync(ct);
            Assert.True(paragraphRebuilds > 0);
            Assert.True(previewRebuilds > 0);
            Assert.Contains("fq-11", editor.Project.Edits.CutWordIds);

            // Editing the active clip itself MUST still request a preview rebuild.
            var preClip1Preview = previewRebuilds;
            chat.SetAim(AgentAim.Clip(clip1));
            await chat.SendAsync("Edit Clip 1", ct);
            await chat.WaitUntilIdleAsync(ct);
            Assert.True(previewRebuilds > preClip1Preview);
            Assert.Equal(1.15, editor.Project.ClipControls.First(item => item.ClipId == clip1).Speed);

            // Verify WinUI page wiring gates UpdatePreviewAsync on ViewModel.PreviewUpdateNeeded.
            var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
            var editorPage = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.xaml.cs"));
            Assert.Contains("if (ViewModel.PreviewUpdateNeeded)", editorPage);
        }
        finally { release.TrySetResult(); }
    });

    /// <summary>r16 (decision 1): a card answers on its own question's scope. With no chip and Clip 2 the active tab, Clip 1's
    /// card sends to Clip 1 and leaves the composer without a chip.</summary>
    [Fact]
    public async Task WithNoChipAndClipTwoActiveClipOnesCardSendsToClipOne()
    {
        var ct = TestContext.Current.CancellationToken;
        var connector = new ScriptedConnector([
            JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}"""),
            JsonNode.Parse("""{"say":"Done.","calls":[],"done":true}"""),
        ]);
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        await chat.SendAsync("Tighten Clip 1", ct);
        var card = Assert.Single(chat.OpenQuestions);
        chat.SetAim(null);
        Assert.True(editor.SetScope("fq-clip-2"));
        await chat.AnswerQuestionAsync(card.Turn, "Crisp", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Empty(chat.OpenQuestions);
        Assert.Null(chat.Aim);
        Assert.Equal(AgentAim.Clip("fq-clip-1"), chat.Turns[^1].Turn.Request.Aim);
        Assert.Contains("You asked: \u201CPick a tone\u201D My answer: Crisp", connector.Requests[^1].Instruction, StringComparison.Ordinal);
    }

    /// <summary>r16 (decision 1): another clip's run leaves a question open and answerable. While Clip 2 runs, Clip 1's card
    /// has no reason and counts in the inbox, and its answer goes out at once on Clip 1 beside Clip 2's run.</summary>
    [Fact]
    public async Task ClipOnesQuestionStaysAnswerableWhileClipTwoRuns()
    {
        var ct = TestContext.Current.CancellationToken;
        var clip2In = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var asked = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("Tighten Clip 1", StringComparison.Ordinal) && Interlocked.Exchange(ref asked, 1) == 0)
                return new RawCompletion(null, JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}"""),
                    model, new StopKind.Complete(), null, null);
            if (message.Contains("Polish Clip 2", StringComparison.Ordinal))
            {
                clip2In.TrySetResult();
                await releaseClip2.Task.WaitAsync(token);
            }
            return Completion(model);
        });
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        Task? running = null;
        try
        {
            chat.SetAim(AgentAim.Clip("fq-clip-1"));
            await chat.SendAsync("Tighten Clip 1", ct);
            var card = Assert.Single(chat.OpenQuestions);
            chat.SetAim(AgentAim.Clip("fq-clip-2"));
            running = chat.SendAsync("Polish Clip 2", ct);
            await clip2In.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Null(chat.QuestionReason(card.Turn));
            Assert.Equal(1, chat.NeedsYouCount);
            // r17 (R8, P9 twin): Clip 2's running row is now the last turn, and Clip 1's question turn stays open in the
            // transcript with its card, rather than folding into its history line.
            chat.UpdateProject();
            var askedRow = Assert.Single(chat.Turns, row => AgentChatSession.TurnKey.Of(row.Turn) == card.Turn);
            Assert.NotSame(askedRow, chat.Turns[^1]);
            Assert.False(askedRow.Collapsed);
            Assert.NotNull(chat.QuestionCard(askedRow.Turn));
            await chat.AnswerQuestionAsync(card.Turn, "Crisp", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => connector.Requests.Count == 3, ct);
            Assert.Contains("My answer: Crisp", connector.Requests[^1].Instruction, StringComparison.Ordinal);
            releaseClip2.TrySetResult();
            await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Empty(chat.OpenQuestions);
            Assert.Contains(chat.Turns, row => row.Turn.Request.Text == "Crisp" && row.Turn.Request.Aim == AgentAim.Clip("fq-clip-1"));
        }
        finally
        {
            releaseClip2.TrySetResult();
            if (running is not null) await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
        }
    }

    [Fact]
    public async Task QuestionOnClipOneKeepsInboxNeedsYouAccurateWhileClipTwoRuns()
    {
        var ct = TestContext.Current.CancellationToken;
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2";
        var clip1Seen = 0;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, _) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("Tighten Clip 1", StringComparison.Ordinal) && Interlocked.Increment(ref clip1Seen) == 1)
            {
                return Task.FromResult(new RawCompletion(null, new JsonObject
                {
                    ["say"] = "Which tone?",
                    ["done"] = false,
                    ["calls"] = new JsonArray(),
                    ["question"] = new JsonObject
                    {
                        ["text"] = "Pick a tone",
                        ["answers"] = new JsonArray("Crisp", "Warm")
                    }
                }, model, new StopKind.Complete(), null, null));
            }
            return Task.FromResult(Completion(model));
        });

        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));

        var tempData = Path.Combine(Path.GetTempPath(), "vc-skill-" + Guid.NewGuid().ToString("N"));
        try
        {
            var library = SkillLibrary.Load(FixtureLoader.SharedRoot, tempData);
            var skill = Assert.IsType<ResolvedSkill>(library.Entries.First(entry => entry.Resolved is not null).Resolved);

            chat.SetAim(AgentAim.Clip(clip1));
            await chat.SendAsync("Tighten Clip 1", ct);
            Assert.Single(chat.OpenQuestions);
            Assert.Equal(1, chat.NeedsYouCount);

            // Clip 2 runs and completes in parallel; another clip's turn leaves Clip 1's question open and answerable (r16).
            chat.SetAim(AgentAim.Clip(clip2));
            await chat.SendAsync("Polish Clip 2", ct);
            await chat.WaitUntilIdleAsync(ct);
            Assert.Contains(chat.Turns, row => row.Turn.Request.Text == "Polish Clip 2" && row.Turn.State == AgentTurnState.Kept);
            Assert.Single(chat.OpenQuestions);
            Assert.Equal(1, chat.NeedsYouCount);

            // Answer Question 1 from its card: the chip on Clip 2 stays, and the answer goes to Clip 1.
            var card = Assert.Single(chat.OpenQuestions);
            await chat.AnswerQuestionAsync(card.Turn, "Crisp", ct);
            await chat.WaitUntilIdleAsync(ct);
            Assert.Empty(chat.OpenQuestions);
            Assert.Equal(0, chat.NeedsYouCount);
            Assert.Equal(AgentAim.Clip(clip2), chat.CurrentAim);
            Assert.Equal(AgentAim.Clip(clip1), chat.Turns[^1].Turn.Request.Aim);

            // Then the /skill on Clip 1 runs as its own turn (r16: a skill sent after the answer, never as one).
            chat.SetAim(AgentAim.Clip(clip1));
            await chat.SendAsync(new AgentRequest($"/{skill.Name}", [], chat.CurrentAim, Skill: skill), ct: ct);
            await chat.WaitUntilIdleAsync(ct);
            Assert.Empty(chat.QueuedBubbles);
            Assert.Equal(skill, chat.Turns[^1].Turn.Request.Skill);
        }
        finally { if (Directory.Exists(tempData)) Directory.Delete(tempData, recursive: true); }
    }

    [Fact]
    public async Task SwitchingToClipOneWhileClipTwoSavesInstallsClipOnesFirstBuild()
    {
        var ct = TestContext.Current.CancellationToken;
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2";
        var clip2Entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var clip2Reply = new JsonObject
        {
            ["say"] = "Sped up Clip 2.",
            ["done"] = true,
            ["calls"] = new JsonArray
            {
                new JsonObject
                {
                    ["tool"] = "propose_timeline",
                    ["args"] = new JsonObject
                    {
                        ["clipId"] = clip2,
                        ["reason"] = "Speed up Clip 2",
                        ["speed"] = new JsonObject { ["rate"] = 1.2 },
                    },
                },
            },
        };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, token) =>
        {
            clip2Entered.TrySetResult();
            await releaseClip2.Task.WaitAsync(token);
            return new RawCompletion(null, clip2Reply, model, new StopKind.Complete(), null, null);
        });

        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));

        try
        {
            Assert.True(editor.SetScope(clip2));
            string? installedClipId = clip2;

            chat.SetAim(AgentAim.Clip(clip2));
            var clip2Turn = chat.SendAsync("Speed up Clip 2", ct);
            await clip2Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);

            // Switch to Clip 1 and hold its snapshot preparation while Clip 2 commits its save.
            Assert.True(editor.SetScope(clip1));
            var firstBuildStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseFirstBuild = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var buildCount = 0;
            var installTask = editor.RunPreviewInstallLoopAsync(
                () => false,
                async captured =>
                {
                    var n = Interlocked.Increment(ref buildCount);
                    if (n == 1)
                    {
                        firstBuildStarted.TrySetResult();
                        await releaseFirstBuild.Task.WaitAsync(ct);
                    }
                    return captured.Edits.ActiveClipId;
                },
                (_, activeClipId) =>
                {
                    installedClipId = activeClipId;
                    return Task.CompletedTask;
                });

            await firstBuildStarted.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            releaseClip2.TrySetResult();
            await clip2Turn.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct);
            Assert.False(editor.PreviewUpdateNeeded);
            Assert.Contains(editor.Project.ClipControls, item => item.ClipId == clip2);

            releaseFirstBuild.TrySetResult();
            Assert.Equal(EditorViewModel.PreviewInstall.Installed, await installTask.WaitAsync(TimeSpan.FromSeconds(5), ct));
            // Clip 2's save changed none of Clip 1's render inputs, so the first build installs.
            Assert.Equal(1, buildCount);
            Assert.Equal(clip1, installedClipId);

            // Verify EditorPage.xaml.cs routes preview installs through RunPreviewInstallLoopAsync.
            var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
            var editorPage = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.xaml.cs"));
            Assert.Contains("RunPreviewInstallLoopAsync", editorPage);
        }
        finally { releaseClip2.TrySetResult(); }
    }

    [Fact]
    public void ShowCutsSeekingStaysValidAcrossUnrelatedOtherClipSave()
    {
        var baseProject = FiveQuestions();
        var clip1 = baseProject.Edits.Clips.First(item => item.Id == "fq-clip-1");
        var storyClip1 = clip1 with
        {
            Parts = [new ClipPart("part-a", "fq-1", "fq-10"), new ClipPart("part-b", "fq-12", "fq-22")],
            Kind = StoryClipKind.Story,
        };
        var withStory = baseProject with
        {
            Edits = baseProject.Edits with
            {
                Clips = baseProject.Edits.Clips.Select(item => item.Id == storyClip1.Id ? storyClip1 : item).ToArray(),
                ActiveClipId = storyClip1.Id,
            },
        };
        var editor = new EditorViewModel(withStory);
        Assert.True(editor.IsStoryClip);
        var loadedProject = editor.Project;
        var source = loadedProject.Media.Source;
        var sampleRate = source.Audio?.SampleRate is > 0 ? source.Audio.SampleRate : 48000;
        var plan = EditingEngine.BuildPlan(editor.State!, source.DurationSeconds, sampleRate);
        var timeline = RenderCallerInputs.Timeline(loadedProject, storyClip1.Id);
        var story = new TimelineStory(editor, plan, timeline);
        var bandStart = story.Bands(false).Last().Range.Start;
        var seek = story.Seek(bandStart, false);
        editor.BeginTimelineSeek(seek);

        // Commit an unrelated chat save on Clip 2 (no preview rebuild, new Project reference).
        var clip2Edited = loadedProject with
        {
            Edits = loadedProject.Edits with { CutWordIds = [.. loadedProject.Edits.CutWordIds, "fq-25"] },
        };
        Assert.NotNull(editor.SaveChatProposal(clip2Edited));
        Assert.False(editor.PreviewUpdateNeeded);
        Assert.False(ReferenceEquals(loadedProject, editor.Project));

        // Both an in-flight seek and a fresh Show Cuts seek against the still-valid snapshot must resolve.
        Assert.NotNull(editor.ResolveShowCutsSeek(seek, story, loadedProject));
        var freshSeek = story.Seek(bandStart, false);
        editor.BeginTimelineSeek(freshSeek);
        Assert.NotNull(editor.ResolveShowCutsSeek(freshSeek, story, loadedProject));

        // An actual edit to the active story clip invalidates the stale snapshot.
        var clip1Edited = editor.Project with
        {
            Edits = editor.Project.Edits with { CutWordIds = [.. editor.Project.Edits.CutWordIds, "fq-15"] },
        };
        Assert.NotNull(editor.SaveChatProposal(clip1Edited));
        Assert.True(editor.PreviewUpdateNeeded);
        Assert.Null(editor.ResolveShowCutsSeek(freshSeek, story, loadedProject));

        // Verify EditorPage.xaml.cs compares active clip inputs rather than project reference equality.
        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var editorPage = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.xaml.cs"));
        Assert.DoesNotContain("!ReferenceEquals(previewProject, ViewModel.Project)", editorPage);
        Assert.Contains("ResolveShowCutsSeek(seek, story, previewProject)", editorPage);
    }

    // Five Questions with the later clip stored first, so storage order is the reverse of tab order (Clip 1 = earlyId).
    private static Project ReversedClipsProject(string lateId, string earlyId)
    {
        var baseProject = FiveQuestions();
        return baseProject with
        {
            Edits = baseProject.Edits with
            {
                Clips =
                [
                    baseProject.Edits.Clips.First(c => c.Id == "fq-clip-2") with { Id = lateId, Title = null },
                    baseProject.Edits.Clips.First(c => c.Id == "fq-clip-1") with { Id = earlyId, Title = null },
                ],
                ActiveClipId = earlyId,
            },
        };
    }

    // Working, queued and question rows read in clip tab order even when Clip 2 started, queued and asked first. Only the
    // presentation is sorted: the scheduler keeps its own order.
    [Fact]
    public Task WorkingQueuedAndQuestionRowsAreListedInClipTabOrder() => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        const string lateId = "late-clip", earlyId = "early-clip";
        var lateRunning = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var earlyRunning = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var qReply = new JsonObject
        {
            ["say"] = "Which tone?",
            ["done"] = false,
            ["calls"] = new JsonArray(),
            ["question"] = new JsonObject { ["text"] = "Pick a tone", ["answers"] = new JsonArray("Crisp", "Warm") },
        };
        var okReply = new JsonObject { ["say"] = "Done.", ["done"] = true, ["calls"] = new JsonArray() };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("Ask", StringComparison.Ordinal))
                return new RawCompletion(null, qReply.DeepClone(), model, new StopKind.Complete(), null, null);
            if (message.Contains("Work late", StringComparison.Ordinal)) { lateRunning.TrySetResult(); await release.Task.WaitAsync(token); }
            if (message.Contains("Work early", StringComparison.Ordinal)) { earlyRunning.TrySetResult(); await release.Task.WaitAsync(token); }
            return new RawCompletion(null, okReply.DeepClone(), model, new StopKind.Complete(), null, null);
        });
        var editor = new EditorViewModel(ReversedClipsProject(lateId, earlyId));
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        try
        {
            chat.SetAim(AgentAim.Clip(lateId));
            var late = chat.SendAsync("Work late clip", ct);
            await lateRunning.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.SetAim(AgentAim.Clip(earlyId));
            var early = chat.SendAsync("Work early clip", ct);
            await earlyRunning.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => chat.WorkingRows.Count == 2, ct);
            Assert.Equal(["Clip 1", "Clip 2"], chat.WorkingRows.Select(row => row.ScopeLabel));

            chat.SetAim(AgentAim.Clip(lateId));
            await chat.SendAsync("Follow up late clip", ct);
            chat.SetAim(AgentAim.Clip(earlyId));
            await chat.SendAsync("Follow up early clip", ct);
            Assert.Equal(2, chat.QueuedBubbles.Count);
            Assert.Equal(["Clip 1", "Clip 2"], chat.QueuedBubbles.Select(item => item.ScopeLabel));
            Assert.Equal(["Follow up late clip", "Follow up early clip"], chat.Activity.QueuedTurns.Select(item => item.Request.Text));

            release.TrySetResult();
            await late.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await early.WaitAsync(TimeSpan.FromSeconds(5), ct);
            // The idle wait can return between a promoted follow-up leaving its check and joining the running work (#145),
            // so wait until both follow-ups have run before asking.
            await WaitUntilAsync(() => chat.WorkingRows.Count == 0 && chat.QueuedBubbles.Count == 0
                && chat.Turns.Count(row => row.Turn.Request.Text.StartsWith("Follow up", StringComparison.Ordinal)
                    && row.Turn.State is not (AgentTurnState.Queued or AgentTurnState.Running)) == 2, ct);
            await chat.WaitUntilIdleAsync(ct);

            chat.SetAim(AgentAim.Clip(lateId));
            await chat.SendAsync("Ask late clip", ct);
            chat.SetAim(AgentAim.Clip(earlyId));
            await chat.SendAsync("Ask early clip", ct);
            await WaitUntilAsync(() => chat.OpenQuestions.Count == 2, ct);
            Assert.Equal(["Clip 1", "Clip 2"], chat.OpenQuestions.Select(paused => chat.ScopeLabel(paused.Scope)));
        }
        finally { release.TrySetResult(); }
    });

    [Fact]
    public Task WorkingQueuedAndQuestionRowsUseClipTabOrderRatherThanStorageOrder() => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        const string lateId = "late-clip", earlyId = "early-clip";
        var lateRunning = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseLate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var qReply = new JsonObject
        {
            ["say"] = "Which tone?",
            ["done"] = false,
            ["calls"] = new JsonArray(),
            ["question"] = new JsonObject
            {
                ["text"] = "Pick a tone",
                ["answers"] = new JsonArray("Crisp", "Warm"),
            },
        };
        var okReply = new JsonObject { ["say"] = "Done.", ["done"] = true, ["calls"] = new JsonArray() };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("Ask early", StringComparison.Ordinal))
                return new RawCompletion(null, qReply, model, new StopKind.Complete(), null, null);
            if (message.Contains("Work late", StringComparison.Ordinal))
            {
                lateRunning.TrySetResult();
                await releaseLate.Task.WaitAsync(token);
                return new RawCompletion(null, okReply, model, new StopKind.Complete(), null, null);
            }
            return new RawCompletion(null, okReply, model, new StopKind.Complete(), null, null);
        });

        var project = ReversedClipsProject(lateId, earlyId);
        var editor = new EditorViewModel(project);
        Assert.Equal(1, editor.Clips.First(row => row.Id == earlyId).Number);
        Assert.Equal(2, editor.Clips.First(row => row.Id == lateId).Number);

        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));

        var tempData = Path.Combine(Path.GetTempPath(), "vc-a7-" + Guid.NewGuid().ToString("N"));
        try
        {
            chat.SetAim(AgentAim.Clip(earlyId));
            await chat.SendAsync("Ask early clip", ct);
            var question = Assert.Single(chat.OpenQuestions);
            Assert.Equal("Clip 1", chat.ScopeLabel(question.Scope));

            chat.SetAim(AgentAim.Clip(lateId));
            var running = chat.SendAsync("Work late clip", ct);
            await lateRunning.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            var lateRow = Assert.Single(chat.WorkingRows);
            Assert.Equal("Clip 2", lateRow.ScopeLabel);

            // Queue a follow-up and a skill on the later clip: both Queued rows are Clip 2. r16: a skill queues only behind a
            // running same-clip turn (#114), so the earlier clip's label is the question's.
            await chat.SendAsync("Follow up late clip", ct);
            var lateQueued = Assert.Single(chat.QueuedBubbles, item => item.Text == "Follow up late clip");
            Assert.Equal("Clip 2", lateQueued.ScopeLabel);
            Assert.Equal("Queued · Clip 2", lateQueued.WorkingRowLabel);

            var library = SkillLibrary.Load(FixtureLoader.SharedRoot, tempData);
            var skill = Assert.IsType<ResolvedSkill>(library.Entries.First(entry => entry.Resolved is not null).Resolved);
            await chat.SendAsync(new AgentRequest($"/{skill.Name}", [], chat.CurrentAim, Skill: skill), ct: ct);
            var lateSkill = Assert.Single(chat.QueuedBubbles, item => item.SkillName == skill.Name);
            Assert.Equal("Clip 2", lateSkill.ScopeLabel);
            Assert.Equal("Queued · Clip 2", lateSkill.WorkingRowLabel);
            Assert.Equal(["Clip 1"], chat.OpenQuestions.Select(open => chat.ScopeLabel(open.Scope)));

            releaseLate.TrySetResult();
            await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.Stop();
        }
        finally
        {
            releaseLate.TrySetResult();
            if (Directory.Exists(tempData)) Directory.Delete(tempData, recursive: true);
        }
    });

    /// <summary>Questions with the same words on two clips each keep their own card, clip label and announcement (#112;
    /// r16, decision 1: one open question per scope). r17 (TESTS3): both answer, in either order: each answer goes to its
    /// own clip with its own "You asked:", and then nothing is open.</summary>
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task DuplicateQuestionsOnDifferentClipsAlwaysShowAndSpeakClipLabel(bool reverse)
    {
        var ct = TestContext.Current.CancellationToken;
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2";
        var sameQuestionReply = new JsonObject
        {
            ["say"] = "Pick a tone.",
            ["done"] = false,
            ["calls"] = new JsonArray(),
            ["question"] = new JsonObject
            {
                ["text"] = "Pick a tone",
                ["answers"] = new JsonArray("Crisp", "Warm"),
            },
        };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, _) =>
            Task.FromResult(CurrentPromptMessage(request.Instruction).Contains("You asked:", StringComparison.Ordinal)
                ? Completion(model)
                : new RawCompletion(null, sameQuestionReply.DeepClone(), model, new StopKind.Complete(), null, null)));

        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        var said = new List<AgentChatAnnouncement>();
        chat.Announced += (_, announcement) => said.Add(announcement);

        chat.SetAim(AgentAim.Clip(clip1));
        await chat.SendAsync("Ask Clip 1", ct);
        chat.SetAim(AgentAim.Clip(clip2));
        await chat.SendAsync("Ask Clip 2", ct);

        Assert.Equal(2, chat.OpenQuestions.Count);
        var q1Scope = chat.ScopeLabel(chat.OpenQuestions[0].Scope);
        var q2Scope = chat.ScopeLabel(chat.OpenQuestions[1].Scope);
        Assert.Equal("Clip 1", q1Scope);
        Assert.Equal("Clip 2", q2Scope);
        // r16 (decision 1): one open question per clip; both cards can answer, each counts in the inbox and is said once,
        // even with the same words.
        Assert.Equal(2, chat.AnswerableQuestions.Count);
        Assert.Equal(2, chat.NeedsYouCount);
        // r17 (R11): each names its clip, on the questions' own queued activity, so neither replaces the other.
        string[] asked = ["Claude asks about Clip 1: Pick a tone", "Claude asks about Clip 2: Pick a tone"];
        Assert.Equal(asked, said.Where(announcement => announcement.Text.Contains(" asks", StringComparison.Ordinal)).Select(announcement => announcement.Text));
        Assert.All(said.Where(announcement => announcement.Text.Contains(" asks", StringComparison.Ordinal)), announcement =>
        {
            Assert.Equal(AgentChatViewModel.QuestionActivity, announcement.Activity);
            Assert.True(announcement.Queue);
        });
        chat.Refresh();
        chat.UpdateProject();
        Assert.Equal(asked, said.Where(announcement => announcement.Text.Contains(" asks", StringComparison.Ordinal)).Select(announcement => announcement.Text));

        // Both Chat (inbox: false) and Changes (inbox: true) always display and speak the clip label.
        var chatQ1 = AgentChatViewModel.PresentQuestion(chat.OpenQuestions[0].Question, inbox: false, q1Scope);
        var chatQ2 = AgentChatViewModel.PresentQuestion(chat.OpenQuestions[1].Question, inbox: false, q2Scope);
        Assert.Equal("Clip 1 · Pick a tone", chatQ1.HeaderText);
        Assert.Equal("Clip 2 · Pick a tone", chatQ2.HeaderText);
        Assert.Equal("Clip 1, Pick a tone", chatQ1.SpokenHeader);
        Assert.Equal("Clip 2, Pick a tone", chatQ2.SpokenHeader);
        Assert.Equal("Clip 1, A, Crisp", chatQ1.Answers[0].SpokenName);
        Assert.Equal("Clip 2, A, Crisp", chatQ2.Answers[0].SpokenName);

        var inboxQ1 = AgentChatViewModel.PresentQuestion(chat.OpenQuestions[0].Question, inbox: true, q1Scope);
        Assert.Equal("Clip 1 · Pick a tone · Needs your answer", inboxQ1.HeaderText);
        Assert.Equal("Clip 1, Pick a tone, Needs your answer", inboxQ1.SpokenHeader);

        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var inboxView = File.ReadAllText(Path.Combine(winui, "Controls", "AgentChatView.Inbox.cs"));
        Assert.DoesNotContain("inbox ? $\"{scope} · {question.Text} · Needs your answer\" : question.Text", inboxView);
        Assert.Contains("AgentChatViewModel.PresentQuestion", inboxView);
        Assert.Contains("AutomationProperties.SetName(heading, presented.SpokenHeader)", inboxView);
        Assert.Contains("accessibleName: option.SpokenName", inboxView);

        var cards = chat.OpenQuestions.ToArray();
        var order = reverse ? new[] { (Card: cards[1], Answer: "Warm"), (Card: cards[0], Answer: "Crisp") }
            : [(Card: cards[0], Answer: "Crisp"), (Card: cards[1], Answer: "Warm")];
        foreach (var (card, answer) in order)
        {
            await chat.AnswerQuestionAsync(card.Turn, answer, ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Contains($"You asked: \u201CPick a tone\u201D My answer: {answer}", connector.Requests[^1].Instruction, StringComparison.Ordinal);
            var row = editor.Project.AgentThread!.Turns.Last(turn => turn.Request.Text == answer);
            Assert.Equal(AgentAim.Clip(card.Scope.TargetClipId!), row.Request.Aim);
        }
        Assert.Empty(chat.OpenQuestions);
    }

    [Fact]
    // Both requests finish together after Stop all, so the test runs on one thread, as the app's UI thread does (r26b G4).
    public Task ComposerStopReadsStopAllAndAnnouncesWhenMultipleRequestsRun() => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2";
        var clip1In = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var clip2In = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseAll = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var okReply = new JsonObject { ["say"] = "Done.", ["done"] = true, ["calls"] = new JsonArray() };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("Clip 1", StringComparison.Ordinal)) clip1In.TrySetResult();
            if (message.Contains("Clip 2", StringComparison.Ordinal)) clip2In.TrySetResult();
            await releaseAll.Task.WaitAsync(token);
            return new RawCompletion(null, okReply, model, new StopKind.Complete(), null, null);
        });

        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        var announcements = new List<string>();
        chat.Announced += (_, item) => announcements.Add(item.Text);
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));

        try
        {
            // 1 running request -> plain "Stop".
            chat.SetAim(AgentAim.Clip(clip1));
            var first = chat.SendAsync("Polish Clip 1", ct);
            await clip1In.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => chat.WorkingRows.Count == 1, ct);
            Assert.Equal("Stop", chat.ComposerStopLabel);
            Assert.Equal("Stop at the next safe point", chat.ComposerStopHelp);

            // 2 running requests -> "Stop all (2)".
            chat.SetAim(AgentAim.Clip(clip2));
            await chat.SendAsync("Polish Clip 2", ct);
            await clip2In.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => chat.WorkingRows.Count == 2, ct);
            Assert.Equal("Stop all (2)", chat.ComposerStopLabel);
            Assert.Equal("Stop all 2 running requests at the next safe point", chat.ComposerStopHelp);

            // Escape on empty draft maps to Stop, and StopFromComposer stops all & announces it.
            Assert.Equal(AgentChatKey.Stop, AgentChatViewModel.ComposerKey("Escape", false, false, false, empty: true, running: true));
            chat.StopFromComposer();
            Assert.Contains("Stopping all 2 requests.", announcements);
            Assert.All(chat.WorkingRows, row => Assert.True(row.Stopping));
            releaseAll.TrySetResult();
            await first.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct);
            Assert.Empty(chat.WorkingRows);
            Assert.Equal(2, chat.Turns.Count(row => row.Turn.State == AgentTurnState.Stopped));
            Assert.Equal("Stop", chat.ComposerStopLabel);

            var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
            var composerView = File.ReadAllText(Path.Combine(winui, "Controls", "AgentChatView.Composer.cs"));
            Assert.Contains("model.StopFromComposer()", composerView);
            Assert.Contains("model.ComposerStopLabel", composerView);
            Assert.Contains("model.ComposerStopHelp", composerView);
        }
        finally { releaseAll.TrySetResult(); }
    });

    // Stop all cancels a request still checking its connector as well as running ones, so the label, its help and the
    // announcement count it too.
    [Fact]
    public Task ComposerStopCountsARequestStillInPreflight() => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2";
        var clip1In = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var probing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseProbe = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseAll = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var okReply = new JsonObject { ["say"] = "Done.", ["done"] = true, ["calls"] = new JsonArray() };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            clip1In.TrySetResult();
            await releaseAll.Task.WaitAsync(token);
            return new RawCompletion(null, okReply, model, new StopKind.Complete(), null, null);
        })
        {
            StatusProbe = async (_, token) =>
            {
                if (clip1In.Task.IsCompleted)
                {
                    probing.TrySetResult();
                    await releaseProbe.Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };

        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        var announcements = new List<string>();
        chat.Announced += (_, item) => announcements.Add(item.Text);
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));

        try
        {
            chat.SetAim(AgentAim.Clip(clip1));
            var first = chat.SendAsync("Polish Clip 1", ct);
            await clip1In.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => chat.WorkingRows.Count == 1, ct);

            // Clip 2 is still checking its connector: no Working row yet, but Stop all cancels it too.
            chat.SetAim(AgentAim.Clip(clip2));
            var second = chat.SendAsync("Polish Clip 2", ct);
            await probing.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => chat.ComposerStopLabel == "Stop all (2)", ct);
            Assert.Single(chat.WorkingRows);
            Assert.Equal("Stop all 2 running requests at the next safe point", chat.ComposerStopHelp);

            chat.StopFromComposer();
            Assert.Contains("Stopping all 2 requests.", announcements);
            releaseProbe.TrySetResult();
            releaseAll.TrySetResult();
            await first.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await second.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct);
            Assert.Equal("Stop", chat.ComposerStopLabel);
            Assert.Single(connector.Requests);
        }
        finally { releaseProbe.TrySetResult(); releaseAll.TrySetResult(); }
    });

    // #135: one activity list. Two clips run, a same-clip request waits once, and Clip 1 stays while Clip 2 runs.
    [Fact]
    public Task OneActivityListOwnsEachRequestOnce() => OnUiThread(async () =>
    {
        var ct = TestContext.Current.CancellationToken;
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2";
        var entered = 0;
        var bothIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseClip2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("First on Clip 1", StringComparison.Ordinal))
            {
                if (Interlocked.Increment(ref entered) == 2) bothIn.TrySetResult();
                await releaseClip1.Task.WaitAsync(token);
            }
            else if (message.Contains("Work on Clip 2", StringComparison.Ordinal))
            {
                if (Interlocked.Increment(ref entered) == 2) bothIn.TrySetResult();
                await releaseClip2.Task.WaitAsync(token);
            }
            return Completion(model);
        });
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var thread = File.ReadAllText(Path.Combine(winui, "Controls", "AgentChatView.xaml.cs"));
        Assert.DoesNotContain("foreach (var queued in model.QueuedBubbles) next.Add(queued);", thread);
        Assert.Contains("model.ActivityList", thread);
        Assert.Contains("timerTickOnly", thread);
        var inbox = File.ReadAllText(Path.Combine(winui, "Controls", "AgentChatView.Inbox.cs"));
        Assert.Contains("model.ActivityList", inbox);

        try
        {
            chat.SetAim(AgentAim.Clip(clip1));
            var first = chat.SendAsync("First on Clip 1", ct);
            await WaitUntilAsync(() => chat.WorkingRows.Count >= 1, ct);
            chat.SetAim(AgentAim.Clip(clip2));
            await chat.SendAsync("Work on Clip 2", ct);
            await bothIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            chat.SetAim(AgentAim.Clip(clip1));
            await chat.SendAsync("Again on Clip 1", ct);

            Assert.Equal(["Clip 1", "Clip 2"], chat.ActivityList.Where(item => item.Kind == "running").Select(item => item.ScopeLabel));
            Assert.Equal(["Again on Clip 1"], chat.ActivityList.Where(item => item.Kind == "waiting").Select(item => item.Text));
            Assert.Equal(chat.ActivityList.Count, chat.ActivityList.Select(item => item.Id).Distinct().Count());
            Assert.Equal(chat.WorkingRows.Count + chat.QueuedBubbles.Count, chat.ActivityList.Count(item => item.Id != "run-on"));
            var shown = chat.ActivityList;
            chat.ShowChanges = true;
            Assert.Equal(shown, chat.ActivityList);
            chat.ShowChanges = false;
            Assert.Equal(ComposerStopKind.All, chat.ComposerStop);

            var queued = Assert.Single(chat.QueuedBubbles);
            Assert.True(chat.RemoveQueued(queued.Id));
            Assert.Empty(chat.QueuedBubbles);
            Assert.Equal(["Clip 1", "Clip 2"], chat.WorkingRows.Select(row => row.ScopeLabel).Order());
            Assert.Contains(chat.WorkingRows, row => row.Id == chat.ActivityFocusId);

            releaseClip1.TrySetResult();
            releaseClip2.TrySetResult();
            await first.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct);
        }
        finally { releaseClip1.TrySetResult(); releaseClip2.TrySetResult(); }
    });

    // #135: Stop and hold is the named command when one run has waiting work. A check with no running row still shows Stop.
    [Fact]
    public async Task StopAndHoldNamesTheQueueHoldAndPreflightKeepsStop()
    {
        var ct = TestContext.Current.CancellationToken;
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            if (CurrentPromptMessage(request.Instruction).Contains("Run Clip 1", StringComparison.Ordinal)) started.TrySetResult();
            await release.Task.WaitAsync(token);
            return Completion(model);
        });
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        var announcements = new List<string>();
        chat.Announced += (_, item) => announcements.Add(item.Text);
        chat.CurrentBinding = () => (new AgentChatBinding(ConnectorId.ClaudeCode, "fixture"), "Claude Code");
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        try
        {
            chat.SetAim(AgentAim.Clip("fq-clip-1"));
            chat.Draft = "Keep this";
            var running = chat.SendAsync("Run Clip 1", ct);
            await started.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => chat.WorkingRows.Count == 1, ct);
            await chat.SendAsync("Queued on Clip 1", ct);
            Assert.Equal(ComposerStopKind.Hold, chat.ComposerStop);
            Assert.Equal("Stop and hold", chat.ComposerStopLabel);
            Assert.Equal("Stop this request and hold queued work. Escape.", chat.ComposerStopHelp);
            Assert.Equal(AgentChatKey.StopAndHold, AgentChatViewModel.ComposerKey("Escape", false, false, false, empty: true, running: true, holdQueue: true));
            Assert.Equal(AgentChatKey.None, AgentChatViewModel.ComposerKey("Escape", false, false, false, empty: false, running: true, holdQueue: true));
            chat.StopFromComposer();
            Assert.Contains("Stopping this request and holding queued work.", announcements);
            release.TrySetResult();
            await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct);
            Assert.Equal(["Queued on Clip 1"], chat.QueuedBubbles.Select(item => item.Text));
            Assert.StartsWith("Run on", chat.QueueRunOn?.Action);
            Assert.Equal("Keep this", chat.Draft);
            Assert.Single(connector.Requests);
        }
        finally { release.TrySetResult(); }

        var probing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseProbe = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var checkedConnector = new ScriptedConnector(ConnectorId.ClaudeCode, (_, model, _) => Task.FromResult(Completion(model)))
        {
            StatusProbe = async (_, token) =>
            {
                probing.TrySetResult();
                await releaseProbe.Task.WaitAsync(token);
                return new ConnectorStatus.Ready();
            },
        };
        var checking = new EditorViewModel(FiveQuestions());
        var preflight = new AgentChatViewModel(() => checking.Project, checking.ReplaceChatProject,
            saveProposal: checking.SaveChatProposal) { WorkspaceEditor = checking };
        checking.Changed += (_, _) => preflight.UpdateProject();
        preflight.AttachSession(new(checking.Project, FixtureLoader.SharedRoot, checkedConnector, "fixture"));
        try
        {
            preflight.SetAim(AgentAim.Clip("fq-clip-1"));
            var sending = preflight.SendAsync("Check Clip 1", ct);
            await probing.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.Empty(preflight.WorkingRows);
            Assert.Equal(ComposerStopKind.Preflight, preflight.ComposerStop);
            Assert.Equal("Stop", preflight.ComposerStopLabel);
            preflight.StopFromComposer();
            releaseProbe.TrySetResult();
            await sending.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await preflight.WaitUntilIdleAsync(ct);
            Assert.Empty(preflight.WorkingRows);
            Assert.Empty(checkedConnector.Requests);
        }
        finally { releaseProbe.TrySetResult(); }
    }

    // #135: promotion keeps the draft. Reopening waits behind Run on, a relink holds ×, and a stale Run on is refused.
    [Fact]
    public async Task PromotionKeepsTheComposerAndReopenHoldsTheQueue()
    {
        var ct = TestContext.Current.CancellationToken;
        var firstIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var secondIn = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseSecond = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (request, model, token) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("Run Clip 1", StringComparison.Ordinal))
            {
                firstIn.TrySetResult();
                await releaseFirst.Task.WaitAsync(token);
            }
            else if (message.Contains("Queued on Clip 1", StringComparison.Ordinal))
            {
                secondIn.TrySetResult();
                await releaseSecond.Task.WaitAsync(token);
            }
            return Completion(model);
        });
        var editor = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        try
        {
            chat.SetAim(AgentAim.Clip("fq-clip-1"));
            chat.Draft = "Keep this";
            var running = chat.SendAsync("Run Clip 1", ct);
            await firstIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => chat.WorkingRows.Count == 1, ct);
            await chat.SendAsync("Queued on Clip 1", ct);
            releaseFirst.TrySetResult();
            await secondIn.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await WaitUntilAsync(() => chat.QueuedBubbles.Count == 0 && chat.WorkingRows.Count == 1, ct);
            Assert.Equal("Keep this", chat.Draft);
            Assert.Equal(chat.ActivityList.Count, chat.ActivityList.Select(item => item.Id).Distinct().Count());
            Assert.DoesNotContain(chat.ActivityList, item => item.Kind == "waiting");
            releaseSecond.TrySetResult();
            await running.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct);
        }
        finally { releaseFirst.TrySetResult(); releaseSecond.TrySetResult(); }

        var rows = new[] { "Hold this", "And this" }.Select((text, index) => new AgentTurn($"t{index + 1}", AgentTurnKind.Agent,
            DateTimeOffset.UnixEpoch.AddSeconds(index), new(text, []), "claude-code", "fixture", "", [], AgentTurnState.Queued, [], [], []));
        var held = new EditorViewModel(FiveQuestions() with { AgentThread = new("held", AgentMode.Propose, [.. rows]) });
        var queue = new AgentChatViewModel(() => held.Project, held.ReplaceChatProject) { WorkspaceEditor = held };
        held.Changed += (_, _) => queue.UpdateProject();
        var heldConnector = new ScriptedConnector(Array.Empty<JsonNode?>(), ConnectorId.ClaudeCode);
        queue.CurrentBinding = () => (new AgentChatBinding(ConnectorId.ClaudeCode, "fixture"), "Claude Code");
        queue.AttachSession(new(held.Project, FixtureLoader.SharedRoot, heldConnector, "fixture"));
        Assert.StartsWith("Run on", queue.QueueRunOn?.Action);
        Assert.Equal(["Hold this", "And this"], queue.ActivityList.Where(item => item.Kind == "waiting").Select(item => item.Text));
        Assert.Empty(heldConnector.Requests);
        var shown = queue.ActivityList;
        queue.ShowChanges = true;
        Assert.Equal(shown, queue.ActivityList);
        queue.IsRelinking = () => true;
        var firstId = queue.QueuedBubbles[0].Id;
        Assert.Equal(AgentChatViewModel.RelinkingQueueReason, queue.RemoveQueuedReason(firstId));
        Assert.False(queue.RemoveQueued(firstId));
        Assert.Equal(["Hold this", "And this"], queue.QueuedBubbles.Select(item => item.Text));
        queue.IsRelinking = () => false;
        await queue.ResumeQueuedAsync("stale-binding", ct);
        Assert.Equal(AgentChatSession.AgentChangedReason, queue.Notice?.Text);
        Assert.True(queue.NeedsResumeQueued);
        Assert.Empty(heldConnector.Requests);
        Assert.True(queue.RemoveQueued(firstId));
        Assert.Equal(queue.QueuedBubbles[0].Id, queue.ActivityFocusId);
    }

    // Adding an earlier clip renumbers a running request's clip. Its Stop button keeps the visible text "Stop", but its
    // UI Automation name must follow the new label so Narrator names the right clip.
    [Fact]
    public void RenumberedClipRenamesItsStopButtonEvenWhenTheVisibleTextStays()
    {
        Assert.Equal((false, true), ChatChipStrip.ButtonLabelChanges("Stop", "Stop Clip 1", "Stop", "Stop Clip 2"));
        Assert.Equal((true, false), ChatChipStrip.ButtonLabelChanges("Stop", "Stop Clip 2", "Stopping…", "Stop Clip 2"));
        Assert.Equal((false, false), ChatChipStrip.ButtonLabelChanges("Stop", "Stop Clip 2", "Stop", "Stop Clip 2"));
        Assert.Equal((true, true), ChatChipStrip.ButtonLabelChanges(null, null, "Stop", "Stop Clip 1"));

        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var composer = File.ReadAllText(Path.Combine(winui, "Controls", "AgentChatView.Composer.cs"));
        var inbox = File.ReadAllText(Path.Combine(winui, "Controls", "AgentChatView.Inbox.cs"));
        Assert.Contains("ChatChipStrip.ButtonLabelChanges(", composer);
        Assert.Contains("SetButtonText(stop, stopText, $\"Stop {turn.ScopeLabel}\")", inbox);
    }

    private sealed class FakeWorkingControl(string key)
    {
        public string Key { get; } = key;
        public string Text { get; set; } = "";
        public object ButtonInstance { get; } = new();
        public bool Stopping { get; set; }
    }

    [Fact]
    public void WorkingTimerUpdatesInPlaceWithoutRecreatingStopOrRemoveButtons()
    {
        var controls = new List<FakeWorkingControl>();
        var created = 0;

        void Reconcile(IReadOnlyList<(string Key, string Text, bool Stopping)> items) =>
            ChatChipStrip.ReconcileByKey(
                controls,
                items,
                row => row.Key,
                item => item.Key,
                item => { created++; return new FakeWorkingControl(item.Key); },
                (row, item) => { row.Text = item.Text; row.Stopping = item.Stopping; });

        Reconcile([("turn:t1", "Reading Clip 1", false), ("queued:q1", "Queued · Clip 1", false)]);
        Assert.Equal(2, created);
        var stopButton = controls[0].ButtonInstance;
        var removeButton = controls[1].ButtonInstance;

        // Live step update & Stopping transition preserve the exact Stop and × control/button instances.
        Reconcile([("turn:t1", "Proposing Clip 1", true), ("queued:q1", "Queued · Clip 1", false)]);
        Assert.Equal(2, created);
        Assert.Same(stopButton, controls[0].ButtonInstance);
        Assert.Same(removeButton, controls[1].ButtonInstance);
        Assert.Equal("Proposing Clip 1", controls[0].Text);
        Assert.True(controls[0].Stopping);
        Assert.Equal("Queued · Clip 1", controls[1].Text);

        // Adding a sibling turn keeps existing Stop and × button instances intact.
        Reconcile([("turn:t1", "Proposing Clip 1", true), ("turn:t2", "Working Clip 2", false), ("queued:q1", "Queued · Clip 1", false)]);
        Assert.Equal(3, created);
        Assert.Same(stopButton, controls[0].ButtonInstance);
        Assert.Same(removeButton, controls[2].ButtonInstance);

        // Verify AgentChatView ticks elapsed text only and reconciles WorkingTurns in place without Clear().
        var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
        var chatView = File.ReadAllText(Path.Combine(winui, "Controls", "AgentChatView.xaml.cs"));
        Assert.DoesNotContain("WorkingTurns.Children.Clear()", chatView);
        Assert.Contains("timerTickOnly: true", chatView);
        Assert.Contains("ChatChipStrip.ReconcileByKey", chatView);
    }

    private static void SaveSpeed(EditorViewModel editor, string clipId, double speed) =>
        Assert.NotNull(editor.SaveChatProposal(VoxClip.Core.Domain.Clips.ClipControlsProject.Setting(
            VoxClip.Core.Domain.Clips.ClipControlsProject.Controls(clipId, editor.Project)! with { Speed = speed }, editor.Project)));

    // Another clip saving during every preview build changes none of Clip 1's render inputs, so Clip 1's first build
    // installs instead of being discarded and rebuilt until the saves stop.
    [Fact]
    public async Task UnrelatedSavesDuringEveryPreviewBuildStillInstallTheActiveClip()
    {
        var ct = TestContext.Current.CancellationToken;
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2";
        var editor = new EditorViewModel(FiveQuestions());
        Assert.True(editor.SetScope(clip1));
        int builds = 0, installs = 0;
        string? installed = null;
        var ok = await editor.RunPreviewInstallLoopAsync(
            () => false,
            captured =>
            {
                if (++builds <= 20) SaveSpeed(editor, clip2, 1 + builds / 100.0);
                return Task.FromResult(captured.Edits.ActiveClipId);
            },
            (_, clipId) => { installs++; installed = clipId; return Task.CompletedTask; }).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(EditorViewModel.PreviewInstall.Installed, ok);
        Assert.Equal(1, builds);
        Assert.Equal(1, installs);
        Assert.Equal(clip1, installed);
        Assert.False(editor.PreviewUpdateNeeded);
    }

    // When every build goes stale (in the Before comparison any change does) and another clip keeps saving, the run
    // rebuilds at most 3 times in a row, installs the latest complete build and returns, so the page releases the preview
    // lock and queued preview work such as Reload Preview runs before the one extra build.
    [Fact]
    public async Task BuildsStaleOnEveryAttemptInstallAfterThreeRetriesAndReturn()
    {
        var ct = TestContext.Current.CancellationToken;
        const string clip1 = "fq-clip-1", clip2 = "fq-clip-2";
        var editor = new EditorViewModel(FiveQuestions());
        Assert.True(editor.SetScope(clip1));
        int builds = 0, installs = 0;
        var result = await editor.RunPreviewInstallLoopAsync(
            () => false,
            captured =>
            {
                SaveSpeed(editor, clip2, 1 + ++builds / 100.0);
                return Task.FromResult(captured.Edits.ActiveClipId);
            },
            (_, _) => { installs++; return Task.CompletedTask; },
            anyChangeIsStale: () => true).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Equal(EditorViewModel.PreviewInstall.InstalledStale, result);
        Assert.Equal(EditorViewModel.PreviewInputRetryLimit + 1, builds);
        Assert.Equal(1, installs);

        // The page schedules that extra build as its own operation once it has released the preview lock.
        var page = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI/Pages/EditorPage.xaml.cs"));
        var update = page[page.IndexOf("private async Task UpdatePreviewAsync()", StringComparison.Ordinal)..];
        update = update[..update.IndexOf("private Task SeekSourceAsync", StringComparison.Ordinal)];
        var release = update.IndexOf("previewChanges.Release();", StringComparison.Ordinal);
        var rebuild = update.IndexOf("SchedulePreviewRebuild();", StringComparison.Ordinal);
        Assert.True(release >= 0 && rebuild > release, "UpdatePreviewAsync releases previewChanges before it schedules the extra build");
    }

    // r16 (decision 1; was ZW4's open question keeping the lease): a question ends its turn, so the idle chat gives the
    // project AI lease back. A skill on Clip 1 then starts at once on a lease the chat takes again, and Clip 2's answer runs
    // on it like any request; the chat gives it back once idle.
    [Fact]
    public async Task AQuestionGivesTheLeaseBackAndASkillAndAnAnswerEachTakeItAgain()
    {
        var ct = TestContext.Current.CancellationToken;
        var runs = 0;
        var runsHoldingLease = 0;
        var askedClip1 = 0;
        var askedClip2 = 0;
        EditorViewModel? editorRef = null;
        JsonObject Question(string text) => new()
        {
            ["say"] = text,
            ["done"] = false,
            ["calls"] = new JsonArray(),
            ["question"] = new JsonObject { ["text"] = "Pick a tone", ["answers"] = new JsonArray("Crisp", "Warm") },
        };
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, (request, model, _) =>
        {
            var message = CurrentPromptMessage(request.Instruction);
            if (message.Contains("Ask Clip 1", StringComparison.Ordinal) && Interlocked.Exchange(ref askedClip1, 1) == 0)
                return Task.FromResult(new RawCompletion(null, Question("Which tone for Clip 1?"), model, new StopKind.Complete(), null, null));
            if (message.Contains("Ask Clip 2", StringComparison.Ordinal) && Interlocked.Exchange(ref askedClip2, 1) == 0)
                return Task.FromResult(new RawCompletion(null, Question("Which tone for Clip 2?"), model, new StopKind.Complete(), null, null));
            Interlocked.Increment(ref runs);
            if (editorRef!.LlmRuns.TryAcquire() is { } unheld) unheld.Dispose();
            else Interlocked.Increment(ref runsHoldingLease);
            return Task.FromResult(Completion(model));
        });
        var editor = editorRef = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        await chat.SendAsync(new AgentRequest("Ask Clip 1", [], chat.CurrentAim), ct: ct);
        chat.SetAim(AgentAim.Clip("fq-clip-2"));
        await chat.SendAsync(new AgentRequest("Ask Clip 2", [], chat.CurrentAim), ct: ct);
        Assert.Equal(2, chat.OpenQuestions.Count);
        var clip2Question = chat.OpenQuestions.Single(item => item.Scope == new AgentChatScope.Clip("fq-clip-2"));
        // r16 (decision 1): each question ended its turn, so the idle chat gave the lease back.
        await WaitUntilAsync(() => !editor.LlmRuns.IsBusy, ct);
        Assert.False(chat.HoldsChatLease);

        // A skill on Clip 1 starts at once on the chat's lease and closes Clip 1's question.
        chat.SetAim(AgentAim.Clip("fq-clip-1"));
        await chat.SendAsync(new AgentRequest("Tighten Clip 1", [], chat.CurrentAim, Skill: new ResolvedSkill("tighten", "Tighten it.")), ct: ct);
        await WaitUntilAsync(() => runs == 1, ct);
        Assert.NotEqual(AgentChatViewModel.WaitingToStartReason, chat.Notice?.Text);
        await chat.WaitUntilIdleAsync(ct);
        Assert.Equal([clip2Question.Turn], chat.OpenQuestions.Select(item => item.Turn));

        // Clip 2's answer takes the lease again like any request.
        await chat.AnswerQuestionAsync(clip2Question.Turn, "Crisp", ct).WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Null(chat.QuestionWaitReason(clip2Question.TurnId));
        await chat.WaitUntilIdleAsync(ct);
        await WaitUntilAsync(() => runs == 2, ct);
        Assert.Equal(2, runsHoldingLease);
        // Idle, the chat gives the lease back.
        await WaitUntilAsync(() => !editor.LlmRuns.IsBusy, ct);
        Assert.False(chat.HoldsChatLease);
        Assert.Null(chat.Notice);
    }

    /// <summary>r16 (decision 1; was the answer resuming on the lease the paused question held): a question ends its turn,
    /// so the chat gives the lease back, and the answer takes it again before its request runs, like any request.</summary>
    [Fact]
    public async Task AnAnswerTakesTheLeaseAgainLikeAnyRequest()
    {
        var ct = TestContext.Current.CancellationToken;
        var calls = 0;
        var resumedLeaseHeld = false;
        var resumedEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseResumed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var qReply = new JsonObject
        {
            ["say"] = "Which tone?",
            ["done"] = false,
            ["calls"] = new JsonArray(),
            ["question"] = new JsonObject
            {
                ["text"] = "Pick a tone",
                ["answers"] = new JsonArray("Crisp", "Warm"),
            },
        };
        var okReply = new JsonObject { ["say"] = "Done.", ["done"] = true, ["calls"] = new JsonArray() };
        EditorViewModel? editorRef = null;
        var connector = new ScriptedConnector(ConnectorId.ClaudeCode, async (_, model, token) =>
        {
            if (Interlocked.Increment(ref calls) == 1)
                return new RawCompletion(null, qReply, model, new StopKind.Complete(), null, null);
            resumedLeaseHeld = editorRef?.LlmRuns.IsBusy == true && editorRef.LlmRuns.TryAcquire() is null;
            resumedEntered.TrySetResult();
            await releaseResumed.Task.WaitAsync(token);
            return new RawCompletion(null, okReply, model, new StopKind.Complete(), null, null);
        });

        var editor = editorRef = new EditorViewModel(FiveQuestions());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject,
            saveProposal: editor.SaveChatProposal) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));

        try
        {
            chat.SetAim(AgentAim.Clip("fq-clip-1"));
            await chat.SendAsync("Tighten Clip 1", ct);
            var card = Assert.Single(chat.OpenQuestions);
            Assert.Equal(1, calls);
            // r16 (decision 1): the question ended its turn, so the idle chat gave the project lease back.
            await WaitUntilAsync(() => !editor.LlmRuns.IsBusy, ct);
            Assert.False(chat.HoldsChatLease);

            var answering = chat.AnswerQuestionAsync(card.Turn, "Crisp", ct);
            await resumedEntered.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
            Assert.True(resumedLeaseHeld);
            Assert.Equal(2, calls);
            Assert.Null(chat.QuestionWaitReason(card.TurnId));

            releaseResumed.TrySetResult();
            await answering.WaitAsync(TimeSpan.FromSeconds(5), ct);
            await chat.WaitUntilIdleAsync(ct);
            Assert.Empty(chat.OpenQuestions);
            await WaitUntilAsync(() => !editor.LlmRuns.IsBusy, ct);

            var winui = Path.GetFullPath(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI"));
            var inboxView = File.ReadAllText(Path.Combine(winui, "Controls", "AgentChatView.Inbox.cs"));
            Assert.DoesNotContain("model.AnswerQuestionAsync(", inboxView);
            var agentPage = File.ReadAllText(Path.Combine(winui, "Pages", "EditorPage.AgentChat.cs"));
            Assert.Contains("AnswerChatQuestionAsync", agentPage);
        }
        finally { releaseResumed.TrySetResult(); }
    }

    /// <summary>#114's one-line quote, read from #112's quote rows (r16).</summary>
    private static string? QuoteText(AgentChatViewModel chat) =>
        chat.QuoteRows.Count == 0 ? null : AgentChatSession.NotSentNotice(chat.QuoteRows.Select(row => row.Entry.Request.Text));

    /// <summary>Puts requests the session handed back into the quote, as the chat's change handler does. r16: main's Unsent
    /// callback is gone (#112 owns the quote), so the notice tests take their entries this way.</summary>
    private static void HandBack(AgentChatViewModel chat, params string[] texts)
    {
        const System.Reflection.BindingFlags flags = System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance;
        var entries = texts.Select((text, index) => new AgentChatViewModel.QuoteEntry($"unsent-{index}", new AgentRequest(text, []),
            AgentChatSession.StoppedBeforeSentReason, 99 + index)).ToList();
        typeof(AgentChatViewModel).GetMethod("AddToQuote", flags)!.Invoke(chat, [entries]);
        chat.Refresh();
    }
}
#endif
