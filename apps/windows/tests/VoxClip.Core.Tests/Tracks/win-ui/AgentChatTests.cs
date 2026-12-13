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
        var session = chat.NewSession(project, FixtureLoader.SharedRoot, id => registered[id], ConnectorId.ClaudeCode, "fixture",
            recapture: (_, _) => Task.FromResult<LlmImage?>(image));
        var mark = Assert.IsType<AgentAim>(AgentAim.Mark(project.Edits.ActiveClipId, 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), project));
        await session.SendAsync(new("Blur this.", [], mark), TestContext.Current.CancellationToken);
        Assert.Same(image, Assert.Single(Assert.Single(chosen.Requests).Images));
        Assert.Empty(unchosen.Requests);
    }

    /// <summary>#114 H1: a steer whose marked frame was cut goes out with its clip, and the line says so about that queued
    /// message. It doesn't follow the composer: pointing at another mark, clearing it or restoring it leaves the line.</summary>
    [Fact]
    public async Task SteerWhoseMarkedFrameWasCutSaysItWentWithItsClip()
    {
        var project = Basis();
        var chat = new AgentChatViewModel(() => project, (_, _) => false);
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
        var session = chat.NewSession(project, FixtureLoader.SharedRoot, _ => connector, ConnectorId.ClaudeCode, "fixture");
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
        var chat = new AgentChatViewModel(() => project, (_, _) => false);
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
        var session = chat.NewSession(project, FixtureLoader.SharedRoot, _ => connector, ConnectorId.ClaudeCode, "fixture",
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
        var chat = new AgentChatViewModel(() => project, (_, _) => false);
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
        var session = chat.NewSession(project, FixtureLoader.SharedRoot, _ => connector, ConnectorId.ClaudeCode, "fixture");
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
        session.Unsent!([new(99, new AgentRequest("Make it shorter.", []))]);
        var quoted = AgentChatSession.NotSentNotice(["Make it shorter."]);
        Assert.Equal(AgentChatViewModel.PictureUnavailableNotice, chat.Notice?.Text);
        Assert.Equal(quoted, chat.Quote?.Text);
        switch (decision)
        {
            case Decision.KeptClipUndo:
                chat.UndoClip(clip);
                Assert.DoesNotContain(editor.Project.Edits.Clips, item => item.Id == clip);
                Assert.Null(chat.Notice);
                Assert.Equal(quoted, chat.Quote?.Text);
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
        Assert.Equal(quoted, chat.Quote?.Text);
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
            Assert.Contains("App.Settings?.ShowSkillDraft(markdown);", editor);
            var window = File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot, "../apps/windows/src/VoxClip.WinUI/SettingsWindow.xaml.cs"));
            Assert.Contains("skills.OpenDraft(markdown);", window);
            Assert.Contains("ShowSection(\"Skills\");", window);
        }
        finally { directory.Delete(recursive: true); }
    }

    [Fact]
    public async Task DeclinedKeyKeepsTheReopenedSkillDraftDisabled()
    {
        var connector = new ScriptedConnector(new JsonNode?[]
        {
            new JsonObject { ["say"] = "Kept the first invented beat.", ["done"] = true, ["calls"] = new JsonArray() },
        }, ConnectorId.Anthropic);
        var finished = Turn() with { Connector = "anthropic", CompletedAt = DateTimeOffset.UnixEpoch };
        var project = Basis() with { AgentThread = new("thread", AgentMode.Propose, [finished]) };
        var budget = new MakeItBudget(2m);
        var chat = new AgentChatViewModel(() => project, (_, _) => false, cap: () => budget)
        {
            PrepareSkill = (turn, ct) => AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, connector, ct),
            OpenSkill = _ => throw new InvalidOperationException("No skill request should start."),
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
        await chat.SendAsync("Keep the next invented beat.", cancellation);
        await chat.RespondAsync(Assert.IsType<AgentChatApproval>(chat.Approval), true, cancellation);
        Assert.Null(Row().Reason);
        Assert.Single(connector.Requests);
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

        Assert.Equal("There isn’t room to restore this proposal’s undo history. Your chat and edits are unchanged.", editor.Notice);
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
    public async Task RevisingFollowsTheRequestBeingChecked()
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
    }

    /// <summary>#114 round 8: detaching the session on a provider switch leaves the question as it ended. Nothing stops, and
    /// the next session takes the question over.</summary>
    [Fact]
    public async Task DetachingTheSessionKeepsTheQuestion()
    {
        var (chat, _, said, live) = await AskingReviseAsync();
        var asked = live().AgentThread!.Turns[^1];
        chat.DetachSession();
        Assert.Equal(asked.State, live().AgentThread!.Turns.Single(turn => turn.Id == asked.Id).State);
        Assert.DoesNotContain("Claude stopped.", said);
        Assert.NotNull(chat.QuestionCard(asked));
        Assert.NotNull(chat.Question);
    }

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
        Assert.Equal(AgentChatSession.NotSentNotice([Steer()]), chat.Quote?.Text);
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
    /// it is still shown after the chat refreshes.</summary>
    [Fact]
    public async Task AProviderChangeKeepsTheDroppedSteerNotice()
    {
        var (_, chat, _, _, said) = await EditorAskedAsync(steer: true);
        chat.DetachSession();
        chat.Refresh();
        var quoted = AgentChatSession.NotSentNotice([Steer()]);
        Assert.Equal(quoted, chat.Quote?.Text);
        Assert.Single(said, text => text == quoted);
    }

    /// <summary>#114 round 8: a session built for another connector or model takes the question over, so the answer goes to
    /// the connector selected now and still carries the question; the page builds that session for any send.</summary>
    [Fact]
    public async Task ANewSessionTakesOverTheQuestion()
    {
        var (editor, chat, _, connector, _) = await EditorAskedAsync();
        var next = new ScriptedConnector(new JsonNode?[] { JsonNode.Parse("""{"say":"Opening on the takeaway.","calls":[],"done":true}""") });
        chat.DetachSession();
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, next, "fixture"));
        chat.UpdateProject();
        Assert.NotNull(chat.Question);
        Assert.Null(chat.QuestionReason(AgentChatSession.TurnKey.Of(editor.Project.AgentThread!.Turns[^1])));

        await chat.SendAsync(new AgentRequest("Takeaway", []), ct: TestContext.Current.CancellationToken);
        Assert.Single(connector.Requests);
        var sent = Assert.Single(next.Requests);
        Assert.Contains("You asked: “Open on the takeaway or the result?” My answer: Takeaway", sent.Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain("if (current.Question is null)", AppSource("Pages", "EditorPage.AgentChat.cs"), StringComparison.Ordinal);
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
            Assert.Equal("A later request came after this question.", chat.QuestionReason(key));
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
        var reused = editor.Project.AgentThread!.Turns[^1];
        Assert.Equal(asked.Id, reused.Id);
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
    /// shows nor counts it, and its card says why.</summary>
    [Fact]
    public async Task AnAnswerWaitingForApprovalTakesTheQuestionOutOfTheInbox()
    {
        var (editor, chat, session, connector, _) = await EditorAskedAsync();
        var asked = editor.Project.AgentThread!.Turns[^1];
        Assert.Equal(1, chat.NeedsYouCount - chat.ReviewRows.Count(row => row.State == AgentReviewState.NeedsYou));
        connector.AuthMethod = "api_key";
        await chat.SendAsync(new AgentRequest("Takeaway", []), ct: TestContext.Current.CancellationToken);
        Assert.IsType<AgentChatSession.SessionStatus.ApprovalRequired>(session.Status);
        Assert.Null(chat.Question);
        Assert.Null(chat.ReviewQuestion);
        Assert.Equal(chat.ReviewRows.Count(row => row.State == AgentReviewState.NeedsYou), chat.NeedsYouCount);
        Assert.NotNull(chat.QuestionCard(asked)?.Reason);
        Assert.Null(chat.TakeAnswer(AgentChatSession.TurnKey.Of(asked), "Result"));
    }

    /// <summary>#114 V8: a question is announced once when it is asked, not again on a refresh or when another session takes
    /// it over.</summary>
    [Fact]
    public async Task AQuestionIsAnnouncedOnce()
    {
        var (editor, chat, _, _, said) = await EditorAskedAsync();
        const string asks = "Claude asks: Open on the takeaway or the result?";
        Assert.Single(said, text => text == asks);
        chat.Refresh();
        chat.DetachSession();
        var next = new ScriptedConnector(new JsonNode?[] { JsonNode.Parse("""{"say":"Opening on the takeaway.","calls":[],"done":true}""") });
        chat.AttachSession(new AgentChatSession(editor.Project, FixtureLoader.SharedRoot, next, "fixture"));
        chat.UpdateProject();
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
        Assert.Contains("model.TakeAnswer(card.Turn, answer)", AppSource("Controls", "AgentChatView.Inbox.cs"), StringComparison.Ordinal);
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

    /// <summary>#114 A4: the quote of a message queued behind a stopped chip outlasts the chip's send, with the chip's skill
    /// fallback notice added below it rather than over it.</summary>
    [Fact]
    public async Task AQuoteOutlastsAStoppedChipSendAndItsSkillFallback()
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
        Assert.Equal(AgentChatSession.NotSentNotice(["Make it shorter."]), chat.Quote?.Text);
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
        Assert.Equal(AgentChatSession.NotSentNotice([Steer()]), chat.Quote?.Text);
        chat.DismissQuote();
        Assert.Null(chat.Quote);
    }

    /// <summary>#114 C5: two requests that weren't sent are both quoted, even when they say the same thing.</summary>
    [Fact]
    public async Task TwoUnsentRequestsWithTheSameWordsAreBothQuoted()
    {
        var cancellation = TestContext.Current.CancellationToken;
        using var data = new ShapeSkillData();
        var editor = new EditorViewModel(Basis());
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject, data: data.Locations) { WorkspaceEditor = editor };
        editor.Changed += (_, _) => chat.UpdateProject();
        var rounds = new[] { (Entered: NewSignal(), Release: NewSignal()), (Entered: NewSignal(), Release: NewSignal()) };
        var connector = new ScriptedConnector(Array.Empty<ScriptedConnector.Reply>())
        {
            StatusProbe = async (count, token) =>
            {
                if (count <= rounds.Length)
                {
                    rounds[count - 1].Entered.TrySetResult();
                    await rounds[count - 1].Release.Task.WaitAsync(token);
                }
                return new ConnectorStatus.Ready();
            },
        };
        chat.AttachSession(new(editor.Project, FixtureLoader.SharedRoot, connector, "fixture"));
        chat.Refresh();
        var said = new List<AgentChatAnnouncement>();
        chat.Announced += (_, announcement) => said.Add(announcement);
        foreach (var round in rounds)
        {
            var chip = Assert.Single(chat.Chips, chip => chip.Id == "shape-showreel");
            var usingChip = chat.UseChipAsync(chip, (request, steer) => chat.SendAsync(request, steer, cancellation));
            await round.Entered.Task.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
            try
            {
                await chat.SendAsync("Shorten this.", cancellation);
                chat.Stop();
            }
            finally { round.Release.TrySetResult(); }
            await usingChip.WaitAsync(TimeSpan.FromSeconds(5), cancellation);
        }
        Assert.Equal(AgentChatSession.NotSentNotice(["Shorten this.", "Shorten this."]), chat.Quote?.Text);
        Assert.Empty(connector.Requests);
        // #114 D5: Narrator speaks every batch in order on its own activity; "Message queued." can't replace one.
        var unsent = said.Where(announcement => announcement.Text == AgentChatSession.NotSentNotice(["Shorten this."])).ToArray();
        Assert.Equal(2, unsent.Length);
        Assert.All(unsent, announcement => Assert.True(announcement.Queue && announcement.Activity == "chat.unsent", $"{announcement}"));
        Assert.All(said.Where(announcement => announcement.Text == "Message queued."), announcement => Assert.Equal("chat.message", announcement.Activity));
    }

    /// <summary>#114 C2: the quote never hides an action. A steer quoted by a question, then the message queued behind it runs
    /// out of steps: Continue shows, and the quote stays.</summary>
    [Fact]
    public async Task ContinueStaysVisibleWithAQuoteShowing()
    {
        var (chat, session) = await BudgetWithAQuoteAsync();
        Assert.IsType<AgentChatSession.SessionStatus.Budget>(session.Status);
        Assert.Equal("Continue", chat.Notice?.Action);
        Assert.Equal(AgentChatSession.NotSentNotice([Steer()]), chat.Quote?.Text);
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
        Assert.Equal(AgentChatSession.NotSentNotice([Steer()]), chat.Quote?.Text);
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
        var chat = new AgentChatViewModel(() => project, (_, _) => false);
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
        var session = chat.NewSession(project, FixtureLoader.SharedRoot, _ => connector, ConnectorId.ClaudeCode, "fixture");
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
        Assert.Equal("Version A of 3, First opening line", AgentChatViewModel.VersionSpoken(change.Alternates![0], 3));
        chat.OpenReviewRow(row);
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
        Assert.Contains("ChangeCardPresentation.PillAutomationId", editCard);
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
        Assert.Contains("ChangeCardHost.PreviewKeyDown += ChangeCardPreviewKeyDown;", integration);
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
        Assert.Same(headerInstance, sectionParts["header"]);
        Assert.Same(versionsInstance, sectionParts["versions"]);
        Assert.Same(controlsInstance, sectionParts["controls"]);
        Assert.True(sectionParts.ContainsKey("check"));
        Assert.True(sectionParts.ContainsKey("disabled"));

        // Focused Compare or Keep on A -> cycle to B where Compare & Keep are disabled: focus moves to the selected
        // version pill B.
        var blockedBEnabled = new Dictionary<string, bool>(StringComparer.Ordinal)
        {
            [ChangeCardPresentation.PillAutomationId("A")] = true,
            [ChangeCardPresentation.PillAutomationId("B")] = true,
            [ChangeCardPresentation.ControlAutomationId("Compare")] = false,
            [ChangeCardPresentation.NextVersionAutomationId] = true,
            [ChangeCardPresentation.ControlAutomationId("Revise")] = true,
            [ChangeCardPresentation.ControlAutomationId("Undo")] = true,
            [ChangeCardPresentation.ControlAutomationId("Keep")] = false,
        };
        Assert.Equal(ChangeCardPresentation.PillAutomationId("B"),
            ChangeCardPresentation.ResolveFocusTarget(ChangeCardPresentation.ControlAutomationId("Compare"), blockedBEnabled, "B"));
        Assert.Equal(ChangeCardPresentation.PillAutomationId("B"),
            ChangeCardPresentation.ResolveFocusTarget(ChangeCardPresentation.ControlAutomationId("Keep"), blockedBEnabled, "B"));

        // When the selected pill is also disabled (e.g. turn still publishing), focus falls back to Next version.
        var waitingEnabled = new Dictionary<string, bool>(blockedBEnabled, StringComparer.Ordinal)
        {
            [ChangeCardPresentation.PillAutomationId("A")] = false,
            [ChangeCardPresentation.PillAutomationId("B")] = false,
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
    public void VersionPillsAndRowsExposeSelectionItemToUiAutomation()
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
        Assert.Contains("VersionSelectionPanel PillsPanel", editCard);
        Assert.Contains("VersionSelectionPanel VersionsPanel", editCard);
        Assert.Contains("card.PillsPanel.SelectOption(activeId);", editCard);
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
}
#endif
