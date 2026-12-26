using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Music;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Logging;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.Settings;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

[Trait("Track", "win-ai")]
public sealed class AgentChatSessionTests
{
    [Fact]
    public void SharedMarkMapping()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/mark-mapping.json"))!.AsArray();
        foreach (var row in fixture.OfType<JsonObject>())
        {
            var controls = new ProjectClipControls("c1", 1, null, ClipLook.Original, 0, 0, 0, false,
                row["flipped"]!.GetValue<bool>(), row["rotation"]!.GetValue<int>());
            var crop = row["crop"].Deserialize<ClipEffectRect>(JsonSerializerOptions.Web);
            foreach (var item in row["marks"]!.AsArray())
            {
                var mark = item.Deserialize<FrameMark>(JsonSerializerOptions.Web)!;
                var source = mark.Unmap(controls, crop);
                Assert.NotNull(source.Region());
                var shown = source.Map(controls, crop);
                Assert.Equal(mark.Vertices().Count, shown.Vertices().Count);
                foreach (var (actual, expected) in shown.Vertices().Zip(mark.Vertices()))
                {
                    Assert.Equal(expected.X, actual.X, 9);
                    Assert.Equal(expected.Y, actual.Y, 9);
                }
            }
        }
        var arrow = FrameMark.Arrow(new(0.25, 0.26), new(0.3, 0.75));
        var turned = new ProjectClipControls("c1", 1, null, ClipLook.Original, 0, 0, 0, false, false, 90);
        var start = arrow.Unmap(turned, new(0.2, 0, 0.5, 1)).Vertices()[0];
        Assert.Equal(0.26, start.X, 9);
        Assert.Equal(0.675, start.Y, 9);
    }

    [Fact]
    public async Task PreparesAnUnsavedSkillFromAFinishedTurn()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/save-as-skill.json"))!;
        string Text(string key) => replay[key]!.GetValue<string>();
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(new RawCompletion(null, Reply(Text("reply")), model, new StopKind.Complete(), null, null)),
            (request, model, _) =>
            {
                Assert.Contains(Text("message"), request.Instruction);
                Assert.DoesNotContain(Text("message"), request.System);
                return Task.FromResult(new RawCompletion(null, new JsonObject { ["markdown"] = Text("recipe") }, model, new StopKind.Complete(), null, null));
            },
            (_, model, _) => Task.FromResult(new RawCompletion(null, new JsonObject { ["markdown"] = Text("invalid") }, model, new StopKind.Complete(), null, null))
        });
        var session = SyntheticSession(connector);
        await session.SendAsync(new(Text("message"), []), Cancellation);
        var turn = session.Project.AgentThread!.Turns[^1];
        var data = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        var store = new SkillEditorStore(FixtureLoader.SharedRoot, data);
        var prepared = await AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, connector, Cancellation);
        Assert.Null(prepared.MaximumUsd);
        Assert.Equal(Text("recipe"), await prepared.SendAsync(false, Cancellation));
        Assert.False(Directory.Exists(data));
        Assert.Equal("trim-quiet-tail", store.Validate(Text("recipe"), creating: true));
        await Assert.ThrowsAsync<SkillEditorStore.EditException>(() => prepared.SendAsync(false, Cancellation));
        Assert.Equal(turn, session.Project.AgentThread.Turns[^1]);

        var billed = new ScriptedConnector(new ScriptedConnector.Reply[] { (request, model, _) =>
        {
            Assert.True(request.AgentChatKeyApproved && request.ExactSingleSend && request.ClaudeBudgetUsd > 0);
            return Task.FromResult(new RawCompletion(null, new JsonObject { ["markdown"] = Text("recipe") }, model, new StopKind.Complete(), null, null));
        } }, authMethod: "api_key");
        var quote = await AgentSkillDraft.PrepareAsync(turn, FixtureLoader.SharedRoot, billed, Cancellation);
        Assert.True(quote.MaximumUsd > 0);
        await Assert.ThrowsAsync<SkillEditorStore.EditException>(() => quote.SendAsync(false, Cancellation));
        Assert.Empty(billed.Requests);
        await Assert.ThrowsAsync<SkillEditorStore.EditException>(() => quote.SendAsync(true, Cancellation));
        Assert.Equal(Text("recipe"), await quote.SendAsync(true, Cancellation, keyApproved: true));

        var codex = new ScriptedConnector(Array.Empty<ScriptedConnector.Reply>(), ConnectorId.Codex, "api_key");
        var uncapped = await Assert.ThrowsAsync<SkillEditorStore.EditException>(() =>
            AgentSkillDraft.PrepareAsync(turn with { Connector = "codex" }, FixtureLoader.SharedRoot, codex, Cancellation));
        Assert.Equal("VoxClip can’t cap this request with a Codex API key.", uncapped.Message);
        Assert.Empty(codex.Requests);

        foreach (var value in replay["paidConnectors"]!.AsArray())
        {
            var wireId = value!.GetValue<string>();
            var id = Enum.GetValues<ConnectorId>().Single(candidate => LlmCatalog.WireId(candidate) == wireId);
            var charges = 0;
            var refused = new AgentSkillDraft.Dispatch(() => Interlocked.Increment(ref charges));
            var started = new AgentSkillDraft.Dispatch(() => Interlocked.Increment(ref charges));
            var paid = new ScriptedConnector(new ScriptedConnector.Reply[] { (_, _, _) =>
            {
                Assert.False(refused.WasSent);
                throw new OperationCanceledException();
            }, (request, model, _) =>
            {
                Assert.False(started.WasSent);
                Assert.Same(started, request.SkillDraftDispatch);
                request.SkillDraftDispatch!.MarkSent();
                request.SkillDraftDispatch.MarkSent();
                Assert.True(started.WasSent);
                Assert.Equal(1, charges);
                return Task.FromResult(new RawCompletion(null, new JsonObject { ["markdown"] = Text("recipe") }, model,
                    new StopKind.Complete(), null, null));
            } }, id, "api_key");
            var preparedPaid = await AgentSkillDraft.PrepareAsync(turn with { Connector = wireId }, FixtureLoader.SharedRoot, paid, Cancellation);
            await Assert.ThrowsAsync<OperationCanceledException>(() => preparedPaid.SendAsync(true, Cancellation, refused, keyApproved: true));
            Assert.False(refused.WasSent);
            Assert.Equal(0, charges);
            Assert.Equal(Text("recipe"), await preparedPaid.SendAsync(true, Cancellation, started, keyApproved: true));
        }
    }

    [Fact]
    public async Task NoteRequestStartsANewTurnWhileWaiting()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/skill-while-waiting.json"))!;
        var firstMessage = replay["firstMessage"]!.GetValue<string>();
        var connector = new ScriptedConnector([replay["waitingReply"]!, Reply(replay["skillReply"]!.GetValue<string>())]);
        var session = SyntheticSession(connector);
        const string note = "At 0:00 in DJI_0010.MOV: Use the lantern payoff.";
        await session.SendAsync(new(firstMessage, []), Cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        await session.SendAsync(new(note, []), Cancellation, startsNewTurn: true);
        Assert.Equal([firstMessage, note], session.Project.AgentThread!.Turns.Select(turn => turn.Request.Text));
    }

    [Fact]
    public async Task CarriesTheSelectedStyleKitInTheRequest()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/style-kit-request.json"))!;
        var request = replay["request"].Deserialize<AgentRequest>(new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
        var connector = new ScriptedConnector([Reply("Here is the opening.", true, replay["tool"]!.DeepClone())]);
        var session = SyntheticSession(connector);
        var before = session.Project;
        await session.SendAsync(request, Cancellation);
        var instruction = Assert.Single(connector.Requests).Instruction;
        Assert.Contains(replay["expectedHeading"]!.GetValue<string>(), instruction);
        Assert.Contains(replay["expectedMusicTaste"]!.GetValue<string>(), instruction);
        var saved = JsonSerializer.SerializeToNode(session.Project, new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
        Assert.Equal("weekly-tips", saved["styleKit"]?["id"]?.GetValue<string>());
        Assert.Equal(30, saved["clipStyle"]?["maxLengthSec"]?.GetValue<int>());
        var target = Assert.Single(session.Project.Edits.Clips, clip => !before.Edits.Clips.Any(original => original.Id == clip.Id));
        Assert.Equal(replay["expectedTargetCaption"]!.GetValue<string>(), session.Project.ClipStyle!.CaptionPicks[target.Id].StyleId);
        Assert.Equal(before.Captions, session.Project.Captions);
        foreach (var clip in before.Edits.Clips)
            Assert.Equal(before.CaptionsFor(clip.Id), session.Project.CaptionsFor(clip.Id));
    }

    [Fact]
    public async Task UnchangedTimelineRecordsKitInOneUndoableChange()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/style-kit-request.json"))!;
        var request = replay["request"].Deserialize<AgentRequest>(new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
        var kit = request.StyleKit!;
        var connector = new ScriptedConnector([Reply("Kept the cut.", true, replay["unchangedTool"]!.DeepClone())]);
        var session = SyntheticSession(connector);
        var before = kit.Applying(session.Project, new HashSet<string>()) with { StyleKit = null };
        session.UpdateProject(before);
        await session.SendAsync(request, Cancellation);
        Assert.Equal(kit, session.Project.StyleKit);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.True(Assert.Single(turn.Steps).Ok);
        Assert.Single(turn.Changes);
        Assert.True(before.ClipStyle!.SameAs(session.Project.ClipStyle));
        Assert.Equal(before.Edits, session.Project.Edits);
        Assert.Null(AgentTurns.Undo(session.Project, AgentTurns.PlanUndo(session.Project, turn.Id)).StyleKit);
    }

    [Fact]
    public async Task LookCardKeepsAndUndoesOnlyTheLookWhenSpeedAlsoChanges()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/style-kit-request.json"))!;
        var connector = new ScriptedConnector([Reply("Softened the light and sped up the tip.", true, replay["lookAndSpeedTool"]!.DeepClone())]);
        var session = SyntheticSession(connector);
        Assert.Empty(session.Project.ClipControls);
        await session.SendAsync(new AgentRequest("Soften the light and speed up the tip.", []), Cancellation);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var card = Assert.Single(AgentEffectCard.ForTurn(turn, session.Project));
        var applied = Assert.Single(session.Project.ClipControls);
        Assert.Equal(1.25, applied.Speed);
        Assert.Equal("softSkin", applied.ColorGrade?.Preset);
        var removed = AgentTurns.UndoEffects(session.Project, [card]);
        Assert.Equal(applied.Speed, removed.ClipControls.FirstOrDefault()?.Speed);
        Assert.Null(Assert.Single(removed.ClipControls).ColorGrade);
        var kept = AgentTurns.KeepEffect(session.Project, card);
        Assert.True(Assert.Single(kept.AgentThread!.Turns).IsPending);
        var remaining = AgentTurns.Undo(kept, AgentTurns.PlanUndo(kept, turn.Id));
        Assert.Equal(1, Assert.Single(remaining.ClipControls).Speed);
        Assert.Equal(applied.ColorGrade, Assert.Single(remaining.ClipControls).ColorGrade);
    }

    /// <summary>A failure the user can do something about says so. A live check with an expired sign-in ended in "The chat step failed".
    /// The words fit the service: a plan and a local server have no key, and a service's own text (a path) stays out.</summary>
    [Theory]
    [InlineData(ConnectorId.ClaudeCode, LlmErrorKind.CliSignedOut, null, null, "Claude Code isn't signed in. Open Terminal, run claude, and sign in. Your edits are saved.")]
    [InlineData(ConnectorId.Codex, LlmErrorKind.CliSignedOut, null, null, "Codex isn't signed in. Open Terminal and run codex login. Your edits are saved.")]
    [InlineData(ConnectorId.ClaudeCode, LlmErrorKind.PlanLimit, "limit in /Volumes/Client/a.log", null, "Claude Code reported a usage limit. Check your account's usage and billing, or pick another agent. Your edits are saved.")]
    [InlineData(ConnectorId.ClaudeCode, LlmErrorKind.CliNetworkUnreachable, "ENOTFOUND", null, "Claude Code couldn't reach its server from VoxClip. Check your network or proxy, then try again. Your edits are saved.")]
    [InlineData(ConnectorId.Codex, LlmErrorKind.RateLimited, null, null, "Codex is limiting requests. Try again in a minute. Your edits are saved.")]
    [InlineData(ConnectorId.Ollama, LlmErrorKind.RateLimited, null, 1.2, "Ollama is limiting requests. Try again in 2 s. Your edits are saved.")]
    [InlineData(ConnectorId.Ollama, LlmErrorKind.ContextTooLong, null, null, "This request is too large for the model. Pick a model with a larger context. Your edits are saved.")]
    [InlineData(ConnectorId.ClaudeCode, LlmErrorKind.CliFailed, "exit 9", null, "The chat step failed. The project and paid output are intact.")]
    public async Task AFailedStepSaysWhatToDo(ConnectorId id, LlmErrorKind kind, string? detail, double? retrySeconds, string message)
    {
        var session = SyntheticSession(new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, _, _) => throw LlmErrors.Create(kind, "The label the connector used", detail: detail,
                retryAfter: retrySeconds is { } seconds ? TimeSpan.FromSeconds(seconds) : null),
        }, id));
        await session.SendAsync(new("Tidy this clip.", []), Cancellation);
        Assert.Equal(new AgentChatSession.SessionStatus.Failed(message), session.Status);
        Assert.Equal(AgentTurnState.Failed, session.Project.AgentThread!.Turns[0].State);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task CatalogueLookCanBeSavedFromAnEffectCard(bool existingLook)
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/style-kit-request.json"))!;
        var request = replay["request"].Deserialize<AgentRequest>(new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
        var tool = replay["catalogueLookTool"]!;
        var connector = new ScriptedConnector([Reply("Softened the light.", true, tool.DeepClone())]);
        var session = SyntheticSession(connector);
        if (existingLook && session.Project.Edits.ActiveClipId is { } clipId)
            session.UpdateProject(ClipControlsProject.SettingLook(ClipLook.Warm, clipId, session.Project));
        var before = session.Project.ClipControls;
        await session.SendAsync(new AgentRequest("Soften the light.", []), Cancellation);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.True(Assert.Single(turn.Steps).Ok);
        var card = Assert.Single(AgentEffectCard.ForTurn(turn, session.Project));
        Assert.Equal("look", StyleKit.EffectPart(card));
        Assert.NotNull(AgentEffectCard.Actionable(session.Project, card));
        var saved = request.StyleKit!.Saving(card);
        Assert.Equal(tool["args"]?["look"]?["id"]?.GetValue<string>(), saved.Look);
        Assert.Equal(tool["args"]?["look"]?["amount"]?.GetValue<int>(), saved.EffectTemplates?["look"].GetProperty("amount").GetInt32());
        Assert.Equal(saved.Data(), StyleKit.Read(saved.Data()).Data());
        Assert.Equal(before, AgentTurns.UndoEffects(session.Project, [card]).ClipControls);
    }

    [Fact]
    public void OversizedKitFileIsRefusedOnImportAndReload()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/style-kit-request.json"))!;
        var kit = replay["request"].Deserialize<AgentRequest>(new JsonSerializerOptions(JsonSerializerDefaults.Web))!.StyleKit!;
        var root = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString("D"));
        var library = new StyleKitLibrary(root);
        try
        {
            library.Save(kit);
            var file = Path.Combine(root, "import.voxclipkit");
            var stored = Path.Combine(root, "kits", $"{kit.Id}.json");
            File.WriteAllBytes(file, kit.Data());
            Assert.Equal(kit.Name, library.ImportFile(file, TestContext.Current.CancellationToken).Name);
            foreach (var path in new[] { file, stored })
            {
                using var handle = File.OpenWrite(path);
                handle.SetLength(replay["maxFileBytes"]!.GetValue<long>() + 1);
            }
            Assert.Equal("file size", Assert.Throws<StyleKitException>(() => library.ImportFile(file, TestContext.Current.CancellationToken)).Field);
            Assert.Equal("file size", Assert.Throws<StyleKitException>(() => library.Kit(kit.Id)).Field);
        }
        finally { if (Directory.Exists(root)) Directory.Delete(root, recursive: true); }
    }

    [Fact]
    public void KitRejectsExplicitNullInsteadOfTreatingItAsOmitted()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/style-kit-request.json"))!;
        var fields = replay["rejectNullFields"]!.AsArray();
        Assert.Equal(2, fields.Count);
        foreach (var item in fields)
        {
            var field = item!.GetValue<string>();
            var kit = replay["request"]!["styleKit"]!.DeepClone();
            if (field == "clipStyle.tone") kit["clipStyle"]!["tone"] = null;
            else kit[field] = null;
            Assert.Equal(field, Assert.Throws<StyleKitException>(() => StyleKit.Read(System.Text.Encoding.UTF8.GetBytes(kit.ToJsonString()))).Field);
        }
    }

    [Fact]
    public async Task UntrustedKitNoteStaysInsideRequestData()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/style-kit-request.json"))!;
        var request = replay["request"].Deserialize<AgentRequest>(new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
        var safety = replay["untrustedKitReplay"]!;
        var length = safety["templateLength"]!.GetValue<int>();
        var kit = request.StyleKit! with
        {
            Name = safety["name"]!.GetValue<string>(), MusicTaste = safety["musicNote"]!.GetValue<string>(),
            EffectTemplates = new Dictionary<string, JsonElement> { ["title"] = JsonSerializer.SerializeToElement(new { text = new string('z', length) }) }
        };
        var connector = new ScriptedConnector([Reply("Listed the clips.", true, safety["tool"]!.DeepClone())]);
        var session = SyntheticSession(connector);
        var before = session.Project.Edits;
        await session.SendAsync(new AgentRequest(safety["request"]!.GetValue<string>(), [], StyleKit: kit), Cancellation);
        var sent = Assert.Single(connector.Requests);
        var heading = safety["heading"]!.GetValue<string>() + "\n";
        var block = Assert.Single(sent.Instruction.Split("\n\n"), part => part.StartsWith(heading, StringComparison.Ordinal));
        var message = JsonSerializer.Deserialize<AgentRequest>(block[heading.Length..], new JsonSerializerOptions(JsonSerializerDefaults.Web))!;
        Assert.Equal(kit.Name, message.StyleKit?.Name);
        Assert.Equal(kit.MusicTaste, message.StyleKit?.MusicTaste);
        Assert.Null(message.StyleKit?.EffectTemplates);
        Assert.True(System.Text.Encoding.UTF8.GetByteCount(block) < length);
        Assert.Contains(safety["guidance"]!.GetValue<string>(), sent.System);
        Assert.DoesNotContain("The creator's style kit:", sent.Instruction);
        Assert.Equal("read_clips", Assert.Single(Assert.Single(session.Project.AgentThread!.Turns).Steps).Tool);
        Assert.Equal(before, session.Project.Edits);
        Assert.Null(session.Project.StyleKit);
    }

    [Fact]
    public void StyleKitLibraryKeepsProjectSnapshotsStable()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/style-kit-request.json"))!;
        var kit = StyleKit.Read(System.Text.Encoding.UTF8.GetBytes(replay["request"]!["styleKit"]!.ToJsonString()));
        var directory = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        try
        {
            var library = new StyleKitLibrary(directory);
            library.Migrate(kit.ClipStyle);
            var initial = Assert.IsType<StyleKit>(library.Kit(StyleKit.MigrationId));
            Assert.Equal(initial.Id, library.DefaultId);
            Assert.Equal("My style", initial.Name);
            Assert.True(initial.ClipStyle.SameAs(kit.ClipStyle));
            var imported = library.Import(kit.Data());
            var project = SyntheticSession(new ScriptedConnector(Array.Empty<JsonNode?>())).Project;
            var applied = imported.Applying(project, new HashSet<string>());
            var latest = library.Update(imported with { Name = replay["newName"]!.GetValue<string>() });
            Assert.Equal(latest.Name, library.Kit(latest.Id)?.Name);
            Assert.Equal(imported.Name, applied.StyleKit?.Name);
            Assert.True(latest.IsNewerThan(applied.StyleKit));
            var updated = latest.Applying(applied, new HashSet<string>());
            Assert.Equal(latest, updated.StyleKit);
            Assert.Equal(kit.ClipStyle.MaxLengthSec, updated.ClipStyle?.MaxLengthSec);
            var bad = replay["request"]!["styleKit"]!.AsObject();
            bad["intro"] = replay["invalidIntro"]!.GetValue<string>();
            Assert.Equal("intro", Assert.Throws<StyleKitException>(() => library.Import(System.Text.Encoding.UTF8.GetBytes(bad.ToJsonString()))).Field);
        }
        finally { if (Directory.Exists(directory)) Directory.Delete(directory, recursive: true); }
    }

    [Fact]
    public void SharedAimValidationAndLabels()
    {
        var fixture = new[] { "aim-cases", "mark-cases" }.SelectMany(name =>
            JsonNode.Parse(FixtureLoader.ReadText($"fixtures/agent-chat/{name}.json"))!.AsArray().OfType<JsonObject>());
        foreach (var row in fixture)
        {
            var aim = row["aim"].Deserialize<AgentAim>(JsonSerializerOptions.Web)!;
            var normalized = aim.Normalized(row["duration"]!.GetValue<double>(), 30);
            Assert.Equal(row["valid"]!.GetValue<bool>(), normalized is not null);
            Assert.Equal(row["label"]?.GetValue<string>(), normalized?.Label(row["clip"]?.GetValue<string>(),
                row["words"]?.GetValue<string>() ?? "", row["change"]?.GetValue<string>()));
            if (row["region"] is { } region) Assert.Equal(region.Deserialize<ClipEffectRect>(JsonSerializerOptions.Web), normalized!.Shape!.Region());
        }
    }

    [Fact]
    public async Task AimedRequestsReachPromptAndSavedTurns()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/aim.json"))!.AsArray();
        var requests = fixture.Select(row => row.Deserialize<AgentRequest>(JsonSerializerOptions.Web)!).ToArray();
        var proposals = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/aim-proposals.json"))!;
        var connector = new ScriptedConnector([Reply("Corrected.", true, proposals["inside"]!.DeepClone()),
            .. requests.Skip(1).Select(_ => Reply("Checked."))]);
        var session = SyntheticSession(connector);
        foreach (var request in requests) await session.SendAsync(request, TestContext.Current.CancellationToken);
        var turns = session.Project.AgentThread!.Turns;
        Assert.Equal(requests.Length, connector.Requests.Count);
        Assert.Equal(requests.Length, turns.Count);
        foreach (var (row, index) in fixture.Select((row, index) => (row!, index)))
        {
            var kind = row["aim"]!["kind"]!.GetValue<string>();
            var sections = connector.Requests[index].Instruction.Split("The creator is pointing at:\n");
            Assert.Equal(2, sections.Length);
            Assert.Contains($"\"kind\":\"{kind}\"", sections[1].Split("\n\n")[0]);
            var saved = JsonSerializer.SerializeToNode(turns[index].Request, JsonSerializerOptions.Web);
            Assert.Equal(kind, saved?["aim"]?["kind"]?.GetValue<string>());
        }
        string Block(int index) => connector.Requests[index].Instruction.Split("The creator is pointing at:\n")[1].Split("\n\n")[0];
        Assert.Contains("\"id\":\"w11\"", Block(2));
        Assert.Contains("\"id\":\"w11\"", Block(3));
        Assert.DoesNotContain("\"id\":\"w12\"", Block(3));
        Assert.Contains("\"before\":", Block(4));
        Assert.Contains("\"after\":\"orbit\"", Block(4));
    }

    [Fact]
    public async Task AnAnswerStoppedWhileItsMarkIsCapturedComesBackOnceLikeAnyRequest()
    {
        var ct = TestContext.Current.CancellationToken;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var marked = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""");
        var connector = new ScriptedConnector([asking, Reply("Done.", true)]) { SupportsImages = true };
        var session = SyntheticSession(connector);
        var capturing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        session.MarkedFrame = async (_, token) =>
        {
            capturing.TrySetResult();
            await release.Task.WaitAsync(token);
            return new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        };
        await session.SendAsync(new AgentRequest("Tighten the open clip", []), ct);
        var question = Assert.Single(session.OpenQuestions);

        // Stop lands after the answer was admitted, while its restored mark is captured, before anything went out (#112): it
        // comes back once, as the request it is, never as a steer.
        var answering = session.SendAsync(new AgentRequest("Crisp", [], marked.Aim), ct, answering: question.Turn);
        await capturing.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);
        session.Stop();
        release.TrySetResult();
        await answering.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        var entry = Assert.Single(session.TakeRefusedRequests());
        Assert.Equal(AgentChatSession.StoppedBeforeSentReason, entry.Reason);
        // r16: an answer is an ordinary request, so it keeps its own aim, not the asking turn's.
        Assert.Equal(("Crisp", marked.Aim), (entry.Request.Text, entry.Request.Aim));
        Assert.Single(connector.Requests);
    }

    /// <summary>r25 E7: the app's turn IDs are t&lt;N&gt;-&lt;8 hex&gt;, numbered in order and unique; a test host keeps plain
    /// t&lt;N&gt;.</summary>
    [Fact]
    public async Task TheAppsTurnIdsAreNumberedAndUnique()
    {
        var ct = TestContext.Current.CancellationToken;
        var ids = Enumerable.Range(1, 200).Select(AgentTurnIds.Unique.Make).ToArray();
        Assert.Equal(ids.Length, ids.Distinct().Count());
        Assert.All(ids, id => Assert.Matches("^t[0-9]+-[0-9a-f]{8}$", id));
        Assert.All(ids, id => Assert.False(AgentTurnIds.IsLegacy(id)));
        Assert.Equal(Enumerable.Range(1, 200).Select(number => (int?)number), ids.Select(AgentTurnIds.Ordinal));
        Assert.Same(AgentTurnIds.Sequential, AgentTurnIds.Standard);
        Assert.True(AgentTurnIds.IsLegacy("t7") && !AgentTurnIds.IsLegacy("q7") && !AgentTurnIds.IsLegacy("t"));
        var session = SyntheticSession(new ScriptedConnector([Reply("Done.", true)]));
        session.TurnIds = AgentTurnIds.Unique;
        await session.SendAsync(new AgentRequest("Tighten this.", []), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Matches("^t[0-9]+-[0-9a-f]{8}$", session.Project.AgentThread!.Turns[^1].Id);
    }

    /// <summary>r25 E7 (LL9): the same ordinal from two sessions is still two turn IDs, and a saved queue that mixes a legacy
    /// <c>t&lt;N&gt;</c> row with a new <c>t&lt;N&gt;-hex</c> row reopens and sends each row once.</summary>
    [Fact]
    public async Task RepeatedOrdinalsStayUniqueAndAMixedQueueSendsEachRowOnce()
    {
        var ct = TestContext.Current.CancellationToken;
        var repeated = Enumerable.Range(0, 40).Select(_ => AgentTurnIds.Unique.Make(7)).ToArray();
        Assert.Equal(repeated.Length, repeated.Distinct(StringComparer.Ordinal).Count());
        Assert.All(repeated, id => Assert.Equal(7, AgentTurnIds.Ordinal(id)));
        var connector = new ScriptedConnector([Reply("Done.", true), Reply("Done.", true)]);
        var basis = Session(connector).Project;
        AgentTurn Queued(string id, string text) => new(id, AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new(text, []),
            "claude-code", "fixture", "", [], AgentTurnState.Queued, [], [], []);
        var mixed = basis with
        {
            AgentThread = new("loaded", AgentMode.Propose, [Queued("t7", "Legacy line."), Queued("t8-abcd1234", "Fresh line.")]),
        };
        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(mixed));
        var reopened = new AgentChatSession(saved, FixtureLoader.SharedRoot, connector, "fixture");
        Assert.Null(reopened.ResumeQueued());
        await reopened.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains(connector.Requests, request => request.Instruction.Contains("Legacy line.", StringComparison.Ordinal));
        Assert.Contains(connector.Requests, request => request.Instruction.Contains("Fresh line.", StringComparison.Ordinal));
    }

    /// <summary>KK9: a queued row saved under the turn ID <c>q1</c> is a scheduler key. The next send must not reuse that key
    /// and replace the saved request. Run on sends each one once.</summary>
    [Fact]
    public async Task ALoadedQueuedRowNamedQ1IsNotReplacedByTheNextSend()
    {
        var ct = TestContext.Current.CancellationToken;
        var connector = new ScriptedConnector([Reply("Done.", true), Reply("Done.", true)]);
        var basis = Session(connector).Project;
        var queued = new AgentTurn("q1", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Keep the first invented line.", []),
            "claude-code", "fixture", "", [], AgentTurnState.Queued, [], [], []);
        var session = new AgentChatSession(basis with { AgentThread = new("loaded", AgentMode.Propose, [queued]) },
            FixtureLoader.SharedRoot, connector, "fixture");
        Assert.Null(await session.SendAsync(new AgentRequest("Send the second invented line.", []), ct).WaitAsync(TimeSpan.FromSeconds(10), ct));
        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains(connector.Requests, request => request.Instruction.Contains("Keep the first invented line.", StringComparison.Ordinal));
        Assert.Contains(connector.Requests, request => request.Instruction.Contains("Send the second invented line.", StringComparison.Ordinal));
    }

    /// <summary>REGRESSIONS3: resume admission clears the write-hold flag with the other per-admission flags. A Continue that
    /// was held, then sent after Locate, stops as a plain stop: Continue is not offered again.</summary>
    [Fact]
    public async Task AResumeClearsTheWriteHoldSoALaterStopIsPlain()
    {
        var ct = TestContext.Current.CancellationToken;
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(Reply("Reading.", false), model)),
            async (_, model, token) =>
            {
                started.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(Reply("Done.", true), model);
            },
        });
        var session = SyntheticSession(connector, budget: 1);
        var missing = false;
        session.WriteReason = () => missing ? "Locate the recording to chat." : null;
        await session.SendAsync(new AgentRequest("Tighten this.", []), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.IsType<AgentChatSession.SessionStatus.Budget>(session.Status);

        missing = true;
        await session.ResumeAsync(ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Single(connector.Requests);
        Assert.True(session.OffersContinue);

        missing = false;
        var resuming = session.ResumeAsync(ct);
        try
        {
            await started.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);
            session.Stop();
        }
        finally { release.TrySetResult(); }
        await resuming.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.False(session.OffersContinue);
        var sent = connector.Requests.Count;
        await session.ResumeAsync(ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Equal(sent, connector.Requests.Count);
    }

    /// <summary>r25 E1 (II7): right before a request goes out, the connector gate itself asks whether the project can be
    /// written. An Undo of Locate while the request is being prepared takes that away: the request never goes out and waits
    /// behind Run on with its queued row, not in the quote. Once the project can be written, Run on sends it once.</summary>
    [Fact]
    public async Task TheGateHoldsARequestWhoseProjectBecameUnwritableWhileItWasPrepared()
    {
        var ct = TestContext.Current.CancellationToken;
        var connector = new ScriptedConnector([Reply("Done.", true), Reply("Done.", true)]);
        var session = SyntheticSession(connector);
        var missing = false;
        var released = false;
        var reads = 0;
        var context = session.LiveContext;
        session.WriteReason = () => missing ? "Locate the recording to chat." : null;
        session.ReadLiveContext = () =>
        {
            // The first read places the request as it is accepted; a later one builds it after its admission, and the Undo
            // lands then, before it goes out.
            if (Interlocked.Increment(ref reads) >= 2 && !released) missing = true;
            return context;
        };
        await session.SendAsync(new AgentRequest("Tighten this.", []), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.True(reads >= 2);
        Assert.Empty(connector.Requests);
        Assert.True(session.NeedsResume);
        Assert.Equal(["Tighten this."], session.Project.AgentThread!.Turns.Where(turn => turn.State == AgentTurnState.Queued).Select(turn => turn.Request.Text));
        Assert.Empty(session.TakeRefusedRequests());

        released = true;
        missing = false;
        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Single(connector.Requests);
        Assert.DoesNotContain(session.Project.AgentThread!.Turns, turn => turn.State == AgentTurnState.Queued);
    }

    /// <summary>r25 E7: a request ID names one scheduler entry; a second entry under it is never created.</summary>
    [Fact]
    public void ASecondEntryUnderAnExistingIdIsNeverCreated()
    {
        var scheduler = new AgentChatScheduler(1);
        scheduler.EnqueueWithoutScheduling(new("a", new AgentChatScope.Clip("c1")));
        scheduler.EnqueueWithoutScheduling(new("a", new AgentChatScope.Clip("c2")));
        scheduler.EnqueueFrontWithoutScheduling(new("a", new AgentChatScope.Clip("c3")));
        Assert.Equal(["a"], scheduler.Queued.Select(entry => entry.Id));
        scheduler.Schedule();
        scheduler.EnqueueWithoutScheduling(new("a", new AgentChatScope.Clip("c1")));
        Assert.Empty(scheduler.Queued);
        Assert.Equal(["a"], scheduler.Running.Select(entry => entry.Id));
    }

    /// <summary>r23 C4: a run stopped while its marked picture is taken builds nothing once the picture comes back. It reads
    /// no live context or review level after the Stop, since the chat that supplies them may be gone, and sends nothing.</summary>
    [Fact]
    public async Task ARunStoppedWhileItsMarkIsCapturedReadsNothingLiveAndSendsNothing()
    {
        var ct = TestContext.Current.CancellationToken;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var marked = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var connector = new ScriptedConnector([Reply("Done.", true)]) { SupportsImages = true };
        var session = SyntheticSession(connector);
        var capturing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var stopped = 0;
        var reads = new List<string>();
        void Note(string what) { if (Volatile.Read(ref stopped) == 1) lock (reads) reads.Add(what); }
        session.ReadLiveContext = () => { Note("context"); return new(); };
        session.ReadReviewLevel = () => { Note("review level"); return AgentReviewLevel.Balanced; };
        // A capture still decoding its frame finishes when it finishes: the hold ignores the run's cancellation.
        session.MarkedFrame = async (_, _) =>
        {
            capturing.TrySetResult();
            await release.Task;
            return new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        };
        var sending = session.SendAsync(new AgentRequest("Blur this.", [], marked.Aim), ct);
        await capturing.Task.WaitAsync(TimeSpan.FromSeconds(10), ct);
        session.Stop();
        Volatile.Write(ref stopped, 1);
        release.TrySetResult();
        await sending.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        lock (reads) Assert.Empty(reads);
        Assert.Empty(connector.Requests);
        // r24 HH5: the stopped original comes back in the quote naming its row, which the chat kept stopped.
        var row = Assert.Single(session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Blur this.");
        Assert.Equal(AgentTurnState.Stopped, row.State);
        var quoted = Assert.Single(session.TakeRefusedRequests());
        Assert.Equal(("Blur this.", AgentChatSession.StoppedBeforeSentReason), (quoted.Request.Text, quoted.Reason));
        Assert.Equal(row.Id, quoted.SourceTurnId);
    }

    [Fact]
    public async Task MarkedFrameReachesOnlyImageCapableSelectedConnector()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var region = fixture["region"].Deserialize<ClipEffectRect>(JsonSerializerOptions.Web);
        var selected = new ScriptedConnector([Reply("Blurred. The blur holds still.", true, fixture["call"]!.DeepClone())]) { SupportsImages = true };
        var session = SyntheticSession(selected);
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        session.MarkedFrame = (aim, _) => Task.FromResult<LlmImage?>(aim.IsSameMark(request.Aim) ? image : null);
        var placed = request.Aim!.ResolvingMark(session.Project)!.Seconds;
        Assert.NotEqual(request.Aim.Seconds, placed);
        await session.SendAsync(request, TestContext.Current.CancellationToken);
        Assert.Contains("\"kind\":\"mark\"", selected.Requests[0].Instruction);
        Assert.DoesNotContain("\"seconds\":9.9", selected.Requests[0].Instruction);
        Assert.Equal(placed, session.Project.AgentThread!.Turns[^1].Request.Aim!.Seconds);
        Assert.Contains("\"shape\":", selected.Requests[0].Instruction);
        Assert.Same(image, Assert.Single(selected.Requests[0].Images));
        Assert.Equal(region, session.Project.ClipEffects.Select(ClipEffect.Parse).First(effect => effect.Kind == "blur").Rect);

        var fallback = new ScriptedConnector([Reply("I see the coordinates.")], ConnectorId.Ollama);
        var textSession = SyntheticSession(fallback);
        textSession.MarkedFrame = (_, _) => throw new InvalidOperationException("Text-only connector should not read a marked frame");
        await textSession.SendAsync(request, TestContext.Current.CancellationToken);
        var text = Assert.Single(fallback.Requests);
        Assert.Empty(text.Images);
        Assert.Contains("\"region\":", text.Instruction);
    }

    /// <summary>#114 Y5: a marked steer counts as sent only when its request goes out. Stopped while its picture is being
    /// prepared, it is dropped and quoted once, and no request carries it.</summary>
    [Fact]
    public async Task AMarkedSteerStoppedWhileItsPictureIsPreparedIsQuoted()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        JsonObject ReadStep() => Reply("Reading the clip.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() });
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(ReadStep(), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Blurred the marked screen."), model)),
        }) { SupportsImages = true };
        var session = SyntheticSession(connector);
        var notices = new QuotedRequests(session);
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        session.MarkedFrame = async (_, _) =>
        {
            framing.SetResult();
            await framed.Task;
            return image;
        };
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(request.Aim!.ClipId)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try
        {
            await session.SteerAsync(request, Cancellation);
            release.SetResult();
            await framing.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            session.Stop();
        }
        finally
        {
            release.TrySetResult();
            framed.TrySetResult();
        }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Single(connector.Requests);
        Assert.Equal([AgentChatSession.NotSentNotice([request.Text])], notices);
    }

    /// <summary>#114 Z7: a marked steer that arrived during the last step becomes its own follow-up turn. It counts as sent
    /// only when that turn's request goes out: stopped while its picture is prepared, it is quoted once and never reaches a
    /// later request as the creator's message. r16 (#112 R4): it was admitted, so its row stays, stopped.</summary>
    [Fact]
    public async Task APromotedMarkedSteerStoppedWhileItsPictureIsPreparedIsQuotedAndNeverSent()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Tidied the clip."), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("The ending is already tight."), model)),
        }) { SupportsImages = true };
        var session = SyntheticSession(connector, budget: 1);
        var notices = new QuotedRequests(session);
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        session.MarkedFrame = async (_, _) =>
        {
            framing.SetResult();
            await framed.Task;
            return image;
        };
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(request.Aim!.ClipId)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try
        {
            await session.SteerAsync(request, Cancellation);
            release.SetResult();
            await framing.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            session.Stop();
        }
        finally
        {
            release.TrySetResult();
            framed.TrySetResult();
        }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Single(connector.Requests);
        Assert.Equal([AgentChatSession.NotSentNotice([request.Text])], notices);
        Assert.Equal(AgentTurnState.Stopped, session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == request.Text).State);

        await session.SendAsync(new("Tighten the ending.", []), Cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Equal("Tighten the ending.", MessageData(connector.Requests[^1].Instruction)["text"]!.GetValue<string>());
        // r17 (R1): the stopped row stays local; its text never went out, so it is absent from the whole next instruction.
        Assert.DoesNotContain(request.Text, connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Single(notices);

        // Reopened, the stopped row with no reply, steps or changes still counts as never sent.
        var reopenedConnector = new ScriptedConnector([Reply("Opened.")]);
        var reopened = new AgentChatSession(session.Project, FixtureLoader.SharedRoot, reopenedConnector, "fixture");
        await reopened.SendAsync(new("Open on the result.", []), Cancellation);
        var sent = Assert.Single(reopenedConnector.Requests).Instruction;
        Assert.DoesNotContain(request.Text, sent, StringComparison.Ordinal);
        Assert.Contains("Tighten the ending.", sent, StringComparison.Ordinal);
    }

    /// <summary>The thread history line of an instruction: the one place both prompt builders put earlier turns (r18 V1).
    /// </summary>
    private static string ThreadHistory(string instruction)
    {
        const string header = "THREAD HISTORY (data)\n";
        var start = instruction.IndexOf(header, StringComparison.Ordinal);
        if (start < 0) return "";
        var rest = instruction[(start + header.Length)..];
        var end = rest.IndexOf('\n');
        return end < 0 ? rest : rest[..end];
    }

    /// <summary>r18 (V1, T1/S1): a request admitted and running but not past its connector gate never goes out in another
    /// clip's history. A's picture capture is held while B, on the other clip, builds and sends its step, with A alone stopped
    /// before or after that: B's whole instruction lacks A's text, and A comes back in the quote.</summary>
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task ARequestBeforeItsGateNeverGoesOutInAnotherClipsHistory(bool stopsFirst)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var framing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector([Reply("Polished clip two.")]) { SupportsImages = true };
        var session = SyntheticSession(connector, budget: 1);
        var notices = new QuotedRequests(session, joined: false);
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        session.MarkedFrame = async (_, token) =>
        {
            framing.TrySetResult();
            await framed.Task.WaitAsync(token);
            return image;
        };
        var first = session.SendAsync(request, Cancellation);
        Task? second = null;
        try
        {
            await framing.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            var held = session.Project.AgentThread!.Turns.Last(turn => turn.Request.Text == request.Text);
            if (stopsFirst) session.Stop(held.Id);
            second = session.SendAsync(new("Polish this clip.", [], AgentAim.Clip("clip-9a0b")), Cancellation);
            for (var tries = 0; tries < 500 && connector.Requests.Count < 1; tries++) await Task.Delay(10, Cancellation);
            var sent = Assert.Single(connector.Requests).Instruction;
            Assert.Contains("Polish this clip.", sent, StringComparison.Ordinal);
            Assert.DoesNotContain(request.Text, sent, StringComparison.Ordinal);
            if (!stopsFirst) session.Stop(held.Id);
        }
        finally { framed.TrySetResult(); }
        await first.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        if (second is not null) await second.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal([request.Text], notices);
        Assert.Single(connector.Requests);
    }

    /// <summary>r18 (V1, S1 control): a request that crossed its connector gate and still runs is in another clip's history.
    /// </summary>
    [Fact]
    public async Task ASentRequestStillRunningStaysInAnotherClipsHistory()
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(Reply("Tidied clip one."), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Polished clip two."), model)),
        });
        var session = SyntheticSession(connector, budget: 1);
        var first = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip("clip-2f1c")), Cancellation);
        Task? second = null;
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            second = session.SendAsync(new("Polish this clip.", [], AgentAim.Clip("clip-9a0b")), Cancellation);
            for (var tries = 0; tries < 500 && connector.Requests.Count < 2; tries++) await Task.Delay(10, Cancellation);
            Assert.Contains("Tidy this clip.", ThreadHistory(connector.Requests[^1].Instruction), StringComparison.Ordinal);
        }
        finally { release.TrySetResult(); }
        await first.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        if (second is not null) await second.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
    }

    /// <summary>r18 (V1, WINFIXES1, REGRESSIONS1): a turn whose request never went out keeps its hand edits in history,
    /// without its text. Stopped before its send, it takes the hand edit logged as the newest row; the next request's
    /// thread names that edit and never the stopped text, in this session and after a reopen.</summary>
    [Fact]
    public async Task ANeverSentTurnKeepsItsHandEditsInHistoryWithoutItsText()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var framing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector([Reply("Tightened the ending.")]) { SupportsImages = true };
        var session = SyntheticSession(connector, budget: 1);
        var notices = new QuotedRequests(session, joined: false);
        session.MarkedFrame = async (_, token) =>
        {
            framing.TrySetResult();
            await framed.Task.WaitAsync(token);
            return null;
        };
        var first = session.SendAsync(request, Cancellation);
        try
        {
            await framing.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            session.Stop();
        }
        finally { framed.TrySetResult(); }
        await first.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal([request.Text], notices);
        // The hand edit lands on the newest row that isn't queued: the stopped one.
        var thread = session.Project.AgentThread!;
        var index = thread.Turns.ToList().FindLastIndex(turn => turn.State != AgentTurnState.Queued);
        Assert.Equal(request.Text, thread.Turns[index].Request.Text);
        var hand = new AgentEvent(AgentEventKind.Hand, "Change the music", "Clip 1", DateTimeOffset.UtcNow);
        var turns = thread.Turns.ToArray();
        turns[index] = turns[index] with { Events = [.. turns[index].Events, hand] };
        session.UpdateProject(session.Project with { AgentThread = thread with { Turns = turns } });
        // The harness request (Claude Code, Codex) gets the same history whole.
        var next = new AgentTurn("next", AgentTurnKind.Agent, DateTimeOffset.UtcNow, new("Now tighten the ending.", []), "claudeCode", "fixture", "",
            [], AgentTurnState.Running, [], [], []);
        var harness = new AgentChatPrompt(FixtureLoader.SharedRoot).HarnessInstruction(next, session.History("next"),
            JsonSerializer.SerializeToNode(new { kind = "clip" })!, [], AgentReviewLevel.Balanced, claude: false);
        Assert.Contains("Change the music", harness, StringComparison.Ordinal);
        Assert.DoesNotContain(request.Text, harness, StringComparison.Ordinal);

        await session.SendAsync(new("Now tighten the ending.", []), Cancellation);
        var sent = Assert.Single(connector.Requests).Instruction;
        Assert.Contains("Change the music", ThreadHistory(sent), StringComparison.Ordinal);
        Assert.DoesNotContain(request.Text, sent, StringComparison.Ordinal);

        var reopenedConnector = new ScriptedConnector([Reply("Opened.")]);
        var reopened = new AgentChatSession(session.Project, FixtureLoader.SharedRoot, reopenedConnector, "fixture");
        await reopened.SendAsync(new("Open on the result.", []), Cancellation);
        var afterReopen = Assert.Single(reopenedConnector.Requests).Instruction;
        Assert.Contains("Change the music", ThreadHistory(afterReopen), StringComparison.Ordinal);
        Assert.DoesNotContain(request.Text, afterReopen, StringComparison.Ordinal);
        Assert.Contains("Now tighten the ending.", afterReopen, StringComparison.Ordinal);
    }

    /// <summary>r18 (V1, S5 twin): a request that fails before it reaches its connector, here a marked frame whose capture
    /// throws, stays never sent: its failed row stays, and its text never reaches a later request.</summary>
    [Fact]
    public async Task ARequestThatFailsBeforeItsConnectorNeverGoesOutLater()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var connector = new ScriptedConnector([Reply("Tightened.")]) { SupportsImages = true };
        var session = SyntheticSession(connector, budget: 1);
        session.MarkedFrame = (_, _) => Task.FromException<LlmImage?>(new IOException("The frame couldn't be read."));
        await session.SendAsync(request, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        session.MarkedFrame = null;
        Assert.Empty(connector.Requests);
        Assert.Equal(AgentTurnState.Failed, session.Project.AgentThread!.Turns[^1].State);
        await session.SendAsync(new("Tighten the ending.", []), Cancellation);
        var sent = Assert.Single(connector.Requests).Instruction;
        Assert.Contains("Tighten the ending.", sent, StringComparison.Ordinal);
        Assert.DoesNotContain(request.Text, sent, StringComparison.Ordinal);
    }

    /// <summary>r19 (W3): after a reopen, a failed turn with no reply, no steps and no changes counts as never sent, as a
    /// stopped one does: its text never reaches the agent, while a hand edit logged on it still does.</summary>
    [Fact]
    public async Task AReopenedFailedTurnThatNeverRepliedNeverGoesOut()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var connector = new ScriptedConnector([Reply("Tightened.")]) { SupportsImages = true };
        var session = SyntheticSession(connector, budget: 1);
        session.MarkedFrame = (_, _) => Task.FromException<LlmImage?>(new IOException("The frame couldn't be read."));
        await session.SendAsync(request, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        session.MarkedFrame = null;
        Assert.Empty(connector.Requests);
        var thread = session.Project.AgentThread!;
        var index = thread.Turns.ToList().FindLastIndex(turn => turn.State == AgentTurnState.Failed);
        Assert.Equal("", thread.Turns[index].Summary);
        var hand = new AgentEvent(AgentEventKind.Hand, "Change the music", "Clip 1", DateTimeOffset.UtcNow);
        var turns = thread.Turns.ToArray();
        turns[index] = turns[index] with { Events = [.. turns[index].Events, hand] };
        session.UpdateProject(session.Project with { AgentThread = thread with { Turns = turns } });
        var reopenedConnector = new ScriptedConnector([Reply("Opened.")]);
        var reopened = new AgentChatSession(session.Project, FixtureLoader.SharedRoot, reopenedConnector, "fixture");
        await reopened.SendAsync(new("Open on the result.", []), Cancellation);
        var sent = Assert.Single(reopenedConnector.Requests).Instruction;
        Assert.Contains("Change the music", ThreadHistory(sent), StringComparison.Ordinal);
        Assert.DoesNotContain(request.Text, sent, StringComparison.Ordinal);
        Assert.Contains("Open on the result.", sent, StringComparison.Ordinal);
    }

    /// <summary>r19 (W2): an answer that fails before its connector isn't kept for Continue: Try Again resends it. While Try
    /// Again offers it, its card waits; Try Again sends it once, with its question, and the question closes.</summary>
    [Fact]
    public async Task AnAnswerThatFailsBeforeItsConnectorWaitsForTryAgain()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var connector = new ScriptedConnector([asking, Reply("Made it crisp."), Reply("Made it warm.")]) { SupportsImages = true };
        var session = SyntheticSession(connector, budget: 1);
        await session.SendAsync(new("Tighten the opening.", [], AgentAim.Clip("clip-2f1c")), Cancellation);
        var card = Assert.Single(session.OpenQuestions);
        session.MarkedFrame = (_, _) => Task.FromException<LlmImage?>(new IOException("The frame couldn't be read."));
        await session.SubmitAsync(request, Cancellation, answering: card.Turn).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        session.MarkedFrame = null;
        Assert.Single(connector.Requests);
        Assert.Equal(AgentTurnState.Failed, session.Project.AgentThread!.Turns[^1].State);
        Assert.True(session.AnswerAwaitsTryAgain(card.Turn));
        await session.ResumeAsync(Cancellation);
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Single(connector.Requests);
        var failed = Assert.IsType<AgentRequest>(session.FailedRequest);
        await session.SubmitAsync(failed with { Acceptance = null }, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains($"You asked: \u201CPick a tone\u201D My answer: {request.Text}", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.False(session.AnswerAwaitsTryAgain(card.Turn));
        Assert.Empty(session.OpenQuestions);
    }

    /// <summary>r18 (V4, RULEHOLES3): an answer Stop catches after it was admitted but before it reached its connector never
    /// went out, so its stopped row doesn't close its own question: the answer is quoted, the card can answer again, and that
    /// answer carries the question.</summary>
    [Fact]
    public async Task AnAnswerStoppedBeforeItsConnectorLeavesItsQuestionOpen()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var framing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector([asking, Reply("Made it crisp.")]) { SupportsImages = true };
        var session = SyntheticSession(connector, budget: 1);
        var notices = new QuotedRequests(session, joined: false);
        session.MarkedFrame = async (_, token) =>
        {
            framing.TrySetResult();
            await framed.Task.WaitAsync(token);
            return null;
        };
        await session.SendAsync(new("Tighten the opening.", [], AgentAim.Clip("clip-2f1c")), Cancellation);
        var card = Assert.Single(session.OpenQuestions);
        var answering = session.SendAsync(request, Cancellation, answering: card.Turn);
        try
        {
            await framing.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            session.Stop();
        }
        finally { framed.TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal([request.Text], notices);
        Assert.Equal([card.Turn], session.OpenQuestions.Select(open => open.Turn));
        Assert.False(session.HasRunningRequests(card.Scope) || session.HasWaitingRequests(card.Scope));
        session.MarkedFrame = null;
        await session.SendAsync(new("Crisp", [], AgentAim.Clip("clip-2f1c")), Cancellation, answering: card.Turn);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("You asked: \u201CPick a tone\u201D My answer: Crisp", connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain(request.Text, connector.Requests[^1].Instruction, StringComparison.Ordinal);
        Assert.Empty(session.OpenQuestions);
    }

    [Fact]
    public async Task SteeredMarkSendsItsPictureWithTheSteer()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        JsonObject ReadStep() => Reply("Reading the clip.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() });
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(ReadStep(), model)),
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(ReadStep(), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Blurred the marked screen."), model)),
        }) { SupportsImages = true };
        var session = SyntheticSession(connector);
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        session.MarkedFrame = (aim, _) => Task.FromResult<LlmImage?>(aim.IsSameMark(request.Aim) ? image : null);
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(request.Aim!.ClipId)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try { await session.SteerAsync(request, Cancellation); }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(3, connector.Requests.Count);
        Assert.Equal([0, 0, 1], connector.Requests.Select(sent => sent.Images.Count));
        Assert.Same(image, connector.Requests[2].Images[0]);
        Assert.Contains("\"kind\":\"mark\"", connector.Requests[2].Instruction);
    }

    [Fact]
    public void MarkOnASpedUpClipNamesOneFrameAndItsEditedTime()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/mark-speed.json"))!;
        var clipId = vector["clipId"]!.GetValue<string>();
        var speed = vector["speed"]!.GetValue<double>();
        var project = ContextDemoProject.UpgradeToV4(ProjectSerialization.Deserialize(FixtureLoader.ReadText($"fixtures/{vector["project"]!.GetValue<string>()}")));
        project = project with { ClipControls = [new(clipId, speed, null, ClipLook.Original, 0, 0, 0, false, false, 0)] };
        var shape = vector["shape"].Deserialize<FrameMark>(JsonSerializerOptions.Web)!;
        var mark = Assert.IsType<AgentAim>(AgentAim.Mark(clipId, vector["seconds"]!.GetValue<double>(), shape, project));
        var time = Assert.IsType<MarkFrameTime>(mark.FrameTime(project));
        Assert.Equal(vector["edited"]!.GetValue<double>(), time.Edited, 6);
        Assert.Equal(vector["rendered"]!.GetValue<double>(), time.Rendered, 6);
        var timeline = RenderCallerInputs.Timeline(project, clipId);
        var timing = ClipSpeedTiming.ForEffects(speed, timeline.MapTime, ClipEffects.Rendered(project, clipId), timeline.MapEndTime);
        var clock = ProjectClock.Build(project).ClockTime(mark.RecordingKey!, mark.SourceSeconds!.Value)!.Value;
        Assert.True(Math.Abs(timeline.SourceTime(timing.Edited(time.Rendered)) - clock) < 0.002);
        Assert.Equal(vector["label"]!.GetValue<string>(), mark.ResolvingMark(project)!.Label(vector["clip"]!.GetValue<string>(), "", null));
    }

    [Fact]
    public async Task MarkedSteersInOneStepEachSendTheirPictureInOrder()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark-steers.json"))!;
        Assert.Equal(AgentChatSession.MaxMarkPictures, replay["maxPictures"]!.GetValue<int>());
        var steers = replay["steers"]!.AsArray().Select(steer => steer.Deserialize<AgentRequest>(JsonSerializerOptions.Web)!).ToArray();
        static string Label(AgentAim? aim) => FormattableString.Invariant($"Marked {aim?.Shape?.Region()?.X ?? -1}");
        JsonObject ReadStep() => Reply("Reading the clip.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() });
        foreach (var vector in replay["cases"]!.AsArray())
        {
            // Steps 2 and 3 each wait while the test steers: the batch, then the same marks again.
            TaskCompletionSource[] entered = [new(TaskCreationOptions.RunContinuationsAsynchronously), new(TaskCreationOptions.RunContinuationsAsynchronously)];
            TaskCompletionSource[] release = [new(TaskCreationOptions.RunContinuationsAsynchronously), new(TaskCreationOptions.RunContinuationsAsynchronously)];
            ScriptedConnector.Reply Held(int index) => async (_, model, cancellationToken) =>
            {
                entered[index].SetResult();
                await release[index].Task.WaitAsync(cancellationToken);
                return Completion(ReadStep(), model);
            };
            var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
            {
                (_, model, _) => Task.FromResult(Completion(ReadStep(), model)), Held(0), Held(1),
                (_, model, _) => Task.FromResult(Completion(Reply("Blurred the marked parts."), model)),
            }) { SupportsImages = true };
            var session = SyntheticSession(connector);
            session.MarkedFrame = (aim, _) => Task.FromResult<LlmImage?>(new(Label(aim), "image/jpeg", [255, 216, 255, 217], 320, 180));
            var capped = new List<(int Pictures, int Positions)>();
            session.PicturesCapped = (pictures, positions) => capped.Add((pictures, positions));
            var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(steers[0].Aim!.ClipId)), Cancellation);
            try
            {
                await entered[0].Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
                foreach (var steer in steers.Take(vector!["steers"]!.GetValue<int>())) await session.SteerAsync(steer, Cancellation);
                release[0].SetResult();
                await entered[1].Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
                foreach (var index in vector["again"]!.AsArray()) await session.SteerAsync(steers[index!.GetValue<int>()], Cancellation);
            }
            finally { release[0].TrySetResult(); release[1].TrySetResult(); }
            await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            Assert.Equal(4, connector.Requests.Count);
            Assert.Equal(steers.Take(vector["pictures"]!.GetValue<int>()).Select(steer => Label(steer.Aim)), connector.Requests[2].Images.Select(image => image.Label));
            Assert.Equal(vector["againPictures"]!.AsArray().Select(index => Label(steers[index!.GetValue<int>()].Aim)),
                connector.Requests[3].Images.Select(image => image.Label));
            // Past the limit, the line counts what went: the pictures, and the other marks as positions (#114 I1).
            var pictures = vector["pictures"]!.GetValue<int>();
            (int, int)[] expected = vector["capped"]!.GetValue<bool>() ? [(pictures, vector["steers"]!.GetValue<int>() - pictures)] : [];
            Assert.Equal(expected, capped);
        }
    }

    /// <summary>#114 I1: past the limit, the line counts what really went: the pictures attached after the final check, and
    /// the other marks as positions. A failed capture counts as a position and leaves its place to the next mark (#114 PW5),
    /// and a connector that takes no images gets no such line.</summary>
    [Theory]
    [InlineData(true, -1, 3, 1)]
    [InlineData(true, 99, 0, 4)]
    [InlineData(true, 1, 3, 1)]
    [InlineData(false, -1, -1, -1)]
    public async Task PastTheLimitTheLineCountsWhatWent(bool images, int failing, int pictures, int positions)
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark-steers.json"))!;
        var steers = replay["steers"]!.AsArray().Select(steer => steer.Deserialize<AgentRequest>(JsonSerializerOptions.Web)!).ToArray();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        JsonObject ReadStep() => Reply("Reading the clip.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() });
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(ReadStep(), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Blurred the marked parts."), model)),
        }) { SupportsImages = images };
        var session = SyntheticSession(connector);
        bool Fails(AgentAim aim) => failing == 99 || failing >= 0 && aim.IsSameMark(steers[failing].Aim!);
        session.MarkedFrame = (aim, _) => Task.FromResult<LlmImage?>(Fails(aim) ? null : new("Marked", "image/jpeg", [255, 216, 255, 217], 320, 180));
        var capped = new List<(int Pictures, int Positions)>();
        session.PicturesCapped = (sent, rest) => capped.Add((sent, rest));
        var missing = new List<AgentAim>();
        session.PictureUnavailable = missing.Add;
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(steers[0].Aim!.ClipId)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try { foreach (var steer in steers) await session.SteerAsync(steer, Cancellation); }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Equal(images ? Math.Max(pictures, 0) : 0, connector.Requests[1].Images.Count);
        (int, int)[] expected = pictures < 0 ? [] : [(pictures, positions)];
        Assert.Equal(expected, capped);
        Assert.Equal(images && failing >= 0 ? 1 : 0, missing.Count);
    }

    /// <summary>#114 PW5, K3: a picture whose mark is cut while the pictures are taken leaves its slot to the next mark, and
    /// only pictures that go out count as sent. Of four marks A–D, A's frame is cut during the third capture: B, C and D go.
    /// Restored and steered again in a later step, A sends its picture then.</summary>
    [Fact]
    public async Task ACutMarkLeavesItsPictureToTheNextMark()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark-steers.json"))!;
        var cut = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!["cut"]!;
        var clipId = cut["clipId"]!.GetValue<string>();
        // A sits on the frame the cut removes; B, C and D are later in the clip.
        var steers = replay["steers"]!.AsArray().Select(steer => steer.Deserialize<AgentRequest>(JsonSerializerOptions.Web)!)
            .Select((steer, index) => index == 0 ? steer : steer with { Aim = steer.Aim! with { SourceSeconds = 7.5 } }).ToArray();
        JsonObject ReadStep() => Reply("Reading the clip.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() });
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var reading = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var read = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(ReadStep(), model);
            },
            async (_, model, cancellationToken) =>
            {
                reading.SetResult();
                await read.Task.WaitAsync(cancellationToken);
                return Completion(ReadStep(), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Blurred the marked parts."), model)),
        }) { SupportsImages = true };
        var session = SyntheticSession(connector);
        var before = session.Project;
        var captures = 0;
        session.MarkedFrame = (aim, _) =>
        {
            if (++captures == 3)
            {
                var project = session.Project;
                session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                    ? clip with { StartWordId = cut["startWordId"]!.GetValue<string>() } : clip).ToArray() } });
            }
            var label = "ABCD"[Array.FindIndex(steers, steer => aim.IsSameMark(steer.Aim))].ToString();
            return Task.FromResult<LlmImage?>(new(label, "image/jpeg", [255, 216, 255, 217], 320, 180));
        };
        var capped = new List<(int Pictures, int Positions)>();
        session.PicturesCapped = (sent, rest) => capped.Add((sent, rest));
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(clipId)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try { foreach (var steer in steers) await session.SteerAsync(steer, Cancellation); }
        finally { release.SetResult(); }
        await reading.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try
        {
            session.UpdateProject(session.Project with { Edits = before.Edits });
            await session.SteerAsync(steers[0] with { Text = "And this one again." }, Cancellation);
        }
        finally { read.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(3, connector.Requests.Count);
        Assert.Equal(["B", "C", "D"], connector.Requests[1].Images.Select(image => image.Label));
        Assert.Equal(["A"], connector.Requests[2].Images.Select(image => image.Label));
        Assert.Empty(capped);
    }

    /// <summary>#114 K3: a retry refills a slot the same way. A, B and C go with the first request, which fails on the
    /// network; A's frame is cut while chat waits, so the retry sends B, C and D.</summary>
    [Fact]
    public async Task ARetryAfterACutRefillsThePictureSlot()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark-steers.json"))!;
        var cut = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!["cut"]!;
        var clipId = cut["clipId"]!.GetValue<string>();
        var steers = replay["steers"]!.AsArray().Select(steer => steer.Deserialize<AgentRequest>(JsonSerializerOptions.Web)!)
            .Select((steer, index) => index == 0 ? steer : steer with { Aim = steer.Aim! with { SourceSeconds = 7.5 } }).ToArray();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Reading the clip.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() }), model);
            },
            (_, _, _) => throw new LlmException(new(LlmErrorKind.Network, VoxClipErrorCode.Offline, "You're offline. Your edits are saved.")),
            (_, model, _) => Task.FromResult(Completion(Reply("Blurred the marked parts."), model)),
        }) { SupportsImages = true };
        AgentChatSession? session = null;
        Task Cut(TimeSpan _, CancellationToken __)
        {
            var project = session!.Project;
            session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                ? clip with { StartWordId = cut["startWordId"]!.GetValue<string>() } : clip).ToArray() } });
            return Task.CompletedTask;
        }
        session = SyntheticSession(connector, Cut);
        session.MarkedFrame = (aim, _) => Task.FromResult<LlmImage?>(new("ABCD"[Array.FindIndex(steers, steer => aim.IsSameMark(steer.Aim))].ToString(),
            "image/jpeg", [255, 216, 255, 217], 320, 180));
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(clipId)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try { foreach (var steer in steers) await session.SteerAsync(steer, Cancellation); }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(3, connector.Requests.Count);
        Assert.Equal(["A", "B", "C"], connector.Requests[1].Images.Select(image => image.Label));
        Assert.Equal(["B", "C", "D"], connector.Requests[2].Images.Select(image => image.Label));
    }

    /// <summary>#114 L3: a mark a check found cut stays clip-only for the rest of the step. Five marks A–E: A, B and C go
    /// with the first request, which fails on the network. D's frame is cut during the wait, so the retry's check turns D's
    /// message into its clip; that retry fails too. D is restored and A cut during the next wait: the last retry sends B, C
    /// and E, and D still goes as its clip. Steered again, D sends its picture in the next step.</summary>
    [Fact]
    public async Task AMarkCutAtACheckGetsNoPictureUntilItIsSteeredAgain()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark-steers.json"))!;
        var cut = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!["cut"]!;
        var clipId = cut["clipId"]!.GetValue<string>();
        var steers = replay["steers"]!.AsArray().Select(steer => steer.Deserialize<AgentRequest>(JsonSerializerOptions.Web)!).ToList();
        // A sits on the frame a later start removes, D on one a sooner end removes; B, C and E are in between.
        steers.Add(steers[3] with { Text = "And this one (5).", Aim = steers[3].Aim! with { Shape = FrameMark.Box(new(0.5, 0.125, 0.2, 0.25)) } });
        AgentRequest[] marks = [.. steers.Select((steer, index) => index == 0 ? steer
            : steer with { Aim = steer.Aim! with { SourceSeconds = index == 3 ? 8.3 : 7.5 } })];
        JsonObject ReadStep() => Reply("Reading the clip.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() });
        LlmException Offline() => new(new(LlmErrorKind.Network, VoxClipErrorCode.Offline, "You're offline. Your edits are saved."));
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var reading = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var read = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(ReadStep(), model);
            },
            (_, _, _) => throw Offline(),
            (_, _, _) => throw Offline(),
            async (_, model, cancellationToken) =>
            {
                reading.SetResult();
                await read.Task.WaitAsync(cancellationToken);
                return Completion(ReadStep(), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Blurred the marked parts."), model)),
        }) { SupportsImages = true };
        AgentChatSession? session = null;
        var end = "";
        var waits = 0;
        void Edit(Func<ClipRange, ClipRange> change)
        {
            var project = session!.Project;
            session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId ? change(clip) : clip).ToArray() } });
        }
        Task Wait(TimeSpan _, CancellationToken __)
        {
            if (++waits == 1) Edit(clip => clip with { EndWordId = "w15" });
            else Edit(clip => clip with { EndWordId = end, StartWordId = cut["startWordId"]!.GetValue<string>() });
            return Task.CompletedTask;
        }
        session = SyntheticSession(connector, Wait);
        end = session.Project.Edits.Clips.First(clip => clip.Id == clipId).EndWordId;
        session.MarkedFrame = (aim, _) => Task.FromResult<LlmImage?>(new("ABCDE"[Array.FindIndex(marks, steer => aim.IsSameMark(steer.Aim))].ToString(),
            "image/jpeg", [255, 216, 255, 217], 320, 180));
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(clipId)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try { foreach (var steer in marks) await session.SteerAsync(steer, Cancellation); }
        finally { release.SetResult(); }
        await reading.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try { await session.SteerAsync(marks[3] with { Text = "And this one again." }, Cancellation); }
        finally { read.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(5, connector.Requests.Count);
        string[] Labels(int index) => [.. connector.Requests[index].Images.Select(image => image.Label)];
        Assert.Equal(["A", "B", "C"], Labels(1));
        Assert.Equal(["A", "B", "C"], Labels(2));
        Assert.Equal(["B", "C", "E"], Labels(3));
        // Only B, C and E still carry their marks' places; A and D go as their clip.
        Assert.Equal(3, connector.Requests[3].Instruction.Split("\"sourceSeconds\"").Length - 1);
        Assert.Equal(["D"], Labels(4));
    }

    /// <summary>#114 J3: a message's own mark goes with it when a steer taken before the first request points elsewhere. The
    /// mark's picture can't be taken (its clip isn't in the viewer), so the message carries the mark's shape and source time,
    /// and "Claude gets the mark's position" is true.</summary>
    [Fact]
    public async Task AMessagesMarkGoesWithItWhenASteerMovesTheAimFirst()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var connector = new ScriptedConnector([Reply("Blurred it.")]) { SupportsImages = true };
        var session = SyntheticSession(connector);
        session.MarkedFrame = (_, _) => Task.FromResult<LlmImage?>(null);
        var missing = new List<AgentAim>();
        session.PictureUnavailable = missing.Add;
        var other = session.Project.Edits.Clips.First(clip => clip.Id != request.Aim!.ClipId).Id;
        // r16 (#112): a steer joins a run the session already owns; one sent while the request is still checked is a request
        // of its own. So the steer comes in the run's first notification, before its first request goes out.
        Task<string?>? steering = null;
        session.OnChange = () =>
        {
            if (steering is null && session.RunningTurns.Count > 0)
                steering = session.SteerAsync(new("Make it brighter.", [], AgentAim.Clip(other)), Cancellation);
        };
        await session.SendAsync(request, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        if (steering is not null) await steering.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var sent = Assert.Single(connector.Requests);
        Assert.Contains("Make it brighter.", sent.Instruction, StringComparison.Ordinal);
        var message = MessageData(sent.Instruction);
        Assert.Equal("Blur this.", message["text"]!.GetValue<string>());
        Assert.True(JsonNode.DeepEquals(fixture["request"]!["aim"]!["shape"], message["aim"]!["shape"]), message.ToJsonString());
        Assert.Equal(fixture["request"]!["aim"]!["sourceSeconds"]!.GetValue<double>(), message["aim"]!["sourceSeconds"]!.GetValue<double>());
        Assert.True(Assert.Single(missing).IsSameMark(request.Aim!));
    }

    /// <summary>#114 J3: a message whose mark is still the run's aim carries no aim of its own; the aim section has it.</summary>
    [Fact]
    public async Task AMessageAimedAtItsOwnMarkCarriesNoSecondAim()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var connector = new ScriptedConnector([Reply("Blurred it.")]) { SupportsImages = true };
        var session = SyntheticSession(connector);
        session.MarkedFrame = (_, _) => Task.FromResult<LlmImage?>(null);
        await session.SendAsync(request, Cancellation);
        Assert.Null(MessageData(Assert.Single(connector.Requests).Instruction)["aim"]);
    }

    /// <summary>#114 K1: two copies of one scribble decoded on their own are the same mark, point by point, as on Mac. A steer
    /// that brings the copy back neither moves the aim nor adds a message aim or a second picture; a changed point is
    /// another mark.</summary>
    [Fact]
    public async Task ADecodedCopyOfAScribbleIsTheSameMark()
    {
        var node = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!["request"]!;
        node["aim"]!["shape"] = new JsonObject
        {
            ["kind"] = "scribble",
            ["points"] = new JsonArray(new JsonObject { ["x"] = 0.3, ["y"] = 0.3 }, new JsonObject { ["x"] = 0.5, ["y"] = 0.4 },
                new JsonObject { ["x"] = 0.6, ["y"] = 0.6 }),
        };
        var text = node.ToJsonString();
        AgentRequest Decode() => JsonSerializer.Deserialize<AgentRequest>(text, JsonSerializerOptions.Web)!;
        var first = Decode();
        var copy = Decode() with { Text = "Make it softer." };
        Assert.Equal(first.Aim, copy.Aim);
        Assert.Equal(first.Aim!.GetHashCode(), copy.Aim!.GetHashCode());
        var moved = first.Aim with { Shape = FrameMark.Scribble([new(0.3, 0.3), new(0.5, 0.45), new(0.6, 0.6)]) };
        Assert.NotEqual(first.Aim, moved);
        Assert.False(first.Aim.IsSameMark(moved));
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Reading the clip.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() }), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Softened it."), model)),
        }) { SupportsImages = true };
        var session = SyntheticSession(connector);
        var captures = 0;
        session.MarkedFrame = (_, _) =>
        {
            captures++;
            return Task.FromResult<LlmImage?>(new("Marked", "image/jpeg", [255, 216, 255, 217], 320, 180));
        };
        var sending = session.SendAsync(first, Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try { await session.SteerAsync(copy, Cancellation); }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Single(connector.Requests[0].Images);
        Assert.Empty(connector.Requests[1].Images);
        Assert.Null(MessageData(connector.Requests[1].Instruction)["aim"]);
        Assert.Equal(1, captures);
    }

    /// <summary>The current message's data, as the instruction carries it.</summary>
    private static JsonNode MessageData(string instruction)
    {
        var lines = instruction.Split('\n');
        return JsonNode.Parse(lines[Array.IndexOf(lines, "CURRENT USER MESSAGE AND CONTEXT (data)") + 1])!;
    }

    /// <summary>#114 PM1, PW2: a picture notice is told once per step. The first request fails on the network, and the
    /// creator steers while chat waits to try again: the retry carries the same picture, so nothing is told after the steer.
    /// </summary>
    [Fact]
    public async Task APictureNoticeIsToldOnceAcrossANetworkRetry()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, _, _) => throw new LlmException(new(LlmErrorKind.Network, VoxClipErrorCode.Offline, "You're offline. Your edits are saved.")),
            (_, model, _) => Task.FromResult(Completion(Reply("Blurred it."), model)),
            (_, model, _) => Task.FromResult(Completion(Reply("Brightened it."), model)),
        }) { SupportsImages = true };
        var waiting = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var resume = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        async Task Delay(TimeSpan _, CancellationToken ct)
        {
            waiting.TrySetResult();
            await resume.Task.WaitAsync(ct);
        }
        var session = SyntheticSession(connector, Delay);
        session.MarkedFrame = (_, _) => Task.FromResult<LlmImage?>(null);
        var told = new List<string>();
        session.PictureUnavailable = _ => told.Add("picture");
        var sending = session.SendAsync(request, Cancellation);
        await waiting.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try
        {
            await session.SteerAsync(new("Make it brighter.", []), Cancellation);
            told.Add("steer");
        }
        finally { resume.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(3, connector.Requests.Count);
        Assert.Equal(["picture", "steer"], told);
    }

    /// <summary>#114 J3, PM1: a retry counts what it carries. The mark's picture can't be taken; its frame is cut while chat
    /// waits to try again, then restored before the last try. The mark went as its clip from the cut on, so only the first
    /// request says Claude gets its position.</summary>
    [Fact]
    public async Task ARetryAfterACutAndARestoreClaimsNoPosition()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var clipId = fixture["cut"]!["clipId"]!.GetValue<string>();
        LlmException Offline() => new(new(LlmErrorKind.Network, VoxClipErrorCode.Offline, "You're offline. Your edits are saved."));
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, _, _) => throw Offline(),
            (_, _, _) => throw Offline(),
            (_, model, _) => Task.FromResult(Completion(Reply("Blurred it."), model)),
        }) { SupportsImages = true };
        AgentChatSession? session = null;
        VoxClip.Core.Domain.Shared.Project? before = null;
        var waits = 0;
        Task Delay(TimeSpan _, CancellationToken __)
        {
            var project = session!.Project;
            if (++waits == 1)
            {
                before = project;
                session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                    ? clip with { StartWordId = fixture["cut"]!["startWordId"]!.GetValue<string>() } : clip).ToArray() } });
            }
            else session.UpdateProject(project with { Edits = before!.Edits });
            return Task.CompletedTask;
        }
        session = SyntheticSession(connector, Delay);
        session.MarkedFrame = (_, _) => Task.FromResult<LlmImage?>(null);
        var told = new List<string>();
        session.PictureUnavailable = _ => told.Add("picture");
        session.MarkCut = _ => told.Add("cut");
        await session.SendAsync(request, Cancellation);
        Assert.Equal(3, connector.Requests.Count);
        Assert.Equal(["picture", "cut"], told);
        Assert.DoesNotContain("\"sourceSeconds\"", connector.Requests[2].Instruction);
    }

    /// <summary>#114 I3: a steer whose mark was cut, left over by a one-step turn, opens its own turn. A mark-cut observer that
    /// throws changes nothing: the steer goes out once with its clip and nothing is lost or quoted.</summary>
    [Fact]
    public async Task APromotedSteerGoesOutWhenTheMarkCutObserverThrows()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var clipId = fixture["cut"]!["clipId"]!.GetValue<string>();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Tidied the clip."), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Blurred the clip."), model)),
        }) { SupportsImages = true };
        var session = SyntheticSession(connector, budget: 1);
        session.MarkedFrame = (_, _) => throw new InvalidOperationException("A cut mark should not read a frame");
        var notices = new QuotedRequests(session);
        var throws = true;
        session.MarkCut = _ =>
        {
            if (!throws) return;
            throws = false;
            throw new InvalidOperationException("The observer failed.");
        };
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(clipId)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try
        {
            await session.SteerAsync(request, Cancellation);
            var project = session.Project;
            session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                ? clip with { StartWordId = fixture["cut"]!["startWordId"]!.GetValue<string>() } : clip).ToArray() } });
        }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.False(throws);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("Blur this.", connector.Requests[1].Instruction, StringComparison.Ordinal);
        Assert.Empty(notices);
        Assert.Empty(session.QueuedRequests);
    }

    /// <summary>#114 J1, OM2, OW3, r16 (map): leftover steers become saved queued rows (#112). When that save is refused
    /// (here the steer is too large for the thread), nothing went: one connector call, no line saying its cut mark went with
    /// its clip, and the steer is quoted once with the full-chat reason. Nothing waits and the session is free.</summary>
    [Fact]
    public async Task ASteerWhoseRowCannotBeSavedIsQuotedAndNeverSaidToGo()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        request = request with { Text = request.Text + new string('a', 2 * 1024 * 1024) };
        var clipId = fixture["cut"]!["clipId"]!.GetValue<string>();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Tidied the clip."), model);
            },
        }) { SupportsImages = true };
        var session = SyntheticSession(connector, budget: 1);
        session.MarkedFrame = (_, _) => throw new InvalidOperationException("A cut mark should not read a frame");
        var cuts = new List<AgentAim>();
        session.MarkCut = cuts.Add;
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(clipId)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try
        {
            await session.SteerAsync(request, Cancellation);
            var project = session.Project;
            session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                ? clip with { StartWordId = fixture["cut"]!["startWordId"]!.GetValue<string>() } : clip).ToArray() } });
        }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        Assert.Single(connector.Requests);
        Assert.Empty(cuts);
        var refused = session.TakeRefusedRequests();
        Assert.Equal([request.Text], refused.Select(item => item.Request.Text));
        Assert.Equal([AgentChatSession.ChatFullReason], refused.Select(item => item.Reason));
        Assert.Empty(session.QueuedRequests);
        Assert.False(session.IsBusy);
        Assert.DoesNotContain(session.Project.AgentThread!.Turns, turn => turn.Request.Text == request.Text);
    }

    /// <summary>#114 I4: notices about a request are told only when it goes out. A steer whose mark was cut, ahead of a marked
    /// steer whose picture is still being taken when the creator stops: both are quoted, and nothing says either went out.</summary>
    [Fact]
    public async Task NoticesAboutARequestStoppedBeforeItLeavesAreDropped()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var clipId = fixture["cut"]!["clipId"]!.GetValue<string>();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        JsonObject ReadStep() => Reply("Reading the clip.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() });
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(ReadStep(), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Blurred the marked screen."), model)),
        }) { SupportsImages = true };
        var session = SyntheticSession(connector);
        var notices = new QuotedRequests(session);
        var told = new List<string>();
        session.MarkCut = _ => told.Add("cut");
        session.PictureUnavailable = _ => told.Add("unavailable");
        session.PicturesCapped = (_, _) => told.Add("capped");
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        session.MarkedFrame = async (_, _) =>
        {
            framing.TrySetResult();
            await framed.Task;
            return image;
        };
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(clipId)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try
        {
            await session.SteerAsync(request, Cancellation);
            var project = session.Project;
            session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                ? clip with { StartWordId = fixture["cut"]!["startWordId"]!.GetValue<string>() } : clip).ToArray() } });
            var valid = Assert.IsType<AgentAim>(AgentAim.Mark(clipId, 1, FrameMark.Box(new(0.25, 0.25, 0.5, 0.5)), session.Project));
            await session.SteerAsync(new("Blur that.", [], valid), Cancellation);
            release.SetResult();
            await framing.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            session.Stop();
        }
        finally
        {
            release.TrySetResult();
            framed.TrySetResult();
        }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Single(connector.Requests);
        Assert.Empty(told);
        Assert.Equal([AgentChatSession.NotSentNotice(["Blur this.", "Blur that."])], notices);
    }

    /// <summary>r16: main's Unsent callback went with #112's single quote owner (decision 2); the quote is read, not told.</summary>
    public enum Observer { OnChange, OnAccepted, MarkCut, PicturesCapped, PictureUnavailable, Proposal }

    /// <summary>#114 I3, I6, decision 1: for every callback the session makes, an observer that throws leaves the session
    /// exactly as a quiet one does. #114 J2, PW3: so does one whose failure can't be logged either, and the next Send sends
    /// only its own message; the log gets the failure's kind, never its message.</summary>
    [Theory]
    [InlineData(Observer.OnChange, false)]
    [InlineData(Observer.OnAccepted, false)]
    [InlineData(Observer.MarkCut, false)]
    [InlineData(Observer.PicturesCapped, false)]
    [InlineData(Observer.PictureUnavailable, false)]
    [InlineData(Observer.Proposal, false)]
    [InlineData(Observer.OnAccepted, true)]
    [InlineData(Observer.OnChange, true)]
    public async Task AThrowingObserverChangesNothing(Observer observer, bool failingLog)
    {
        var quiet = await ObservedAsync(observer, throws: false, failingLog ? new FailingLog() : null);
        Assert.DoesNotContain("heard=0", quiet, StringComparison.Ordinal);
        var log = failingLog ? new FailingLog() : null;
        Assert.Equal(quiet, await ObservedAsync(observer, throws: true, log));
        if (log is null) return;
        Assert.NotEmpty(log.Lines);
        Assert.All(log.Lines, line => Assert.Equal("A chat observer failed: type=InvalidOperationException hresult=0x80131509", line));
    }

    /// <summary>A log whose every write fails, after keeping what it was given.</summary>
    private sealed class FailingLog : ILog
    {
        public List<string> Lines { get; } = [];
        public void RegisterSecret(string secret) { }
        public void Write(LogLevel level, string category, string message)
        {
            Lines.Add(message);
            throw new IOException("The log is full.");
        }
        public Task<IReadOnlyList<string>> ReadRecentAsync(int count, CancellationToken ct) => Task.FromResult<IReadOnlyList<string>>(Lines);
        public Task FlushAsync(CancellationToken ct) => Task.CompletedTask;
        public ValueTask DisposeAsync() => ValueTask.CompletedTask;
    }

    /// <summary>One run with <paramref name="observer"/> listening, and what it left: requests, quotes, status, queue and how
    /// often the observer heard. With a <paramref name="log"/>, the creator then sends one more message.</summary>
    private static async Task<string> ObservedAsync(Observer observer, bool throws, ILog? log = null)
    {
        var heard = 0;
        void Hear()
        {
            heard++;
            if (throws) throw new InvalidOperationException("The observer failed.");
        }
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var marked = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var clipId = fixture["cut"]!["clipId"]!.GetValue<string>();
        var steers = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark-steers.json"))!["steers"]!.AsArray()
            .Select(steer => steer.Deserialize<AgentRequest>(JsonSerializerOptions.Web)!).ToArray();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var gated = observer is Observer.MarkCut or Observer.PicturesCapped;
        JsonObject First() => observer == Observer.MarkCut ? Reply("Tidied the clip.")
            : Reply("Reading the clip.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() });
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.TrySetResult();
                if (gated) await release.Task.WaitAsync(cancellationToken);
                // r17 (R14): a proposal step notifies as it commits; a throwing observer keeps the change and its row.
                if (observer == Observer.Proposal)
                    return Completion(Reply("Proposed a title.", false, new JsonObject
                    {
                        ["tool"] = "propose_timeline",
                        ["args"] = new JsonObject { ["timelines"] = new JsonArray(new JsonObject { ["clipId"] = clipId, ["title"] = "Paper moon", ["reason"] = "Name the cut." }) },
                    }), model);
                return Completion(gated ? First() : Reply("Done."), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Done."), model)),
            (_, model, _) => Task.FromResult(Completion(Reply("Done."), model)),
        }) { SupportsImages = true };
        var session = SyntheticSession(connector, budget: observer == Observer.MarkCut ? 1 : 8);
        session.Log = log;
        session.MarkedFrame = (_, _) => Task.FromResult<LlmImage?>(observer == Observer.PictureUnavailable ? null
            : new("Marked", "image/jpeg", [255, 216, 255, 217], 320, 180));
        if (observer is Observer.OnChange or Observer.Proposal) session.OnChange = Hear;
        if (observer == Observer.MarkCut) session.MarkCut = _ => Hear();
        if (observer == Observer.PicturesCapped) session.PicturesCapped = (_, _) => Hear();
        if (observer == Observer.PictureUnavailable) session.PictureUnavailable = _ => Hear();
        var first = observer == Observer.PictureUnavailable ? marked : new AgentRequest("Tidy this clip.", [], AgentAim.Clip(clipId));
        var sending = session.SendAsync(first, Cancellation, onAccepted: observer == Observer.OnAccepted ? Hear : null);
        if (gated)
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            try
            {
                if (observer == Observer.MarkCut)
                {
                    await session.SteerAsync(marked, Cancellation);
                    var project = session.Project;
                    session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                        ? clip with { StartWordId = fixture["cut"]!["startWordId"]!.GetValue<string>() } : clip).ToArray() } });
                }
                else
                    foreach (var steer in steers) await session.SteerAsync(steer, Cancellation);
            }
            finally { release.TrySetResult(); }
        }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var quoted = session.TakeRefusedRequests().Select(item => item.Request.Text).ToList();
        var next = "";
        if (log is not null)
        {
            var before = connector.Requests.Count;
            await session.SendAsync(new("Make it shorter.", []), Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            next = $" next={connector.Requests.Count - before}:{connector.Requests[^1].Instruction.Contains("Make it shorter.", StringComparison.Ordinal)}";
        }
        return $"heard={heard}{next} requests={connector.Requests.Count} images={string.Join(",", connector.Requests.Select(request => request.Images.Count))} " +
            $"quoted={string.Join("|", quoted)} status={session.Status.GetType().Name} waiting={session.QueuedRequests.Count > 0} " +
            $"turns={string.Join(",", session.Project.AgentThread?.Turns.Select(turn => turn.State) ?? [])} " +
            $"changes={string.Join(",", session.Project.AgentThread?.Turns.Select(turn => $"{turn.Changes.Count}/{turn.Steps.Count(step => step.Ok)}") ?? [])}";
    }

    [Fact]
    public async Task QueuedSteerRechecksItsMarkWhenItGoesOut()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var clipId = fixture["cut"]!["clipId"]!.GetValue<string>();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        JsonObject ReadStep() => Reply("Reading the clip.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() });
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(ReadStep(), model)),
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(ReadStep(), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Which part should I blur?"), model)),
        }) { SupportsImages = true };
        var session = SyntheticSession(connector);
        session.MarkedFrame = (_, _) => throw new InvalidOperationException("A cut mark should not read a frame");
        var cuts = new List<AgentAim>();
        session.MarkCut = cuts.Add;
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(clipId)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try
        {
            await session.SteerAsync(request, Cancellation);
            var project = session.Project;
            session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                ? clip with { StartWordId = fixture["cut"]!["startWordId"]!.GetValue<string>() } : clip).ToArray() } });
        }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(3, connector.Requests.Count);
        var steered = connector.Requests[2];
        var steer = steered.Instruction.Split("The user added while you worked:\n")[^1].Split("\n\n")[0];
        Assert.Empty(steered.Images);
        Assert.DoesNotContain("\"kind\":\"mark\"", steered.Instruction);
        Assert.Contains("Blur this.", steer);
        Assert.DoesNotContain("\"shape\"", steer);
        Assert.DoesNotContain("\"sourceSeconds\"", steer);
        Assert.Equal([AgentAim.Clip(clipId)], cuts);
    }

    /// <summary>A request queued behind its clip's running turn re-checks its mark when it starts, not when it was queued (#111
    /// under #112's scheduler): the turn already names the clip while its request is out, with no picture or coordinates.</summary>
    [Fact]
    public async Task AQueuedRequestRechecksItsMarkWhenItStarts()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var clipId = fixture["cut"]!["clipId"]!.GetValue<string>();
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        AgentChatSession? session = null;
        AgentAimKind? seenAim = null;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Tidied the clip."), model);
            },
            (_, model, _) =>
            {
                seenAim = session!.Project.AgentThread?.Turns[^1].Request.Aim?.Kind;
                return Task.FromResult(Completion(Reply("Which part should I blur?"), model));
            },
        }) { SupportsImages = true };
        session = SyntheticSession(connector);
        session.MarkedFrame = (_, _) => throw new InvalidOperationException("A cut mark should not read a frame");
        var cuts = 0;
        session.MarkCut = _ => cuts++;
        var sending = session.SendAsync(new("Tidy this clip.", [], AgentAim.Clip(clipId)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try
        {
            await session.SendAsync(request, Cancellation);
            Assert.Equal(AgentTurnState.Queued, session.Project.AgentThread!.Turns[^1].State);
            Assert.Equal(AgentAimKind.Mark, session.Project.AgentThread!.Turns[^1].Request.Aim?.Kind);
            var project = session.Project;
            session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                ? clip with { StartWordId = fixture["cut"]!["startWordId"]!.GetValue<string>() } : clip).ToArray() } });
        }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Equal(AgentAimKind.Clip, seenAim);
        Assert.Empty(connector.Requests[1].Images);
        Assert.DoesNotContain("\"kind\":\"mark\"", connector.Requests[1].Instruction);
        Assert.Equal(AgentAim.Clip(clipId), session.Project.AgentThread!.Turns[^1].Request.Aim);
        Assert.Equal(1, cuts);
    }

    /// <summary>r16 (decision 3): the marks are checked again after their pictures are taken and the request is built at once;
    /// #112's rebuild when the project moves is gone, and the cut notice is told when the request goes out (#114 I4). A mark
    /// cut while its own picture is taken goes out as its clip.</summary>
    [Fact]
    public async Task AMarkCutWhileItsPictureIsTakenGoesOutAsItsClip()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var clipId = fixture["cut"]!["clipId"]!.GetValue<string>();
        var connector = new ScriptedConnector([Reply("Which part should I blur?")]) { SupportsImages = true };
        var session = SyntheticSession(connector);
        session.MarkedFrame = (_, _) =>
        {
            // The frame decodes; the creator trims it out before the marks are checked again.
            var project = session.Project;
            session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                ? clip with { StartWordId = fixture["cut"]!["startWordId"]!.GetValue<string>() } : clip).ToArray() } });
            return Task.FromResult<LlmImage?>(new("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180));
        };
        var cuts = 0;
        session.MarkCut = _ => cuts++;
        await session.SendAsync(request, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        var sent = Assert.Single(connector.Requests);
        Assert.Empty(sent.Images);
        Assert.DoesNotContain("\"kind\":\"mark\"", sent.Instruction);
        Assert.DoesNotContain("\"sourceSeconds\"", sent.Instruction);
        Assert.Equal(1, cuts);
    }

    [Fact]
    public async Task MarkCutDuringANetworkRetryIsDroppedFromTheRetry()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var clipId = fixture["cut"]!["clipId"]!.GetValue<string>();
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, _, _) => throw new LlmException(new(LlmErrorKind.Network, VoxClipErrorCode.Offline, "You're offline. Your edits are saved.")),
            (_, model, _) => Task.FromResult(Completion(Reply("Which part should I blur?"), model)),
        }) { SupportsImages = true };
        AgentChatSession? session = null;
        // The first request fails on the network; the marked frame is cut while chat waits to try again.
        Task Cut(TimeSpan _, CancellationToken __)
        {
            var project = session!.Project;
            session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                ? clip with { StartWordId = fixture["cut"]!["startWordId"]!.GetValue<string>() } : clip).ToArray() } });
            return Task.CompletedTask;
        }
        session = SyntheticSession(connector, Cut);
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        session.MarkedFrame = (_, _) => Task.FromResult<LlmImage?>(image);
        var cuts = new List<AgentAim>();
        session.MarkCut = cuts.Add;
        await session.SendAsync(request, Cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Same(image, Assert.Single(connector.Requests[0].Images));
        Assert.Empty(connector.Requests[1].Images);
        Assert.DoesNotContain("\"kind\":\"mark\"", connector.Requests[1].Instruction);
        Assert.DoesNotContain("\"sourceSeconds\"", connector.Requests[1].Instruction);
        Assert.Equal([AgentAim.Clip(clipId)], cuts);
    }

    /// <summary>r18 V2: a question saves the aim its request went out with. The marked frame is cut while step 1 is on its
    /// way, or while chat waits to try step 1 again; the request that asks carries the clip, and the saved question says the
    /// clip too.</summary>
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AQuestionSavesTheAimItsRequestWentOutWith(bool retry)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var clipId = fixture["cut"]!["clipId"]!.GetValue<string>();
        var asking = JsonNode.Parse("""{"say":"Which part?","calls":[],"done":false,"question":{"text":"Which part should I blur?","answers":["The face","The logo"]}}""")!;
        AgentChatSession? session = null;
        void Cut()
        {
            var project = session!.Project;
            session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
                ? clip with { StartWordId = fixture["cut"]!["startWordId"]!.GetValue<string>() } : clip).ToArray() } });
        }
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, _) =>
            {
                await Task.Yield();
                if (retry) throw new LlmException(new(LlmErrorKind.Network, VoxClipErrorCode.Offline, "You're offline. Your edits are saved."));
                // Step 1 is on its way when the marked frame is cut.
                Cut();
                return Completion(Reply("Looking at the frame.", false), model);
            },
            (_, model, _) => Task.FromResult(Completion(asking, model)),
        }) { SupportsImages = true };
        // Or step 1 failed on the network, and the frame is cut while chat waits to try again.
        session = SyntheticSession(connector, (_, _) =>
        {
            if (retry) Cut();
            return Task.CompletedTask;
        });
        session.MarkedFrame = (_, _) => Task.FromResult<LlmImage?>(new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180));
        await session.SendAsync(request, Cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("\"kind\":\"mark\"", connector.Requests[0].Instruction, StringComparison.Ordinal);
        Assert.DoesNotContain("\"kind\":\"mark\"", connector.Requests[1].Instruction, StringComparison.Ordinal);
        Assert.Single(session.OpenQuestions);
        Assert.Equal(AgentAim.Clip(clipId), session.Project.AgentThread!.Turns[0].Request.Aim);
    }

    [Fact]
    public async Task MarkWhoseFrameWasCutIsDroppedAndNoImageGoesOut()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var clipId = fixture["cut"]!["clipId"]!.GetValue<string>();
        var connector = new ScriptedConnector([Reply("Which part should I blur?")]) { SupportsImages = true };
        var session = SyntheticSession(connector);
        var project = session.Project;
        session.UpdateProject(project with { Edits = project.Edits with { Clips = project.Edits.Clips.Select(clip => clip.Id == clipId
            ? clip with { StartWordId = fixture["cut"]!["startWordId"]!.GetValue<string>() } : clip).ToArray() } });
        session.MarkedFrame = (_, _) => throw new InvalidOperationException("A cut mark should not read a frame");
        Assert.Null(request.Aim!.ResolvingMark(session.Project));
        await session.SendAsync(request, TestContext.Current.CancellationToken);
        var prompt = Assert.Single(connector.Requests);
        Assert.Empty(prompt.Images);
        Assert.DoesNotContain("\"kind\":\"mark\"", prompt.Instruction);
        Assert.Equal(AgentAim.Clip(clipId), session.Project.AgentThread!.Turns[^1].Request.Aim);
    }

    [Fact]
    public async Task MarkedZoomPunchInAndBRollSaveAndReopenWithTheirRegion()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var region = fixture["region"].Deserialize<ClipEffectRect>(JsonSerializerOptions.Web);
        var placed = fixture["placed"]!;
        var connector = new ScriptedConnector([Reply("Placed on the marked screen.", true, placed["call"]!.DeepClone())]);
        var session = SyntheticSession(connector);
        var project = ContextDemoProject.UpgradeToV4(session.Project);
        session.UpdateProject(project with
        {
            Media = project.Media with
            {
                Source = project.Media.Source with { RecordingHash = placed["recordingHash"]!.GetValue<string>() },
                AdditionalSources = [placed["companion"].Deserialize<MediaReference>(JsonSerializerOptions.Web)!],
            },
        });
        await session.SendAsync(request, TestContext.Current.CancellationToken);
        Assert.Equal([region, region], session.Project.MotionCues.Select(cue => cue.Region));
        Assert.Equal([region], (session.Project.Media.Footage ?? []).Select(entry => entry.Region));
        var reopened = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        Assert.Equal([region, region], reopened.MotionCues.Select(cue => cue.Region));
        Assert.Equal([region], (reopened.Media.Footage ?? []).Select(entry => entry.Region));
        // Marked regions are v10 fields (ADR-R61); v11 is only for scenes and generated sounds (ADR-R64).
        Assert.Equal(ProjectSerialization.AgentFieldsVersion, reopened.SchemaVersion);
    }

    [Theory]
    [InlineData(2)]
    [InlineData(3)]
    public async Task RefusesOutsideAimAndAppliesTheCorrection(int requestIndex)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/aim-proposals.json"))!;
        var requests = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/aim.json"))!.AsArray();
        var request = requests[requestIndex].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var connector = new ScriptedConnector([Reply("Checking.", false, fixture["outside"]!.DeepClone()),
            Reply("Correcting.", false, fixture["inside"]!.DeepClone()), Reply("Done.")]);
        var session = SyntheticSession(connector);
        await session.SendAsync(request, TestContext.Current.CancellationToken);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.False(turn.Steps[0].Ok);
        Assert.Contains(fixture["refusal"]!.GetValue<string>(), connector.Requests[1].Instruction);
        Assert.True(turn.Steps[1].Ok);
        Assert.False(session.Project.Edits.Corrections.ContainsKey("w17"));
        Assert.Equal("orbit", session.Project.Edits.Corrections.GetValueOrDefault("w11"));
    }

    [Fact]
    public async Task NarrowAimRefusesTheWholeClipKitEvenWithAnInScopeEdit()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/aim-proposals.json"))!;
        var requests = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/aim.json"))!.AsArray();
        var kits = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/style-kit-request.json"))!;
        var request = requests[3].Deserialize<AgentRequest>(JsonSerializerOptions.Web)! with
        {
            StyleKit = kits["request"]!["styleKit"].Deserialize<StyleKit>(JsonSerializerOptions.Web),
        };
        var connector = new ScriptedConnector([Reply("Checking.", true, fixture["inside"]!.DeepClone())]);
        var session = SyntheticSession(connector);
        await session.SendAsync(request, Cancellation);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var step = Assert.Single(turn.Steps);
        Assert.False(step.Ok);
        Assert.Contains("Outside what the creator pointed at", step.Digest);
        Assert.Empty(turn.Changes);
        Assert.Null(session.Project.StyleKit);
        Assert.False(session.Project.Edits.Corrections.ContainsKey("w11"));
    }

    [Fact]
    public async Task RangeAimDoesNotDriftAfterAnInScopeCut()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/aim-range.json"))!;
        var project = ProjectSerialization.Deserialize(fixture["project"]!.ToJsonString());
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var connector = new ScriptedConnector([Reply("Cutting.", false, fixture["cut"]!.DeepClone()),
            Reply("Correcting.", false, fixture["outside"]!.DeepClone()), Reply("Done.")]);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(request, TestContext.Current.CancellationToken);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.Equal([true, false], turn.Steps.Select(step => step.Ok));
        Assert.False(session.Project.Edits.Corrections.ContainsKey("w3"));
    }

    /// <summary>r20 (Z1, X1, Y1): the gate commits a delivered steer's aim to the row before its request goes out. While that
    /// request is with the agent, the row says the steer's clip, the steered clip's open question is closed, the run blocks
    /// that clip, and a snapshot taken for Undo then holds the delivered aim.</summary>
    [Fact]
    public async Task ADeliveredSteerIsOnTheRowWhileItsRequestIsOut()
    {
        var firstStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var secondStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseSecond = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(asking, model)),
            async (_, model, token) =>
            {
                firstStarted.TrySetResult();
                await releaseFirst.Task.WaitAsync(token);
                return Completion(Reply("Reading.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() }), model);
            },
            async (_, model, token) =>
            {
                secondStarted.TrySetResult();
                await releaseSecond.Task.WaitAsync(token);
                return Completion(Reply("Done."), model);
            },
        });
        var session = SyntheticSession(connector);
        await session.SendAsync(new("Which tone should the ending have?", [], AgentAim.Clip("clip-9a0b")), Cancellation);
        var card = Assert.Single(session.OpenQuestions);
        var sending = session.SendAsync(new("Tighten this clip.", [], AgentAim.Clip("clip-2f1c")), Cancellation);
        try
        {
            await firstStarted.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            Assert.Null(await session.SteerAsync(new("Also trim the ending.", [], AgentAim.Clip("clip-9a0b")), Cancellation));
            releaseFirst.TrySetResult();
            await secondStarted.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            // Inside the second send: the steer went out with it.
            var rowId = session.Project.AgentThread!.Turns.Last(turn => turn.State == AgentTurnState.Running).Id;
            AgentTurn Row(Project project) => project.AgentThread!.Turns.Single(turn => turn.Id == rowId);
            Assert.Equal(AgentAim.Clip("clip-9a0b"), Row(session.Project).Request.Aim);
            Assert.DoesNotContain(session.OpenQuestions, open => open.Turn == card.Turn);
            Assert.True(session.HasRunningRequests(new AgentChatScope.Clip("clip-9a0b")));
            Assert.Equal([new AgentChatScope.Clip("clip-9a0b")], session.RunningTurns.Select(turn => turn.Scope));
            // A hand edit now: the snapshot Undo restores is the project before it.
            var snapshot = session.Project;
            var thread = snapshot.AgentThread!;
            var hand = new AgentEvent(AgentEventKind.Hand, "Cut word", "Clip 1", DateTimeOffset.UtcNow);
            session.UpdateProject(snapshot with { AgentThread = thread with { Turns = [.. thread.Turns.Select(turn => turn.Id == rowId
                ? turn with { Events = [.. turn.Events, hand] } : turn)] } });
            Assert.Equal(AgentAim.Clip("clip-9a0b"), Row(snapshot).Request.Aim);
            session.UpdateProject(snapshot);
            Assert.Equal(AgentAim.Clip("clip-9a0b"), Row(session.Project).Request.Aim);
            Assert.DoesNotContain(session.OpenQuestions, open => open.Turn == card.Turn);
            releaseSecond.TrySetResult();
            await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            Assert.Equal(AgentAim.Clip("clip-9a0b"), Row(session.Project).Request.Aim);
            Assert.Empty(session.OpenQuestions);
        }
        finally { releaseFirst.TrySetResult(); releaseSecond.TrySetResult(); }
    }

    /// <summary>r20 (Z6, Y8; WRITERS1, WRITERS3, REGRESSIONS2): a run on Clip 1 is steered with a Clip 2 mark and with
    /// words of no aim, both too large for the chat to keep as requests of their own. The marked picture for step two can't be
    /// taken, so the run fails before that step goes out. Its row says Clip 1, the steers are quoted (the mark keeps its own
    /// aim, the words take the row's), and Try Again sends the saved request to Clip 1 without the steers' words.</summary>
    [Fact]
    public async Task TryAgainAfterAFailedStepResendsTheSavedRequestToItsOwnClip()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var marked = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var padding = new string('a', 2 * 1024 * 1024);
        marked = marked with { Text = marked.Text + padding };
        var words = new AgentRequest("And the music." + padding, []);
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(Reply("Reading.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() }), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Done."), model)),
        }) { SupportsImages = true };
        var session = SyntheticSession(connector);
        var notices = new QuotedRequests(session, joined: false);
        session.MarkedFrame = (_, _) => Task.FromException<LlmImage?>(new IOException("The frame couldn't be read."));
        var sending = session.SendAsync(new("Tighten this clip.", [], AgentAim.Clip("clip-9a0b")), Cancellation);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            Assert.Null(await session.SteerAsync(marked, Cancellation));
            Assert.Null(await session.SteerAsync(words, Cancellation));
        }
        finally { release.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Single(connector.Requests);
        var row = session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == "Tighten this clip.");
        Assert.Equal(AgentTurnState.Failed, row.State);
        Assert.Equal(AgentAim.Clip("clip-9a0b"), row.Request.Aim);
        var failed = Assert.IsType<AgentRequest>(session.FailedRequest);
        Assert.Equal(AgentAim.Clip("clip-9a0b"), failed.Aim);
        Assert.Equal([marked.Text, words.Text], notices);
        Assert.Equal([marked.Aim, AgentAim.Clip("clip-9a0b")], notices.Aims);
        session.MarkedFrame = null;
        await session.SubmitAsync(failed with { Acceptance = null }, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(2, connector.Requests.Count);
        var retry = session.Project.AgentThread!.Turns[^1];
        Assert.Equal("Tighten this clip.", retry.Request.Text);
        Assert.Equal(AgentAim.Clip("clip-9a0b"), retry.Request.Aim);
        Assert.DoesNotContain(padding[..64], connector.Requests[1].Instruction, StringComparison.Ordinal);
    }

    /// <summary>r20 (Z4, X6): an answer that went out keeps its question answered. Clip 1's question is answered; while the
    /// answer's first step is out, a steer moves the run to Clip 2, goes out with step 2 and the run finishes. Clip 1's card
    /// stays closed, during and after, and a second answer to it is an ordinary request that carries no question.</summary>
    [Fact]
    public async Task AnAnswerThatWentOutKeepsItsQuestionClosedAfterASteerMovesItsRow()
    {
        var firstStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var asking = JsonNode.Parse("""{"say":"Which tone?","calls":[],"done":false,"question":{"text":"Pick a tone","answers":["Crisp","Warm"]}}""")!;
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(asking, model)),
            async (_, model, token) =>
            {
                firstStarted.TrySetResult();
                await releaseFirst.Task.WaitAsync(token);
                return Completion(Reply("Reading.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() }), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Done."), model)),
            (_, model, _) => Task.FromResult(Completion(Reply("Done."), model)),
        });
        var session = SyntheticSession(connector);
        await session.SendAsync(new("Which tone should the ending have?", [], AgentAim.Clip("clip-9a0b")), Cancellation);
        var card = Assert.Single(session.OpenQuestions);
        var answering = session.SendAsync(new("Crisp", [], AgentAim.Clip("clip-9a0b")), Cancellation, answering: card.Turn);
        try
        {
            await firstStarted.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            Assert.Contains("You asked:", connector.Requests[1].Instruction, StringComparison.Ordinal);
            Assert.Null(await session.SteerAsync(new("Do the other clip too.", [], AgentAim.Clip("clip-2f1c")), Cancellation));
        }
        finally { releaseFirst.TrySetResult(); }
        await answering.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var answer = session.Project.AgentThread!.Turns.Single(turn => turn.Request.Text == "Crisp");
        Assert.Equal(AgentAim.Clip("clip-2f1c"), answer.Request.Aim);
        Assert.Equal(3, connector.Requests.Count);
        Assert.DoesNotContain(session.OpenQuestions, open => open.Turn == card.Turn);
        await session.SendAsync(new("Warm", [], AgentAim.Clip("clip-9a0b")), Cancellation, answering: card.Turn);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(4, connector.Requests.Count);
        Assert.DoesNotContain("You asked:", connector.Requests[3].Instruction, StringComparison.Ordinal);
        Assert.Empty(session.OpenQuestions);
    }

    /// <summary>r21 (A4, AA5): the gate checks the row as it is, not only the aim it saved. A run on one clip (A) is steered to
    /// another (B), which step 2 commits and sends. While step 2 is out, an Undo restores the row from before, still on A. The
    /// next gate sends B again, after a progress-only reply or a network retry, and puts B back on the row first: while
    /// send 3 is out the row says B. When B no longer fits (many selected words, in a thread filled meanwhile), that gate
    /// refuses it and send 3 never goes out.</summary>
    [Theory]
    [InlineData("progress")]
    [InlineData("retry")]
    [InlineData("full")]
    public async Task AGateAfterUndoPutsTheDeliveredAimBackOnTheRow(string next)
    {
        var firstStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var secondStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseSecond = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var thirdStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseThird = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var steered = next == "full"
            ? AgentAim.Words("rec", [.. Enumerable.Range(0, 4000).Select(index => $"word-{index:D5}")])
            : AgentAim.Clip("clip-9a0b");
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                firstStarted.TrySetResult();
                await releaseFirst.Task.WaitAsync(token);
                return Completion(Reply("Reading.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() }), model);
            },
            async (_, model, token) =>
            {
                secondStarted.TrySetResult();
                await releaseSecond.Task.WaitAsync(token);
                if (next == "retry") throw new LlmException(new(LlmErrorKind.Network, VoxClipErrorCode.Offline, "You're offline. Your edits are saved."));
                return Completion(Reply("Working.", false), model);
            },
            async (_, model, token) =>
            {
                thirdStarted.TrySetResult();
                await releaseThird.Task.WaitAsync(token);
                return Completion(Reply("Done."), model);
            },
        });
        var session = SyntheticSession(connector, (_, _) => Task.CompletedTask);
        var sending = session.SendAsync(new("Tighten this clip.", [], AgentAim.Clip("clip-2f1c")), Cancellation);
        try
        {
            await firstStarted.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            var rowId = session.Project.AgentThread!.Turns[^1].Id;
            AgentAim? RowAim() => session.Project.AgentThread!.Turns.SingleOrDefault(turn => turn.Id == rowId)?.Request.Aim;
            var snapshot = session.Project;
            Assert.Null(await session.SteerAsync(new("Work here instead.", [], steered), Cancellation));
            releaseFirst.TrySetResult();
            await secondStarted.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            Assert.Equal(steered, RowAim());
            // Undo restores the row from before the steer went out.
            if (next == "full")
            {
                var thread = snapshot.AgentThread!;
                var pad = new AgentTurn("pad", AgentTurnKind.Agent, DateTimeOffset.FromUnixTimeSeconds(1), new("", []), "claude-code", "fixture",
                    "Padded.", [], AgentTurnState.Pending, [], [], [], CompletedAt: DateTimeOffset.FromUnixTimeSeconds(1));
                var padded = thread with { Turns = [pad, .. thread.Turns] };
                var size = AgentThreadWire.Size(padded);
                padded = padded with { Turns = [pad with { Request = new(new string('x', AgentThreadWire.MaxBytes - 1024 - size), []) }, .. thread.Turns] };
                snapshot = snapshot with { AgentThread = padded };
            }
            session.UpdateProject(snapshot);
            Assert.Equal(AgentAim.Clip("clip-2f1c"), RowAim());
            releaseSecond.TrySetResult();
            if (next == "full")
            {
                await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
                await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
                Assert.Equal(2, connector.Requests.Count);
                Assert.Equal(AgentChatSession.ChatFullReason, Assert.IsType<AgentChatSession.SessionStatus.Failed>(session.Status).Message);
                Assert.True(AgentThreadWire.Size(session.Project.AgentThread!) <= AgentThreadWire.MaxBytes);
                ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
                return;
            }
            await thirdStarted.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            // Inside send 3: the row carries the aim that is out again.
            Assert.Equal(steered, RowAim());
        }
        finally { releaseFirst.TrySetResult(); releaseSecond.TrySetResult(); releaseThird.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Equal(3, connector.Requests.Count);
    }

    /// <summary>r21 (A2; BB6, AA1): a request refused at its first gate never went out, so it comes back itself. A marked
    /// request is admitted; while its picture is taken the thread fills to its limit and a cut before the frame moves the
    /// mark, so the aim it goes out with needs bytes the chat doesn't have. Nothing reaches the agent, the request is quoted
    /// once with the chat-full reason, Try Again has nothing to resend, the row keeps the aim it was admitted with, and the
    /// project still serializes. r22 (B2, DD6): after an earlier ordinary failure, no older request stands in for Try Again,
    /// and the quote names the row that was kept.</summary>
    [Theory]
    [InlineData("w11", false)]
    [InlineData("w11", true)]
    public async Task ARequestRefusedAtItsFirstGateIsQuotedItself(string cutBeforeTheFrame, bool earlierFailure)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        // A frame that sits at 0.8 s on its clip: once the earlier word is cut it sits at 0.64 s, one byte longer.
        request = request with { Aim = request.Aim! with { SourceSeconds = 6.58 } };
        var connector = earlierFailure
            ? new ScriptedConnector(new ScriptedConnector.Reply[]
            {
                async (_, _, _) =>
                {
                    await Task.Yield();
                    throw new InvalidOperationException("The agent dropped the connection.");
                },
            }) { SupportsImages = true }
            : new ScriptedConnector([Reply("Blurred.")]) { SupportsImages = true };
        var session = SyntheticSession(connector);
        if (earlierFailure)
        {
            await session.SubmitAsync(new("Polish the take.", []), Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            Assert.Equal("Polish the take.", session.FailedRequest?.Text);
        }
        var sentBefore = connector.Requests.Count;
        var notices = new QuotedRequests(session, joined: false);
        AgentAim? admitted = null;
        session.MarkedFrame = (_, _) =>
        {
            // While the picture is taken: the thread fills to its limit and a cut before the frame moves the mark.
            var project = session.Project;
            var thread = project.AgentThread!;
            admitted = thread.Turns[^1].Request.Aim;
            var pad = new AgentTurn("pad", AgentTurnKind.Agent, DateTimeOffset.FromUnixTimeSeconds(1), new("", []), "claude-code", "fixture",
                "Padded.", [], AgentTurnState.Pending, [], [], [], CompletedAt: DateTimeOffset.FromUnixTimeSeconds(1));
            var padded = thread with { Turns = [pad, .. thread.Turns] };
            var size = AgentThreadWire.Size(padded);
            padded = padded with { Turns = [pad with { Request = new(new string('x', AgentThreadWire.MaxBytes - size), []) }, .. thread.Turns] };
            session.UpdateProject(project with
            {
                AgentThread = padded,
                Edits = project.Edits with { CutWordIds = [.. project.Edits.CutWordIds, cutBeforeTheFrame] },
            });
            return Task.FromResult<LlmImage?>(null);
        };
        await session.SubmitAsync(request, Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.NotNull(admitted);
        Assert.Equal(sentBefore, connector.Requests.Count);
        Assert.Equal([request.Text], notices);
        Assert.Equal([AgentChatSession.ChatFullReason], notices.Reasons);
        Assert.Null(session.FailedRequest);
        var final = session.Project.AgentThread!;
        var kept = final.Turns.Single(turn => turn.Request.Text == request.Text);
        Assert.Equal(admitted, kept.Request.Aim);
        Assert.Equal([kept.Id], notices.SourceTurnIds);
        Assert.True(AgentThreadWire.Size(final) <= AgentThreadWire.MaxBytes);
        ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
    }

    /// <summary>FF4: a request refused because the chat is full is saved failed, and a Stop from that save quotes the unsent
    /// request. The failed line does not also offer it, so Try Again cannot send it a second time.</summary>
    [Fact]
    public async Task AStopDuringAChatFullRefusalQuotesTheRequestOnce()
    {
        var ct = TestContext.Current.CancellationToken;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        request = request with { Aim = request.Aim! with { SourceSeconds = 6.58 } };
        var connector = new ScriptedConnector([Reply("Blurred.")]) { SupportsImages = true };
        var session = SyntheticSession(connector);
        var notices = new QuotedRequests(session, joined: false);
        var stopped = 0;
        session.OnChange = () =>
        {
            if (Volatile.Read(ref stopped) == 1) return;
            if (session.Project.AgentThread?.Turns.Any(turn => turn.Request.Text == request.Text && turn.State == AgentTurnState.Failed) == true
                && Interlocked.Exchange(ref stopped, 1) == 0)
                session.Stop();
        };
        session.MarkedFrame = (_, _) =>
        {
            var project = session.Project;
            var thread = project.AgentThread!;
            var pad = new AgentTurn("pad", AgentTurnKind.Agent, DateTimeOffset.FromUnixTimeSeconds(1), new("", []), "claude-code", "fixture",
                "Padded.", [], AgentTurnState.Pending, [], [], [], CompletedAt: DateTimeOffset.FromUnixTimeSeconds(1));
            var padded = thread with { Turns = [pad, .. thread.Turns] };
            var size = AgentThreadWire.Size(padded);
            padded = padded with { Turns = [pad with { Request = new(new string('x', AgentThreadWire.MaxBytes - size), []) }, .. thread.Turns] };
            session.UpdateProject(project with
            {
                AgentThread = padded,
                Edits = project.Edits with { CutWordIds = [.. project.Edits.CutWordIds, "w11"] },
            });
            return Task.FromResult<LlmImage?>(null);
        };
        await session.SubmitAsync(request, ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        Assert.Empty(connector.Requests);
        Assert.Equal([request.Text], notices);
        Assert.Null(session.FailedRequest);
    }

    /// <summary>r20 (Z1, X3, Y7): with the thread a couple of KiB under its 2 MiB limit and nothing left to give way, a steer
    /// whose aim (many selected words) can't fit on the row is refused at the gate: its step never goes out, the steer comes
    /// back with the chat-full reason, the row keeps its aim, and the project still serializes.</summary>
    [Fact]
    public async Task ASteerWhoseAimCantFitIsRefusedBeforeItGoesOut()
    {
        var firstStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                firstStarted.TrySetResult();
                await releaseFirst.Task.WaitAsync(token);
                return Completion(Reply("Reading.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() }), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Done."), model)),
        });
        var session = SyntheticSession(connector);
        var sending = session.SendAsync(new("Tighten this clip.", [], AgentAim.Clip("clip-2f1c")), Cancellation);
        try
        {
            await firstStarted.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            // A pending row fills the thread to 2 KiB under the limit while the first step is out.
            var thread = session.Project.AgentThread!;
            var pad = new AgentTurn("pad", AgentTurnKind.Agent, DateTimeOffset.FromUnixTimeSeconds(1), new("", []), "claude-code", "fixture",
                "Padded.", [], AgentTurnState.Pending, [], [], [], CompletedAt: DateTimeOffset.FromUnixTimeSeconds(1));
            var padded = thread with { Turns = [pad, .. thread.Turns] };
            var size = AgentThreadWire.Size(padded);
            padded = padded with { Turns = [pad with { Request = new(new string('x', AgentThreadWire.MaxBytes - 2048 - size), []) }, .. thread.Turns] };
            session.UpdateProject(session.Project with { AgentThread = padded });
            var words = AgentAim.Words("rec", [.. Enumerable.Range(0, 4000).Select(index => $"word-{index:D5}")]);
            Assert.Null(await session.SteerAsync(new("Tighten these words.", [], words), Cancellation));
        }
        finally { releaseFirst.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Single(connector.Requests);
        var refused = Assert.Single(session.TakeRefusedRequests());
        Assert.Equal("Tighten these words.", refused.Request.Text);
        Assert.Equal(AgentChatSession.ChatFullReason, refused.Reason);
        // A steer handed back never had a row of its own (r23 FF5).
        Assert.Null(refused.SourceTurnId);
        var final = session.Project.AgentThread!;
        Assert.Contains(final.Turns, turn => turn.Id == "pad");
        Assert.Equal(AgentAim.Clip("clip-2f1c"), final.Turns[^1].Request.Aim);
        Assert.True(AgentThreadWire.Size(final) <= AgentThreadWire.MaxBytes);
        ProjectSerialization.Serialize(session.Project);
    }

    /// <summary>r21 AA7 (r20 Z1): a steer's larger aim fits at the gate and its step goes out, then the turn's final summary
    /// can't fit. The terminal save falls back to settling the row, which keeps the committed aim, and the session's project
    /// still serializes.</summary>
    [Fact]
    public async Task AHandoffThatFitsThenAnOversizedSummaryStillSerializes()
    {
        var firstStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirst = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        // Within the reply's 600-character say, but over 1.7 KB saved.
        var summary = "Tightened every word. " + new string('\u20ac', 570);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                firstStarted.TrySetResult();
                await releaseFirst.Task.WaitAsync(token);
                return Completion(Reply("Reading.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() }), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply(summary), model)),
        });
        var session = SyntheticSession(connector);
        var words = AgentAim.Words("rec", [.. Enumerable.Range(0, 400).Select(index => $"word-{index:D5}")]);
        var sending = session.SendAsync(new("Tighten this clip.", [], AgentAim.Clip("clip-2f1c")), Cancellation);
        try
        {
            await firstStarted.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            // A pending row leaves room for the steer's aim, the first step's save and 1 KiB more: less than the summary.
            var thread = session.Project.AgentThread!;
            var row = thread.Turns[^1];
            var growth = AgentThreadWire.Size(thread with { Turns = [.. thread.Turns.Take(thread.Turns.Count - 1), row with { Request = row.Request with { Aim = words } }] })
                - AgentThreadWire.Size(thread);
            var pad = new AgentTurn("pad", AgentTurnKind.Agent, DateTimeOffset.FromUnixTimeSeconds(1), new("", []), "claude-code", "fixture",
                "Padded.", [], AgentTurnState.Pending, [], [], [], CompletedAt: DateTimeOffset.FromUnixTimeSeconds(1));
            var padded = thread with { Turns = [pad, .. thread.Turns] };
            var size = AgentThreadWire.Size(padded);
            padded = padded with { Turns = [pad with { Request = new(new string('x', AgentThreadWire.MaxBytes - growth - 1200 - size), []) }, .. thread.Turns] };
            session.UpdateProject(session.Project with { AgentThread = padded });
            Assert.Null(await session.SteerAsync(new("Tighten these words.", [], words), Cancellation));
        }
        finally { releaseFirst.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        // The handoff went out with the steer.
        Assert.Equal(2, connector.Requests.Count);
        Assert.Empty(session.TakeRefusedRequests());
        var final = session.Project.AgentThread!;
        Assert.Equal(words, final.Turns[^1].Request.Aim);
        Assert.DoesNotContain("Tightened every word", final.Turns[^1].Summary, StringComparison.Ordinal);
        Assert.True(AgentThreadWire.Size(final) <= AgentThreadWire.MaxBytes);
        ProjectSerialization.Serialize(session.Project);
    }

    /// <summary>r19 W1, replacing #114 I7 (its step-start save is gone): a steer reaches the saved row only with the request
    /// that carries it. Every save of the running row before that request goes out keeps the aim that went out, though the
    /// pending steer's range already refuses the step loop's correction; the step that takes the steer moves the row, and the
    /// finished row keeps it (the positive control).</summary>
    [Fact]
    public async Task ASteerReachesTheSavedRowOnlyWithTheRequestThatCarriesIt()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/aim-range.json"))!;
        var project = ProjectSerialization.Deserialize(fixture["project"]!.ToJsonString());
        var range = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var clipId = range.Aim!.ClipId!;
        const string steerText = "Keep it inside this range.";
        var carried = 0;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, token) =>
            {
                entered.TrySetResult();
                await release.Task.WaitAsync(token);
                return Completion(Reply("Correcting.", false, fixture["outside"]!.DeepClone()), model);
            },
            (request, model, _) =>
            {
                if (request.Instruction.Contains(steerText, StringComparison.Ordinal)) Interlocked.Exchange(ref carried, 1);
                return Task.FromResult(Completion(Reply("Done."), model));
            },
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var early = new List<AgentAim?>();
        session.OnChange = () =>
        {
            if (session.Project.AgentThread?.Turns.FirstOrDefault() is not { State: AgentTurnState.Running } turn) return;
            if (turn.Request.Aim != AgentAim.Moment(clipId, 10) && Volatile.Read(ref carried) == 0) lock (early) early.Add(turn.Request.Aim);
        };
        var sending = session.SendAsync(new("Edit this moment.", [], AgentAim.Moment(clipId, 10)), Cancellation);
        try
        {
            await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            await session.SteerAsync(new(steerText, [], range.Aim), Cancellation);
        }
        finally { release.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        lock (early) Assert.Empty(early);
        Assert.Equal(1, Volatile.Read(ref carried));
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.Equal([false], turn.Steps.Select(step => step.Ok));
        Assert.Equal(range.Aim, turn.Request.Aim);
    }

    /// <summary>#141: steering a clip-only turn to a picture mark and stopping before the next step goes out leaves the original
    /// turn's aim unchanged in every intermediate snapshot and after Stop.</summary>
    [Fact]
    public async Task AMarkedSteerStoppedBeforeSendLeavesTheOriginalTurnsAimUnchanged()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var originalAim = AgentAim.Clip(request.Aim!.ClipId!);
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        JsonObject ReadStep() => Reply("Reading the clip.", false, new JsonObject { ["tool"] = "read_clips", ["args"] = new JsonObject() });
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(ReadStep(), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Blurred the marked screen."), model)),
        }) { SupportsImages = true };
        var session = SyntheticSession(connector);
        var snapshots = new List<AgentAim?>();
        session.OnChange = () =>
        {
            if (session.Project.AgentThread?.Turns.FirstOrDefault() is { } first)
                lock (snapshots) snapshots.Add(first.Request.Aim);
        };
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        session.MarkedFrame = async (_, _) =>
        {
            framing.SetResult();
            await framed.Task;
            return image;
        };
        var sending = session.SendAsync(new("Tidy this clip.", [], originalAim), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try
        {
            await session.SteerAsync(request, Cancellation);
            release.SetResult();
            await framing.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            session.Stop();
        }
        finally
        {
            release.TrySetResult();
            framed.TrySetResult();
        }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Single(connector.Requests);
        lock (snapshots)
        {
            Assert.NotEmpty(snapshots);
            Assert.All(snapshots, aim => Assert.Equal(originalAim, aim));
        }
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.Equal(originalAim, turn.Request.Aim);
        var refused = Assert.Single(session.TakeRefusedRequests());
        Assert.Equal(request.Text, refused.Request.Text);
        Assert.Equal(AgentChatSession.StoppedBeforeSentReason, refused.Reason);
    }

    /// <summary>#141: a reply that asks a question while a picture-mark steer is waiting drops the steer and leaves the original
    /// turn's aim unchanged in every intermediate snapshot and once the question opens.</summary>
    [Fact]
    public async Task AMarkedSteerWaitingDuringAnAskingReplyLeavesTheOriginalTurnsAimUnchanged()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var clipId = request.Aim!.ClipId!;
        var originalAim = AgentAim.Clip(clipId);
        var asking = JsonNode.Parse("""{"say":"Which part should I change?","calls":[],"done":false,"question":{"text":"Which part should I change?","answers":["The intro","The ending"]}}""")!;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(asking, model);
            },
        }) { SupportsImages = true };
        var session = SyntheticSession(connector);
        var snapshots = new List<AgentAim?>();
        session.OnChange = () =>
        {
            if (session.Project.AgentThread?.Turns.FirstOrDefault() is { } first)
                lock (snapshots) snapshots.Add(first.Request.Aim);
        };
        var sending = session.SendAsync(new("Tidy this clip.", [], originalAim), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try { await session.SteerAsync(request, Cancellation); }
        finally { release.TrySetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.Single(connector.Requests);
        lock (snapshots)
        {
            Assert.NotEmpty(snapshots);
            Assert.All(snapshots, aim => Assert.Equal(originalAim, aim));
        }
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.Equal(originalAim, turn.Request.Aim);
        var open = Assert.Single(session.OpenQuestions);
        Assert.Equal(clipId, open.Scope.TargetClipId);
        var refused = Assert.Single(session.TakeRefusedRequests());
        Assert.Equal(request.Text, refused.Request.Text);
        Assert.Equal(request.Aim, refused.Request.Aim);
        Assert.Equal(AgentChatSession.AskedFirstReason, refused.Reason);
    }

    /// <summary>#141: steering to a picture mark while the final step is out and then stopping leaves the finished original
    /// turn's aim unchanged in every intermediate snapshot and after Stop.</summary>
    [Fact]
    public async Task AMarkedSteerOnTheFinalStepLeavesTheOriginalTurnsAimUnchanged()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var request = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var originalAim = AgentAim.Clip(request.Aim!.ClipId!);
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framing = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var framed = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Tidied the clip."), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Blurred the marked screen."), model)),
        }) { SupportsImages = true };
        var session = SyntheticSession(connector, budget: 1);
        var snapshots = new List<AgentAim?>();
        session.OnChange = () =>
        {
            if (session.Project.AgentThread?.Turns.FirstOrDefault(turn => turn.Request.Text == "Tidy this clip.") is { } first)
                lock (snapshots) snapshots.Add(first.Request.Aim);
        };
        var image = new LlmImage("Marked frame", "image/jpeg", [255, 216, 255, 217], 320, 180);
        session.MarkedFrame = async (_, _) =>
        {
            framing.SetResult();
            await framed.Task;
            return image;
        };
        var sending = session.SendAsync(new("Tidy this clip.", [], originalAim), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try
        {
            await session.SteerAsync(request, Cancellation);
            release.SetResult();
            await framing.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            session.Stop();
        }
        finally
        {
            release.TrySetResult();
            framed.TrySetResult();
        }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        Assert.Single(connector.Requests);
        lock (snapshots)
        {
            Assert.NotEmpty(snapshots);
            Assert.All(snapshots, aim => Assert.Equal(originalAim, aim));
        }
        var original = Assert.Single(session.Project.AgentThread!.Turns, turn => turn.Request.Text == "Tidy this clip.");
        Assert.Equal(originalAim, original.Request.Aim);
        var refused = Assert.Single(session.TakeRefusedRequests());
        Assert.Equal(request.Text, refused.Request.Text);
        Assert.Equal(AgentChatSession.StoppedBeforeSentReason, refused.Reason);
    }

    [Fact]
    public async Task SteeringChangesTheProposalGateAndSavedAim()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/aim-range.json"))!;
        var project = ProjectSerialization.Deserialize(fixture["project"]!.ToJsonString());
        var steer = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Correcting.", false, fixture["outside"]!.DeepClone()), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Cutting.", false, fixture["cut"]!.DeepClone()), model)),
            (_, model, _) => Task.FromResult(Completion(Reply("Correcting.", false, fixture["outside"]!.DeepClone()), model)),
            (_, model, _) => Task.FromResult(Completion(Reply("Done."), model))
        });
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        var sending = session.SendAsync(new("Edit the clip.", [], AgentAim.Clip(steer.Aim?.ClipId)), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try { await session.SteerAsync(steer, Cancellation); }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.Equal(steer.Aim, turn.Request.Aim);
        Assert.Equal([false, true, false], turn.Steps.Select(step => step.Ok));
    }

    [Fact]
    public async Task SteeringDuringAssetPreparationRefusesThePendingProposal()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/aim-range.json"))!;
        var project = ProjectSerialization.Deserialize(fixture["project"]!.ToJsonString());
        var steer = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var directory = Directory.CreateTempSubdirectory("voxclip-aim-music-");
        try
        {
            await File.WriteAllBytesAsync(Path.Combine(directory.FullName, "Calm Piano.wav"), [], Cancellation);
            var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var music = new HarnessMusicLibrary(folder: directory.FullName, materialize: async (track, projectId, ct) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(ct);
                return new ProjectMusic(track.Id, null, new($"{projectId}/music-calm.wav", new('a', 64), 15),
                    track.Source, track.Title, null, track.License, null, null, null, -18, true, 0, 0, 0);
            });
            var search = await HarnessTools.Call(HarnessTool.FindMusic, JsonElement.Parse("""{"mood":"calm piano","lengthSeconds":10}"""),
                project, FixtureLoader.SharedRoot, musicLibrary: music, ct: Cancellation);
            var trackId = Assert.Single(search.Fields["tracks"]!.AsArray())!["id"]!.GetValue<string>();
            var pending = fixture["pendingCut"]!.DeepClone();
            pending["args"]!["music"] = new JsonObject { ["trackId"] = trackId };
            var connector = new ScriptedConnector([Reply("Editing.", false, pending),
                Reply("Correcting.", false, fixture["cut"]!.DeepClone()), Reply("Done.")]);
            var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", music: music);
            var sending = session.SendAsync(new("Edit the clip.", [], AgentAim.Clip(steer.Aim?.ClipId)), Cancellation);
            try
            {
                await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
                await session.SteerAsync(steer, Cancellation);
            }
            finally
            {
                release.SetResult();
                await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            }
            var turn = Assert.Single(session.Project.AgentThread!.Turns);
            Assert.Equal([false, true], turn.Steps.Select(step => step.Ok));
            Assert.Contains("Outside what the creator pointed at", turn.Steps[0].Digest);
            Assert.Equal(["w2"], session.Project.Edits.CutWordIds);
            Assert.Empty(session.Project.Music);
        }
        finally { directory.Delete(recursive: true); }
    }

    [Fact]
    public async Task NoteSavedWhileARevisionPreparesItsTrackSurvives()
    {
        var vector = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/revision-note.json"))!;
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/review-decisions.json"))!;
        var project = ProjectSerialization.Deserialize(replay["project"]!.ToJsonString());
        var directory = Directory.CreateTempSubdirectory("voxclip-revision-music-");
        try
        {
            await File.WriteAllBytesAsync(Path.Combine(directory.FullName, "Calm Piano.wav"), [], Cancellation);
            var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var preparing = 0;
            var music = new HarnessMusicLibrary(folder: directory.FullName, materialize: async (track, projectId, ct) =>
            {
                // The setup prepares the track at once; the revision waits until the note is saved.
                if (Interlocked.Increment(ref preparing) > 1)
                {
                    entered.TrySetResult();
                    await release.Task.WaitAsync(ct);
                }
                return new ProjectMusic(track.Id, null, new($"{projectId}/music-calm.wav", new('a', 64), 15),
                    track.Source, track.Title, null, track.License, null, null, null, -18, true, 0, 0, 0);
            });
            var search = await HarnessTools.Call(HarnessTool.FindMusic, JsonElement.Parse("""{"mood":"calm piano","lengthSeconds":10}"""),
                project, FixtureLoader.SharedRoot, musicLibrary: music, ct: Cancellation);
            var trackId = Assert.Single(search.Fields["tracks"]!.AsArray())!["id"]!.GetValue<string>();
            JsonNode Scripted(string key) => JsonNode.Parse(vector[key]!.ToJsonString().Replace("{trackId}", trackId, StringComparison.Ordinal))!;
            var session = new AgentChatSession(project, FixtureLoader.SharedRoot, new ScriptedConnector([Scripted("setup"), Scripted("reply")]),
                "fixture", music: music);
            await session.SendAsync(new(replay["request"]!.GetValue<string>(), []), Cancellation);
            var turn = session.Project.AgentThread!.Turns.Last();
            var change = turn.Changes.Last();
            Assert.NotEmpty(session.Project.Music);
            var fields = vector["note"]!;
            var note = new RecordingNote(fields["id"]!.GetValue<string>(), project.Media.Source.ContentKey, fields["seconds"]!.GetValue<double>(),
                fields["text"]!.GetValue<string>(), false, DateTimeOffset.Parse(fields["createdAt"]!.GetValue<string>(), CultureInfo.InvariantCulture));
            var sending = session.SendAsync(new(vector["message"]!.GetValue<string>(), [], Aim: AgentAim.Change(turn.Id, change.Id)), Cancellation);
            try
            {
                await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
                session.UpdateProject(session.Project with { Notes = [.. session.Project.Notes ?? [], note] });
            }
            finally
            {
                release.TrySetResult();
                await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            }
            var step = session.Project.AgentThread!.Turns.Last().Steps.Last();
            Assert.True(step.Ok, step.Digest);
            Assert.Equal([note.Id], (session.Project.Notes ?? []).Select(item => item.Id));
            Assert.Equal(2, session.Project.AgentThread.Turns.First().Changes.Last().ReviewVersion);
        }
        finally { directory.Delete(recursive: true); }
    }

    [Fact]
    public async Task RangeAimCanTightenSilenceWithoutSelectingNeighboringWords()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/aim-range.json"))!;
        var project = ProjectSerialization.Deserialize(fixture["project"]!.ToJsonString());
        var request = fixture["pauseRequest"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var connector = new ScriptedConnector([Reply("Tightening.", false, fixture["pause"]!.DeepClone()), Reply("Done.")]);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(request, Cancellation);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.True(Assert.Single(turn.Steps).Ok);
        Assert.Equal(["pause-after-w2"], session.Project.Edits.CutPauseIds);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task SilenceOnlyAimRefusesAShortenedPause(bool paced)
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/aim-range.json"))!;
        var shortened = fixture["shortenedPause"]!;
        var project = ProjectSerialization.Deserialize(fixture["project"]!.ToJsonString());
        if (paced)
        {
            var story = shortened["story"]!.Deserialize(ProjectJsonContext.Default.ClipRange)!;
            project = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(project with
            {
                Edits = project.Edits with { Clips = [.. project.Edits.Clips, story], ActiveClipId = story.Id }
            }));
        }
        else project = project with { Edits = project.Edits with { CutPauseIds = [shortened["id"]!.GetValue<string>()] } };
        var target = project.Edits.ActiveClipId!;
        var aim = shortened["range"].Deserialize<AgentAim>(JsonSerializerOptions.Web)! with { ClipId = target };
        var call = fixture["pause"]!.DeepClone();
        call["args"]!["clipId"] = target;
        var connector = new ScriptedConnector([Reply("Tightening.", false, call), Reply("Done.")]);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new("Tighten this silence.", [], aim), Cancellation);
        var step = Assert.Single(Assert.Single(session.Project.AgentThread!.Turns).Steps);
        Assert.False(step.Ok);
        Assert.Contains(shortened["refusal"]!.GetValue<string>(), step.Digest);
        Assert.Equal(project.Edits, session.Project.Edits);
    }

    [Fact]
    public async Task ReplaysAJoinChecksItsHandlesAndUndoesIt()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/story-join.json"))!;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/story-clips/story-project.voxclip"));
        var clipId = fixture["clipId"]!.GetValue<string>();
        var connector = new ScriptedConnector(fixture["replies"]!.AsArray().ToArray());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", context: new(ClipId: clipId));

        await session.SendAsync(new(fixture["request"]!.GetValue<string>(), []), Cancellation);

        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.Contains(turn.Steps, item => item.Tool == "propose_timeline" && item.Ok);
        Assert.Contains(turn.Steps, item => item.Tool == "check" && item.Ok);
        Assert.Contains(turn.Check!.Lines, item => item.StartsWith(fixture["warning"]!.GetValue<string>(), StringComparison.Ordinal));
        Assert.Contains(turn.Check.Lines, item => item.StartsWith(fixture["audioWarning"]!.GetValue<string>(), StringComparison.Ordinal));
        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        Assert.Equal(JoinTransition.Dissolve, Assert.Single(saved.Edits.Clips).PlayParts[1].Transition);
        Assert.Equal(1, Assert.Single(saved.Edits.Clips).PlayParts[1].TransitionSeconds);
        Assert.Equal(-0.2, Assert.Single(saved.Edits.Clips).PlayParts[1].AudioOffsetSeconds);
        var undone = AgentTurns.Undo(saved, AgentTurns.PlanUndo(saved, turn.Id));
        Assert.Null(Assert.Single(undone.Edits.Clips).PlayParts[1].Transition);
    }

    [Fact]
    public async Task ASkillSentWhileWaitingStartsASavedTurn()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/skill-while-waiting.json"))!;
        var firstMessage = replay["firstMessage"]!.GetValue<string>();
        var skillName = replay["skillName"]!.GetValue<string>();
        var skillMessage = replay["skillMessage"]!.GetValue<string>();
        var connector = new ScriptedConnector([replay["waitingReply"]!, Reply(replay["skillReply"]!.GetValue<string>())]);
        var session = SyntheticSession(connector);
        var data = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        var library = SkillLibrary.Load(FixtureLoader.SharedRoot, data);
        var skill = Assert.IsType<ResolvedSkill>(Assert.Single(library.Entries, entry => entry.Name == skillName).Resolved);

        await session.SendAsync(new(firstMessage, []), Cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        await session.SendAsync(new(skillMessage, [], Skill: skill), Cancellation);
        // r16: the skill starts at once and closes the question (#114; #99 S2 retired).
        Assert.Empty(session.OpenQuestions);
        Assert.Empty(session.QueuedRequests);

        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        var turns = saved.AgentThread!.Turns;
        Assert.Equal([firstMessage, skillMessage], turns.Select(turn => turn.Request.Text));
        // The question ended its turn; a skill starts something else, so it carries no question (#114 round 8).
        Assert.Equal(AgentTurnState.Kept, turns[0].State);
        Assert.Equal(skill, turns[1].Request.Skill);
        var instruction = connector.Requests[^1].Instruction;
        var lines = instruction.Split('\n');
        var messageLine = Array.IndexOf(lines, "CURRENT USER MESSAGE AND CONTEXT (data)") + 1;
        Assert.True(messageLine > 0);
        var sent = JsonNode.Parse(lines[messageLine])!["skill"]!;
        Assert.Equal((skill.Name, skill.Text), (sent["name"]!.GetValue<string>(), sent["text"]!.GetValue<string>()));
        Assert.DoesNotContain("The user added while you worked:", instruction);
        Assert.DoesNotContain("You asked:", instruction);
    }

    [Fact]
    public async Task CarriesSavedRecordingNotesInTheRequest()
    {
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/projects/recording-notes.json"))!;
        var wire = JsonNode.Parse(FixtureLoader.ReadText("fixtures/recordings/two-recordings.voxclip"))!;
        wire["schemaVersion"] = 9;
        wire["notes"] = fixture["notes"]!.DeepClone();
        wire["media"]!["additionalSources"]![0]!["absolutePath"] = fixture["recordingPath"]!.DeepClone();
        var project = ProjectSerialization.Deserialize(wire.ToJsonString());
        var connector = new ScriptedConnector([Reply(fixture["reply"]!.GetValue<string>())]);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "scripted");
        await session.SendAsync(new(fixture["message"]!.GetValue<string>(), []), Cancellation);
        Assert.Contains(fixture["expectedBlock"]!.GetValue<string>(), Assert.Single(connector.Requests).Instruction);
    }

    [Fact]
    public async Task BoundsRecordingNotesNearestTheAim()
    {
        var budget = JsonNode.Parse(FixtureLoader.ReadText("fixtures/projects/recording-notes.json"))!["budget"]!;
        var count = budget["noteCount"]!.GetValue<int>();
        var aim = budget["aim"]!.GetValue<int>();
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/recordings/two-recordings.voxclip"));
        var key = project.Media.Source.ContentKey;
        project = project with { Notes = Enumerable.Range(0, count).Select(index => new RecordingNote(
            $"note-{index}", key, index / 10.0, $"note-{index} " + new string('z', budget["textLength"]!.GetValue<int>()), false, project.CreatedAt)).ToArray() };
        var connector = new ScriptedConnector([Reply("Ready.")]);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "scripted");
        await session.SendAsync(new("Find the hook.", [new(AgentContextKind.TimeRange, SourceKey: key, StartSeconds: aim / 10.0, EndSeconds: 2.1)]), Cancellation);
        var prompt = Assert.Single(connector.Requests).Instruction;
        var start = prompt.IndexOf("The creator's notes on the recordings:", StringComparison.Ordinal);
        const string closingTag = "</recording_notes>";
        var end = prompt.IndexOf(closingTag, start, StringComparison.Ordinal) + closingTag.Length;
        var block = prompt[start..end];
        Assert.StartsWith("\n\nTOOL CALLS AND RESULTS THIS TURN (data)\n", prompt[end..]);
        var rows = block.Split('\n').Where(line => line.StartsWith('{')).Select(line => JsonNode.Parse(line)!).ToArray();
        Assert.True(block.Length <= budget["maxBlock"]!.GetValue<int>());
        var text = rows[0]["text"]!.GetValue<string>();
        Assert.StartsWith($"note-{aim} ", text);
        Assert.Equal(budget["maxText"]!.GetValue<int>(), text.Length);
        Assert.Contains($"and {count - rows.Length} more notes", block);
    }

    [Fact]
    public async Task CarriesTheSelectedSkillInTheRequest()
    {
        var replay = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/skill-request.json"))!;
        var dataHeading = replay["dataHeading"]!.GetValue<string>();
        var expectedSkillStart = replay["expectedSkillStart"]!.GetValue<string>();
        var connector = new ScriptedConnector([Reply(replay["reply"]!.GetValue<string>()), Reply("Here is another.")]);
        var session = SyntheticSession(connector);
        var name = replay["skillName"]!.GetValue<string>();
        var data = Path.Combine(Path.GetTempPath(), Guid.NewGuid().ToString());
        var library = SkillLibrary.Load(FixtureLoader.SharedRoot, data);
        var skill = Assert.IsType<ResolvedSkill>(Assert.Single(library.Entries, entry => entry.Name == name).Resolved);
        await session.SendAsync(new(replay["message"]!.GetValue<string>(), [], Skill: skill), Cancellation);
        var suggestionId = replay["suggestionId"]!.GetValue<string>();
        var suggestionLabel = replay["suggestionLabel"]!.GetValue<string>();
        var chips = AgentSuggestions.Chips(new(session.Project, 30, Next: [suggestionLabel]), new Dictionary<string, string> { [suggestionId] = name });
        var chip = Assert.Single(chips, chip => chip.Id == suggestionId);
        Assert.Equal(suggestionLabel, chip.Label);
        await session.SendAsync(chip.Request(library), Cancellation);
        Assert.Equal(2, connector.Requests.Count);
        Assert.All(connector.Requests, request =>
        {
            // The recipe travels as data inside the message block (ADR-R57), never as prompt prose.
            var lines = request.Instruction.Split('\n');
            var data = Array.IndexOf(lines, dataHeading);
            Assert.True(data >= 0);
            var message = JsonNode.Parse(lines[data + 1])!;
            Assert.Equal(replay["skillName"]!.GetValue<string>(), message["skill"]!["name"]!.GetValue<string>());
            Assert.StartsWith(expectedSkillStart, message["skill"]!["text"]!.GetValue<string>(), StringComparison.Ordinal);
            Assert.Single(lines, line => line.Contains(expectedSkillStart, StringComparison.Ordinal));
        });
        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        Assert.Equal([skill, skill], saved.AgentThread!.Turns.Select(turn => turn.Request.Skill));

        Assert.Empty(SkillLibrary.Load(data, data).Entries);
        var action = Assert.Single(AgentSuggestions.WorkspaceActions, action => action.Id == replay["builtInAction"]!.GetValue<string>());
        Assert.True(action.Chip(null).Enabled);
        var word = saved.Transcript!.Words.First(word => word.Kind == WordKind.Word);
        var fullTake = EditingEngine.ApplyEditing(saved, new EditOperation.SetActiveClip(null));
        var cut = EditingEngine.ApplyEditing(fullTake, new EditOperation.SetWordCuts([word.Id], true));
        Assert.Contains(word.Id, cut.Edits.CutWordIds);
        Assert.Empty(EditingEngine.ApplyEditing(cut, action.Edit!).Edits.CutWordIds);
    }

    [Fact]
    public void WorkerStaysActiveAfterPlanning()
    {
        var workers = new AgentChatWorkers();
        var series = workers.Begin(["synthetic-clip"]);
        var start = DateTimeOffset.UnixEpoch;
        workers.Report(new ClipAutopilotProgress.Planning(0, 1), series, start);
        workers.Report(new ClipAutopilotProgress.Planned(0, 1), series, start.AddSeconds(2));
        Assert.Null(Assert.Single(workers.Snapshot).EndedAt);
        workers.FinishApplying(0, true, series, start.AddSeconds(5));
        workers.Report(new ClipAutopilotProgress.Planned(0, 1), series, start.AddSeconds(6));
        var terminal = Assert.Single(workers.Snapshot);
        Assert.Equal(AgentChatActivity.WorkerState.Done, terminal.State);
        Assert.Equal(start.AddSeconds(5), terminal.EndedAt);
    }

    [Fact]
    public void CliThoughtsExcludeOutputAndRedactSecrets()
    {
        var codex = new CliThoughtStream(ConnectorId.Codex);
        Assert.Null(codex.Consume("""{"type":"item.completed","item":{"type":"reasoning","text":"{\"result\":1}"}}"""u8.ToArray()));
        Assert.Null(codex.Consume("""{"type":"item.completed","item":{"type":"command_execution","text":"private arguments"}}"""u8.ToArray()));
        Assert.Null(codex.Consume("""{"type":"item.completed","item":{"type":"unknown","text":"private text"}}"""u8.ToArray()));
        Assert.Null(codex.Consume("""{"type":"item.updated","item":{"type":"reasoning","text":"Checking s"}}"""u8.ToArray()));
        Assert.Null(codex.Consume("""{"type":"item.updated","item":{"type":"reasoning","text":"k-test-0000"}}"""u8.ToArray()));
        Assert.Equal("Checking [REDACTED]", codex.Consume("""{"type":"item.completed","item":{"type":"reasoning","text":"Checking sk-test-0000"}}"""u8.ToArray()));
        var claude = new CliThoughtStream(ConnectorId.ClaudeCode);
        Assert.Null(claude.Consume("""{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"thinking","thinking":""}}}"""u8.ToArray()));
        Assert.Equal("Checking s", claude.Consume("""{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"thinking_delta","thinking":"Checking s"}}}"""u8.ToArray()));
        Assert.Equal("Checking [REDACTED]", claude.Consume("""{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"thinking_delta","thinking":"k-test-0000"}}}"""u8.ToArray()));
        Assert.Null(claude.Consume("""{"type":"stream_event","event":{"type":"content_block_stop","index":1}}"""u8.ToArray()));
        Assert.Null(claude.Consume("""{"type":"assistant","message":{"content":[{"type":"tool_use","input":{"arg":"private arguments"}},{"type":"unknown","thinking":"private text"}]}}"""u8.ToArray()));
        Assert.Equal("Checking [REDACTED]", claude.Consume("""{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"Checking sk-test-0000"}]}}"""u8.ToArray()));
    }

    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

    [Fact]
    public async Task RetriesARefusedProposalAfterAProjectRoundTrip()
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var session = Session(new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(Reply("First try", false, Proposal("Unbundled Test Font")), model)),
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Retried", true, Proposal()), model);
            }
        }));

        var sending = session.SendAsync(new("Make a cut with captions", []), Cancellation);
        await entered.Task.WaitAsync(Cancellation);
        var saved = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        session.UpdateProject(saved with { ModifiedAt = saved.ModifiedAt.AddMinutes(1) });
        release.SetResult();
        await sending;

        var turn = session.Project.AgentThread!.Turns[^1];
        Assert.Collection(turn.Steps,
            step => { Assert.False(step.Ok); Assert.Contains("Choose a bundled caption font.", step.Digest); },
            step => Assert.True(step.Ok, step.Digest));
        Assert.True(turn.IsPending);
    }

    /// <summary>The editor rebuilds cuts from sets, so a round trip can reorder them without changing what is cut.</summary>
    [Fact]
    public async Task ReorderedCutsDoNotMakeAProposalStale()
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var session = Session(new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Here is the cut", true, Proposal()), model);
            }
        }));
        var words = session.Project.Transcript!.Words;
        session.UpdateProject(session.Project with { Edits = session.Project.Edits with { CutWordIds = [words[0].Id, words[1].Id] } });

        var sending = session.SendAsync(new("Make a cut", []), Cancellation);
        await entered.Task.WaitAsync(Cancellation);
        var edits = session.Project.Edits;
        session.UpdateProject(session.Project with { Edits = edits with { CutWordIds = [.. edits.CutWordIds.Reverse()] } });
        release.SetResult();
        await sending;

        var step = session.Project.AgentThread!.Turns[^1].Steps[0];
        Assert.True(step.Ok, step.Digest);
    }

    [Fact]
    public async Task AppliesBothProposalsWhenTheFirstSaveSeatsCutEdges()
    {
        var connector = new ScriptedConnector([Reply("Here are two clips.", true,
            TimelineCall(new()
            {
                ["newClip"] = new JsonObject { ["title"] = "First clip", ["kind"] = "stretch" },
                ["parts"] = new JsonArray(new JsonObject { ["startWord"] = 0, ["endWord"] = 5 }),
                ["cuts"] = new JsonArray(new JsonObject { ["startWord"] = 1, ["endWord"] = 1, ["kind"] = "other", ["reason"] = "Trim an aside." }),
                ["reason"] = "Use the opening."
            }),
            TimelineCall(new()
            {
                ["newClip"] = new JsonObject { ["title"] = "Second clip", ["kind"] = "stretch" },
                ["parts"] = new JsonArray(new JsonObject { ["startWord"] = 6, ["endWord"] = 9 }),
                ["reason"] = "Use the next part."
            }))]);
        var session = Session(connector);
        var before = session.Project;
        var word = before.Transcript!.Words[1];
        var levels = Enumerable.Repeat(0.5f, (int)Math.Ceiling(before.Transcript.DurationSeconds / 0.01)).ToArray();
        Array.Fill(levels, 0.01f, levels.Length * 4 / 5, levels.Length - levels.Length * 4 / 5);
        Array.Fill(levels, 0.01f, (int)Math.Round((word.End + 0.06) / 0.01), 3);
        var envelopes = new Dictionary<string, AudioEnvelope> { [before.Media.Source.ContentKey] = new(48_000, 0.01, levels) };
        IReadOnlyDictionary<string, double>? seatedEdges = null;
        session.SaveProposal = candidate =>
        {
            if (seatedEdges is not null) return candidate;
            var saved = CutEdges.Finalize(before, candidate, envelopes);
            seatedEdges = saved.Edits.CutEdges;
            return saved;
        };

        await session.SendAsync(new("Make two clips", []), Cancellation);

        var firstStep = session.Project.AgentThread!.Turns[^1].Steps[0];
        Assert.True(firstStep.Ok, firstStep.Digest);
        Assert.Contains(word.Id, session.Project.Edits.CutWordIds);
        Assert.NotEmpty(Assert.IsAssignableFrom<IReadOnlyDictionary<string, double>>(seatedEdges));
        Assert.Contains(session.Project.Edits.Clips, clip => clip.Title == "Second clip");
    }

    [Theory]
    [InlineData("bookkeeping")]
    [InlineData("word")]
    [InlineData("cut")]
    [InlineData("clip")]
    public async Task GuardsProposalInputsWhileTheConnectorIsRunning(string change)
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var session = Session(new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Here is the cut", true, Proposal()), model);
            }
        }));

        var sending = session.SendAsync(new("Make a cut", []), Cancellation);
        await entered.Task.WaitAsync(Cancellation);
        var updated = session.Project;
        var transcript = updated.Transcript!;
        var edits = updated.Edits;
        session.UpdateProject(change switch
        {
            "word" => updated with { Transcript = transcript with { Words = [transcript.Words[0] with { Text = "changed" }, .. transcript.Words.Skip(1)] } },
            "cut" => updated with { Edits = edits with { CutWordIds = [.. edits.CutWordIds, transcript.Words[0].Id] } },
            "clip" => updated with { Edits = edits with { Clips = [edits.Clips[0] with { Title = "Renamed clip" }, .. edits.Clips.Skip(1)] } },
            _ => updated with { ModifiedAt = updated.ModifiedAt.AddMinutes(1), AgentThread = new("updated-thread", AgentMode.Propose, []) }
        });
        release.SetResult();
        await sending;

        var turn = session.Project.AgentThread!.Turns[^1];
        var step = Assert.Single(turn.Steps);
        if (change == "bookkeeping")
        {
            Assert.True(step.Ok, step.Digest);
            Assert.True(turn.IsPending);
        }
        else
        {
            Assert.False(step.Ok);
            Assert.Contains("stale: the words changed", step.Digest);
        }
    }

    [Theory]
    [InlineData(null)]
    [InlineData(3)]
    [InlineData(8)]
    public async Task GuardsLaterProposalAfterReadingFrames(int? editedWord)
    {
        JsonObject ProposalFor(string title, int start, int end) => TimelineCall(new()
        {
            ["newClip"] = new JsonObject { ["title"] = title, ["kind"] = "stretch" },
            ["parts"] = new JsonArray(new JsonObject { ["startWord"] = start, ["endWord"] = end }),
            ["reason"] = "Use this part."
        });
        var frames = new JsonObject { ["tool"] = "read_frames", ["args"] = new JsonObject { ["times"] = new JsonArray(0.2) } };
        var connector = new ScriptedConnector([Reply("Here are the cuts.", true,
            ProposalFor("First cut", 0, 2), frames, ProposalFor("Second cut", 3, 7))]);
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/story-clips/story-project.voxclip"));
        var source = new FileInfo(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "media", "counter-1080p.mp4"));
        var key = await new ProjectStore().ComputeContentKeyAsync(source.FullName, null, Cancellation);
        project = project with { Media = project.Media with { Source = project.Media.Source with
            { AbsolutePath = source.FullName, SizeBytes = source.Length, ContentKey = key } } };
        AgentChatSession session = null!;
        session = new(project, FixtureLoader.SharedRoot, connector, "fixture", decodeFrames: (_, _, _) =>
        {
            if (editedWord is int index)
            {
                var updated = session.Project;
                var transcript = updated.Transcript!;
                var words = transcript.Words.ToArray();
                words[index] = words[index] with { Text = "edited outside chat" };
                session.UpdateProject(updated with { Transcript = transcript with { Words = words } });
            }
            return [];
        });
        await session.SendAsync(new("Make two cuts", []), Cancellation);

        var steps = session.Project.AgentThread!.Turns.Last().Steps;
        Assert.Equal(3, steps.Count);
        Assert.True(steps[0].Ok, steps[0].Digest);
        Assert.True(steps[1].Ok, steps[1].Digest);
        Assert.Contains(session.Project.Edits.Clips, clip => clip.Title == "First cut");
        Assert.True(steps[2].Ok == (editedWord is null), steps[2].Digest);
        Assert.Equal(editedWord is null, session.Project.Edits.Clips.Any(clip => clip.Title == "Second cut"));
        if (editedWord is int changed)
        {
            Assert.Contains("stale: the words changed", steps[2].Digest);
            Assert.Equal("edited outside chat", session.Project.Transcript!.Words[changed].Text);
        }
    }

    [Fact]
    public async Task PersistsMacLaneAndExactTimeAttachmentsWithoutRequiringNewFields()
    {
        AgentContext[] contexts = [new(AgentContextKind.Recording, SourceKey: "source"),
            new(AgentContextKind.LaneItem, ClipId: "clip", ItemId: "music-1", ItemKind: "music"),
            new(AgentContextKind.TimeRange, SourceKey: "source", StartSeconds: 3.125, EndSeconds: 8.875)];
        var session = Session(new ScriptedConnector([Reply("Ready")]));
        await session.SendAsync(new("Check these attachments", contexts), Cancellation);

        var serialized = ProjectSerialization.Serialize(session.Project);
        var reopened = ProjectSerialization.Deserialize(serialized);
        Assert.Equal(contexts, Assert.Single(reopened.AgentThread!.Turns).Request.Context);
        var saved = JsonNode.Parse(serialized)!["agentThread"]!["turns"]![0]!["request"]!["context"]!.AsArray();
        Assert.True(JsonNode.DeepEquals(saved, JsonNode.Parse("""
            [{"kind":"recording","sourceKey":"source"},{"kind":"laneItem","clipId":"clip","itemId":"music-1","itemKind":"music"},
             {"kind":"timeRange","sourceKey":"source","startSeconds":3.125,"endSeconds":8.875}]
            """)));

        var schema = JsonNode.Parse(FixtureLoader.ReadText("schemas/project.schema.json"))!["$defs"]!["agentContext"]!;
        Assert.Equal("kind", Assert.Single(schema["required"]!.AsArray())!.GetValue<string>());
        var properties = schema["properties"]!.AsObject();
        foreach (var context in saved)
        {
            Assert.Contains(properties["kind"]!["enum"]!.AsArray(), kind => JsonNode.DeepEquals(kind, context!["kind"]));
            foreach (var (key, _) in context!.AsObject()) Assert.True(properties.ContainsKey(key), key);
        }
        Assert.Equal("string", properties["itemId"]!["anyOf"]![0]!["type"]!.GetValue<string>());
        Assert.Equal("string", properties["itemKind"]!["anyOf"]![0]!["type"]!.GetValue<string>());
        Assert.Equal("number", properties["startSeconds"]!["anyOf"]![0]!["type"]!.GetValue<string>());
        Assert.Equal("number", properties["endSeconds"]!["anyOf"]![0]!["type"]!.GetValue<string>());
    }

    [Fact]
    public async Task PersistsPointToLinksBeyondTheTruncatedStepDigest()
    {
        var target = new string('p', 200);
        var call = new JsonObject { ["tool"] = "point_to", ["args"] = new JsonObject { ["panel"] = "rewrite", ["target"] = target } };
        var session = Session(new ScriptedConnector([Reply("Open Rewrite", true, call)]));
        await session.SendAsync(new("Where is Rewrite?", []), Cancellation);

        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.DoesNotContain(target, Assert.Single(turn.Steps).Digest);
        var reopened = ProjectSerialization.Deserialize(ProjectSerialization.Serialize(session.Project));
        var wire = JsonNode.Parse(ProjectSerialization.Serialize(reopened))!;
        var saved = Assert.Single(wire["agentThread"]!["turns"]!.AsArray())!;
        var links = Assert.IsType<JsonArray>(saved["links"]);
        var link = Assert.Single(links)!;
        Assert.Equal("rewrite", link["panel"]!.GetValue<string>());
        Assert.Equal("Open Rewrite", link["label"]!.GetValue<string>());
        Assert.Equal(target, link["target"]!.GetValue<string>());
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task OmitsAbsentAndEmptyTurnLinksWhenRoundTripping(bool includeEmptyLinks)
    {
        var session = Session(new ScriptedConnector([Reply("Ready")]));
        await session.SendAsync(new("Tell me about the clip", []), Cancellation);

        var wire = JsonNode.Parse(ProjectSerialization.Serialize(session.Project))!;
        var turn = Assert.Single(wire["agentThread"]!["turns"]!.AsArray())!.AsObject();
        Assert.False(turn.ContainsKey("links"));
        if (includeEmptyLinks) turn["links"] = new JsonArray();
        var reopened = ProjectSerialization.Deserialize(wire.ToJsonString());
        var saved = JsonNode.Parse(ProjectSerialization.Serialize(reopened))!;
        Assert.False(Assert.Single(saved["agentThread"]!["turns"]!.AsArray())!.AsObject().ContainsKey("links"));
    }

    [Fact]
    public async Task QuotesATimelineRewriteOnItsActualClipAndWords()
    {
        var story = JsonNode.Parse(FixtureLoader.ReadText("fixtures/clips-mode/harness-proposal-cases.json"))!["story"]!.DeepClone().AsObject();
        var connector = new ScriptedConnector([Reply("Ready", true, TimelineCall(story))]);
        var session = Session(connector);
        await session.SendAsync(new("Suggest a new opening", []), Cancellation);

        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var offer = Assert.Single(turn.Offers);
        Assert.Equal(AgentOfferKind.Revoice, offer.Kind);
        Assert.Equal(AgentOfferState.Offered, offer.State);
        Assert.Equal("Start here", offer.Brief);
        Assert.Equal(Assert.Single(session.Project.Edits.Clips, clip => clip.Title == "Result first").Id, offer.Target);
        Assert.Equal(ProjectClock.Build(session.Project).Words[14].Id, Assert.Single(offer.Words!));
    }

    [Fact]
    public async Task ReportsTheAppliedTargetsAndChangesUnderTheSameProposalId()
    {
        var call = TimelineCall(JsonNode.Parse("""
            {"newClip":{"kind":"stretch","title":"A new clip"},"reason":"Make a clip.","parts":[{"startWord":14,"endWord":16}]}
            """)!.AsObject());
        var connector = new ScriptedConnector([Reply("Working", false, call), Reply("Ready")]);
        var session = Session(connector);
        await session.SendAsync(new("Make a clip", []), Cancellation);

        var result = ToolResult(connector.Requests[1]);
        var proposalId = result["proposal"]!["id"]!.GetValue<string>();
        var clipId = Assert.Single(session.Project.Edits.Clips, clip => clip.Title == "A new clip").Id;
        Assert.StartsWith($"harness-{proposalId}-", clipId);
        Assert.Equal(clipId, Assert.Single(result["clipIds"]!.AsArray())!.GetValue<string>());
        var change = Assert.Single(Assert.Single(session.Project.AgentThread!.Turns).Changes);
        var reported = Assert.Single(result["changes"]!.AsArray())!;
        Assert.Equal(change.Id, reported["id"]!.GetValue<string>());
        Assert.Equal(change.Patch.Select(patch => patch.Path), reported["paths"]!.AsArray().Select(path => path!.GetValue<string>()));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    [InlineData(true, true)]
    public async Task RevisesANewClipByIdOrReplacement(bool replace, bool hasPaidLipsync = false)
    {
        string? clipId = null;
        JsonObject CreateClip(string title, int start, int end) => new()
        {
            ["newClip"] = new JsonObject { ["kind"] = "stretch", ["title"] = title }, ["reason"] = "Make a clip.",
            ["parts"] = new JsonArray(new JsonObject { ["startWord"] = start, ["endWord"] = end })
        };
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(Reply("A new clip", true,
                TimelineCall(hasPaidLipsync ? CreateClip("Original", 0, 8) : CreateClip("Original", 14, 16))), model)),
            (_, model, _) => Task.FromResult(Completion(Reply("Revised", true, TimelineCall(replace
                ? (hasPaidLipsync ? CreateClip("Revised", 0, 1) : CreateClip("Revised", 15, 17))
                : new() { ["clipId"] = clipId, ["title"] = "Revised", ["reason"] = "Improve the title." }, "t1")), model))
        });
        var voiced = hasPaidLipsync ? ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/voice-lab/lipsync-render-v3.voxclip")) : null;
        var session = voiced is null ? Session(connector)
            : new AgentChatSession(voiced with { VoiceLab = voiced.VoiceLab with { Segments = [] } }, FixtureLoader.SharedRoot, connector, "fixture");
        var existing = session.Project.Edits.Clips.Select(clip => clip.Id).ToHashSet();
        await session.SendAsync(new("Make a clip", []), Cancellation);
        var creation = Assert.Single(Assert.Single(Assert.IsType<AgentThread>(session.Project.AgentThread).Turns).Steps);
        Assert.True(creation.Ok, creation.Digest);
        clipId = Assert.Single(session.Project.Edits.Clips, clip => !existing.Contains(clip.Id)).Id;
        if (voiced is not null) session.UpdateProject(session.Project with { VoiceLab = voiced.VoiceLab });
        await session.SendAsync(new("Revise the clip", []), Cancellation);

        var revised = Assert.Single(session.Project.Edits.Clips, clip => !existing.Contains(clip.Id));
        Assert.Equal(hasPaidLipsync ? "Original" : "Revised", revised.Title);
        Assert.Equal(!replace || hasPaidLipsync, revised.Id == clipId);
        var pending = Assert.Single(session.Project.AgentThread!.Turns, turn => turn.IsPending);
        Assert.Equal("t1", pending.Id);
        var step = Assert.Single(session.Project.AgentThread.Turns[^1].Steps);
        Assert.Equal(!hasPaidLipsync, step.Ok);
        if (voiced is not null)
        {
            Assert.Contains("paid voice work", step.Digest);
            Assert.Equal(voiced.VoiceLab.Segments.Select(segment => segment.Id), session.Project.VoiceLab.Segments.Select(segment => segment.Id));
        }
    }

    [Fact]
    public async Task RefusedReplacementLeavesThePendingRevisionUnchanged()
    {
        var creation = TimelineCall(JsonNode.Parse("""
            {"newClip":{"kind":"stretch","title":"Original"},"reason":"Make a clip.","parts":[{"startWord":14,"endWord":16}]}
            """)!.AsObject());
        var revision = TimelineCall(JsonNode.Parse("""
            {"clipId":"clip-2f1c","title":"Replacement","reason":"Replace the clip with this one.",
             "edits":[{"op":"trim","item":"clip:missing","edge":"start","toWord":16}]}
            """)!.AsObject(), "t1");
        revision["args"]!["timelines"]!.AsArray().Add(JsonNode.Parse("""
            {"newClip":{"kind":"stretch","title":"Another clip"},"reason":"Make another clip.","parts":[{"startWord":15,"endWord":17}]}
            """));
        var session = Session(new ScriptedConnector([Reply("Created", true, creation), Reply("Revised", true, revision)]));
        await session.SendAsync(new("Make a clip", []), Cancellation);
        var before = session.Project;
        Assert.Contains(before.Edits.Clips, clip => clip.Title == "Original");

        await session.SendAsync(new("Revise the clip", []), Cancellation);

        Assert.Equal(before.Edits.Clips, session.Project.Edits.Clips);
        Assert.Equal(before.AgentThread!.Turns[0], session.Project.AgentThread!.Turns[0]);
        var step = Assert.Single(session.Project.AgentThread.Turns[^1].Steps);
        Assert.False(step.Ok);
        Assert.Contains("Select an item on this timeline", step.Digest);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ChecksBeforeDone(bool explicitly)
    {
        var vectors = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/check-cases.json"))!["cases"]!.AsArray();
        var empty = vectors.Single(node => node!["id"]!.GetValue<string>() == "empty")!;
        var project = ProjectSerialization.Deserialize(empty["project"]!.ToJsonString());
        var check = new JsonObject
        {
            ["tool"] = "check", ["args"] = new JsonObject { ["clipId"] = project.Edits.Clips[0].Id, ["targets"] = new JsonArray() }
        };
        var connector = new ScriptedConnector([Reply("Ready.", true, explicitly ? [check] : [])]);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new("Check this clip", []), Cancellation);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        var result = Assert.IsType<AgentCheck>(turn.Check);
        Assert.False(result.Ok);
        Assert.Equal("The clip has nothing to play.", Assert.Single(result.Lines));
        if (explicitly) Assert.Contains(turn.Steps, step => step.Tool == "check" && step.Ok);
    }

    [Fact]
    public async Task RechecksTheReplacementClipWithTheExplicitTargets()
    {
        string? originalId = null;
        JsonObject CreateClip(string title, int start, int end) => new()
        {
            ["newClip"] = new JsonObject { ["kind"] = "stretch", ["title"] = title }, ["reason"] = $"Make {title}.",
            ["parts"] = new JsonArray(new JsonObject { ["startWord"] = start, ["endWord"] = end })
        };
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            (_, model, _) => Task.FromResult(Completion(Reply("Created", true, TimelineCall(CreateClip("Original", 14, 16))), model)),
            (_, model, _) => Task.FromResult(Completion(Reply("Revised", true,
                new JsonObject { ["tool"] = "check", ["args"] = new JsonObject { ["clipId"] = originalId, ["targets"] = new JsonArray("9:16") } },
                TimelineCall(CreateClip("Replacement", 15, 17), "t1")), model))
        });
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var calls = new List<string>();
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", check: (snapshot, id, targets) =>
        {
            var title = snapshot.Edits.Clips.SingleOrDefault(clip => clip.Id == id)?.Title ?? "Missing clip";
            var line = $"{title}:{string.Join(',', targets)}";
            calls.Add(line);
            return System.Text.Json.JsonSerializer.SerializeToElement(new { ok = true, lines = new[] { line } });
        });
        await session.SendAsync(new("Make a clip", []), Cancellation);
        originalId = session.Project.Edits.Clips.Single(clip => clip.Title == "Original").Id;
        session.LiveContext = new(ClipId: originalId);
        calls.Clear();

        await session.SendAsync(new("Revise the clip for X", []), Cancellation);

        Assert.DoesNotContain(session.Project.Edits.Clips, clip => clip.Id == originalId);
        Assert.Equal(new[] { "Original:9:16", "Replacement:9:16,X" }, calls);
        Assert.Equal("Replacement:9:16,X", Assert.Single(session.Project.AgentThread!.Turns[^1].Check!.Lines));
    }

    [Theory]
    [InlineData(true, "X", 2, "1.25:X")]
    [InlineData(false, "YouTube", 2, "1:YouTube,X")]
    [InlineData(false, "X", 1, "1:X")]
    [InlineData(false, "9:16", 1, "1:9:16", "Check this clip in 9:16")]
    [InlineData(true, "9:16", 2, "1.25:9:16,X")]
    public async Task ReusesOnlyACheckThatMatchesTheFinalClipAndTargets(bool edit, string target, int checks, string finalLine,
        string request = "Get the clip ready for X")
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var clipId = project.Edits.Clips[0].Id;
        var calls = new List<string>();
        var check = new JsonObject { ["tool"] = "check", ["args"] = new JsonObject { ["clipId"] = clipId, ["targets"] = new JsonArray(target) } };
        var speed = TimelineCall(new() { ["clipId"] = clipId, ["reason"] = "Keep it brief.", ["speed"] = new JsonObject { ["rate"] = 1.25 } });
        var connector = new ScriptedConnector([Reply("Ready.", true, edit ? [check, speed] : [check])]);
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture", context: new(ClipId: clipId),
            check: (snapshot, id, targets) =>
            {
                var rate = ClipControlsProject.Controls(id, snapshot)?.Speed ?? 1;
                var line = FormattableString.Invariant($"{rate}:{string.Join(',', targets)}");
                calls.Add(line);
                return System.Text.Json.JsonSerializer.SerializeToElement(new { ok = true, lines = new[] { line } });
            });
        await session.SendAsync(new(request, []), Cancellation);

        Assert.Equal(finalLine, Assert.Single(Assert.Single(session.Project.AgentThread!.Turns).Check!.Lines));
        Assert.Equal(checks, calls.Count);
    }

    /// <summary>#114 V10: a turn that ends with a question is finalized like a finished one. A check made before an edit on
    /// the same clip is run again, so its card shows the final clip, and the summary keeps the question.</summary>
    [Fact]
    public async Task AQuestionRefreshesAStaleCheckBeforeItEndsTheTurn()
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));
        var clipId = project.Edits.Clips[0].Id;
        var check = new JsonObject { ["tool"] = "check", ["args"] = new JsonObject { ["clipId"] = clipId, ["targets"] = new JsonArray("X") } };
        var speed = TimelineCall(new() { ["clipId"] = clipId, ["reason"] = "Keep it brief.", ["speed"] = new JsonObject { ["rate"] = 1.25 } });
        var asking = Reply("Ready.", false, check, speed);
        asking["question"] = new JsonObject { ["text"] = "Keep it?", ["answers"] = new JsonArray("Yes", "No") };
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, new ScriptedConnector([asking]), "fixture",
            context: new(ClipId: clipId), check: (snapshot, id, targets) =>
            {
                var rate = ClipControlsProject.Controls(id, snapshot)?.Speed ?? 1;
                var line = FormattableString.Invariant($"{rate}:{string.Join(',', targets)}");
                return System.Text.Json.JsonSerializer.SerializeToElement(new { ok = true, lines = new[] { line } });
            });
        await session.SendAsync(new("Check the clip for X", []), Cancellation);

        Assert.IsType<AgentChatSession.SessionStatus.Waiting>(session.Status);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.Equal("1.25:X", Assert.Single(turn.Check!.Lines));
        Assert.Contains("Keep it?", turn.Summary, StringComparison.Ordinal);
    }

    [Fact]
    public async Task DeliversRefusalsAndStopsAtTheStepBudget()
    {
        var connector = new ScriptedConnector(new JsonNode?[]
        {
            Reply("Working", done: false, ExportCall()),
            Reply("Working", done: false, ExportCall()),
            Reply("No export was made.")
        });
        var session = Session(connector, budget: 2);

        var toolSteps = new List<int>();
        session.OnChange = () =>
        {
            if (session.Activity.ActiveStep is { Ordinal: > 0 } step && (toolSteps.Count == 0 || toolSteps[^1] != step.Ordinal))
                toolSteps.Add(step.Ordinal);
        };
        await session.SendAsync(new("Export this", []), Cancellation);

        Assert.Equal(new[] { 1, 2 }, toolSteps);
        Assert.Equal(new AgentChatSession.SessionStatus.Budget(2), session.Activity.State);
        Assert.NotNull(session.Activity.StartedAt);
        Assert.Null(session.Activity.ActiveStep);
        Assert.Empty(session.Activity.ThoughtSummary);
        Assert.Equal(new[] { "export", "export" }, session.Activity.FinishedSteps.Select(step => step.Step.LabelKey));
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("Unknown tool: export", connector.Requests[^1].Instruction);
        Assert.Equal(new AgentChatSession.SessionStatus.Budget(2), session.Status);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.Equal(AgentTurnState.Stopped, turn.State);
        Assert.Equal(new[] { false, false }, turn.Steps.Select(step => step.Ok));
        Assert.Empty(turn.Changes);

        await session.ResumeAsync(ct: Cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Finished>(session.Status);
        Assert.Equal(turn.Id, Assert.Single(session.Project.AgentThread!.Turns).Id);
    }

    [Fact]
    public async Task SteersTheNextRequestAndQueuesTheNextTurn()
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Working", done: false), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Ready"), model)),
            (_, model, _) => Task.FromResult(Completion(Reply("Ready"), model))
        });
        var session = Session(connector);
        var sending = session.SendAsync(new("Start", []), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try
        {
            await session.SendAsync(new("Queued separately", []), Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
            await session.SteerAsync(new("Change direction", []), Cancellation).WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        Assert.Equal(3, connector.Requests.Count);
        Assert.Contains("The user added while you worked:\n", connector.Requests[1].Instruction);
        Assert.Contains("Change direction", connector.Requests[1].Instruction);
        Assert.DoesNotContain("Queued separately", connector.Requests[1].Instruction);
        Assert.Equal(new[] { "Start", "Queued separately" }, session.Project.AgentThread!.Turns.Select(turn => turn.Request.Text));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task RunsUndeliveredSteersBeforeQueuedTurns(bool done)
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Last reply", done), model);
            },
            (_, model, _) => Task.FromResult(Completion(Reply("Follow-up done"), model)),
            (_, model, _) => Task.FromResult(Completion(Reply("Follow-up done"), model)),
            (_, model, _) => Task.FromResult(Completion(Reply("Queued done"), model))
        });
        var session = Session(connector, budget: 1);
        var sending = session.SendAsync(new("Start", []), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        try
        {
            await session.SteerAsync(new("Change direction", []), Cancellation);
            await session.SteerAsync(new("Change tone", []), Cancellation);
            await session.SendAsync(new("Queued separately", []), Cancellation);
        }
        finally { release.SetResult(); }
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        Assert.Equal(["Start", "Change direction", "Change tone", "Queued separately"], session.Project.AgentThread!.Turns.Select(turn => turn.Request.Text));
        Assert.Equal(4, connector.Requests.Count);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task StopDuringPreflightHoldsTheInFlightRequestAndTheQueue(bool ready)
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector([Reply("First done"), Reply("Queued done"), Reply("Next done")])
        {
            StatusProbe = async (count, ct) =>
            {
                if (count != 1) return new ConnectorStatus.Ready();
                entered.SetResult();
                await release.Task.WaitAsync(ct);
                return ready ? new ConnectorStatus.Ready() : new ConnectorStatus.Unavailable("Offline");
            }
        };
        var session = Session(connector);
        var sending = session.SendAsync(new("First request", []), Cancellation);
        await entered.Task.WaitAsync(Cancellation);
        await session.SendAsync(new("Queued request", []), Cancellation);
        session.Stop();
        release.SetResult();
        await sending;
        await session.WaitUntilIdleAsync(Cancellation);

        // One Stop reaches idle and never loses input (#112): the checking request and the queued one stay saved behind
        // Run on, in the order they were sent.
        Assert.Empty(connector.Requests);
        Assert.True(session.NeedsResume);
        Assert.Equal(["First request", "Queued request"], session.Project.AgentThread!.Turns.Select(turn => turn.Request.Text));
        Assert.Equal(["First request", "Queued request"], session.QueuedRequests.Select(item => item.Request.Text));
        await session.SendAsync(new("Next request", []), Cancellation);
        Assert.Equal(["First request", "Queued request", "Next request"], session.Project.AgentThread!.Turns.Select(turn => turn.Request.Text));
        Assert.Null(session.ResumeQueued());
        await session.WaitUntilIdleAsync(Cancellation);
        Assert.Equal(3, connector.Requests.Count);
    }

    [Fact]
    public async Task DiscardsTheInFlightReplyOnStop()
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var connector = new ScriptedConnector(new ScriptedConnector.Reply[]
        {
            async (_, model, cancellationToken) =>
            {
                entered.SetResult();
                await release.Task.WaitAsync(cancellationToken);
                return Completion(Reply("Never display this", true, ExportCall()), model);
            }
        });
        var session = Session(connector);
        var sending = session.SendAsync(new("Start", []), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        session.Stop();
        release.SetResult();
        await sending.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);

        Assert.IsType<AgentChatSession.SessionStatus.Stopped>(session.Status);
        var turn = Assert.Single(session.Project.AgentThread!.Turns);
        Assert.Empty(turn.Steps);
        Assert.Empty(turn.Summary);
    }

    [Fact]
    public async Task CorrectsAnInvalidReplyThenChecksAnUnsupportedClaimOnce()
    {
        var connector = new ScriptedConnector(new JsonNode?[] { null, Reply("Added music."), Reply("Added music.") });
        var session = Session(connector, budget: 1);

        await session.SendAsync(new("Find a soundtrack", []), Cancellation);

        Assert.Equal(3, connector.Requests.Count);
        Assert.Contains("did not match agent_step", connector.Requests[1].Instruction);
        Assert.Contains("no music change was made", connector.Requests[2].Instruction);
        Assert.Equal(new[] { "Claude said it added music, but nothing changed there." },
            Assert.Single(session.Project.AgentThread!.Turns).Check?.Lines);
    }

    [Fact]
    public async Task WrappedProposalKeepsItsClipTarget()
    {
        var timeline = new JsonObject { ["clipId"] = "clip-2f1c", ["title"] = "Paper moon", ["reason"] = "Name the cut." };
        var call = new JsonObject { ["tool"] = "propose_timeline", ["args"] = new JsonObject { ["timelines"] = new JsonArray(timeline) } };
        var session = SyntheticSession(new ScriptedConnector([Reply("Proposed a title.", true, call)]));

        await session.SendAsync(new("Name the cut", []), TestContext.Current.CancellationToken);

        Assert.Equal("clip-2f1c", Assert.Single(session.Activity.FinishedSteps).Step.TargetClipId);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task FreshPreflightDoesNotReusePreviousTurn(bool stopping)
    {
        var entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var call = new JsonObject { ["tool"] = "read_transcript", ["args"] = new JsonObject() };
        var session = SyntheticSession(new ScriptedConnector([Reply("Read the cut.", true, call)])
        {
            StatusProbe = async (count, ct) =>
            {
                if (count == 1) return new ConnectorStatus.Ready();
                entered.SetResult();
                await release.Task.WaitAsync(ct);
                return stopping ? new ConnectorStatus.Ready() : new ConnectorStatus.Unavailable("Offline");
            },
        });
        await session.SendAsync(new("Read the cut", []), Cancellation);
        Assert.NotNull(session.Activity.TurnId);
        Assert.NotNull(session.Activity.StartedAt);
        Assert.NotNull(session.Activity.EndedAt);
        Assert.Single(session.Activity.FinishedSteps);

        var sending = session.SendAsync(new("Check the cut", []), Cancellation);
        await entered.Task.WaitAsync(TimeSpan.FromSeconds(5), Cancellation);
        if (stopping) session.Stop();
        release.SetResult();
        await sending;

        Assert.Equal<AgentChatSession.SessionStatus>(stopping ? new AgentChatSession.SessionStatus.Stopped() :
            new AgentChatSession.SessionStatus.Unavailable(new ConnectorStatus.Unavailable("Offline")), session.Activity.State);
        Assert.Null(session.Activity.TurnId);
        Assert.Null(session.Activity.StartedAt);
        Assert.Null(session.Activity.EndedAt);
        Assert.Null(session.Activity.ActiveStep);
        Assert.Empty(session.Activity.FinishedSteps);
        Assert.Single(session.Project.AgentThread!.Turns, turn => turn.State != AgentTurnState.Queued);
        // Stop holds a request it caught during its check behind Run on (#112); a failed check hands it back.
        Assert.Equal(stopping ? ["Check the cut"] : [], session.QueuedRequests.Select(item => item.Request.Text));
    }

    [Fact]
    public async Task ASteerThatNeverReachedTheConnectorIsLeftOutOfTheResume()
    {
        var ct = TestContext.Current.CancellationToken;
        var fixture = JsonNode.Parse(FixtureLoader.ReadText("fixtures/agent-chat/replays/mark.json"))!;
        var marked = fixture["request"].Deserialize<AgentRequest>(JsonSerializerOptions.Web)!;
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var reading = Reply("Reading the clip.", false);
        var done = Reply("Done.");
        var connector = new ScriptedConnector([
            async (_, model, token) =>
            {
                started.TrySetResult();
                await release.Task.WaitAsync(token);
                return new RawCompletion(null, reading.DeepClone(), model, new StopKind.Complete(), null, null);
            },
            (_, model, _) => Task.FromResult(new RawCompletion(null, done.DeepClone(), model, new StopKind.Complete(), null, null)),
            (_, model, _) => Task.FromResult(new RawCompletion(null, done.DeepClone(), model, new StopKind.Complete(), null, null)),
        ]) { SupportsImages = true };
        var session = SyntheticSession(connector, budget: 2);
        session.MarkedFrame = (_, _) => throw new InvalidOperationException("The frame was not captured.");
        var running = session.SendAsync(new AgentRequest("Tighten the opening.", [], AgentAim.Clip(session.Project.Edits.Clips[0].Id)), ct);
        await started.Task.WaitAsync(TimeSpan.FromSeconds(5), ct);
        Assert.Null(await session.SteerAsync(new AgentRequest("Add a lower third.", [], marked.Aim), ct));
        release.TrySetResult();
        await running.WaitAsync(TimeSpan.FromSeconds(10), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        session.MarkedFrame = (_, _) => Task.FromResult<LlmImage?>(null);
        await session.ResumeAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        await session.WaitUntilIdleAsync(ct).WaitAsync(TimeSpan.FromSeconds(10), ct);
        var resumed = connector.Requests.Last(request => CurrentMessage(request.Instruction).Contains("Tighten the opening.", StringComparison.Ordinal));
        Assert.DoesNotContain("Add a lower third.", SteeringBlock(resumed.Instruction), StringComparison.Ordinal);
    }

    private static string CurrentMessage(string instruction)
    {
        const string marker = "CURRENT USER MESSAGE AND CONTEXT (data)\n";
        var start = instruction.IndexOf(marker, StringComparison.Ordinal);
        if (start < 0) return instruction;
        var rest = instruction[(start + marker.Length)..];
        var end = rest.IndexOf('\n');
        return end < 0 ? rest : rest[..end];
    }

    private static string SteeringBlock(string instruction)
    {
        const string marker = "The user added while you worked:\n";
        var start = instruction.IndexOf(marker, StringComparison.Ordinal);
        if (start < 0) return "";
        var rest = instruction[(start + marker.Length)..];
        var end = rest.IndexOf("\n\n", StringComparison.Ordinal);
        return end < 0 ? rest : rest[..end];
    }

    private static AgentChatSession SyntheticSession(ScriptedConnector connector, Func<TimeSpan, CancellationToken, Task>? delay = null, int budget = 8)
    {
        var session = Session(connector, budget, delay);
        var project = session.Project;
        var transcript = project.Transcript!;
        session.UpdateProject(project with { Transcript = transcript with { Words = transcript.Words.Select(word => word with { Text = "moon" }).ToArray() } });
        return session;
    }

    /// <summary>A look at a clip's finished picture has its own step label (scene plan, package 2), and Windows answers that
    /// the step needs the Mac, in the words of the other Mac-only steps.</summary>
    [Fact]
    public async Task AFinishedPictureLookHasItsOwnLabelAndSaysItNeedsTheMac()
    {
        var look = new JsonObject
        {
            ["tool"] = "read_frames",
            ["args"] = new JsonObject { ["times"] = new JsonArray(6.0), ["picture"] = "finished", ["clipId"] = "clip-2f1c" }
        };
        var connector = new ScriptedConnector(new JsonNode?[]
        {
            Reply("Checking the finished picture.", done: false, look),
            Reply("Looking at the finished picture needs the Mac app.")
        });
        var session = Session(connector);
        await session.SendAsync(new("Show me how the clip looks.", [], AgentAim.Clip("clip-2f1c")), Cancellation);

        Assert.Equal(new[] { "read_frames.finished" }, session.Activity.FinishedSteps.Select(step => step.Step.LabelKey));
        Assert.Equal(2, connector.Requests.Count);
        Assert.Contains("This step needs VoxClip for Mac", connector.Requests[^1].Instruction);
    }

    private static AgentChatSession Session(ScriptedConnector connector, int budget = 8, Func<TimeSpan, CancellationToken, Task>? delay = null) => new(
        ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip")),
        FixtureLoader.SharedRoot, connector, "fixture", stepBudget: budget, delay: delay);

    private static JsonObject Reply(string say, bool done = true, params JsonNode[] calls) =>
        new() { ["say"] = say, ["calls"] = new JsonArray(calls), ["done"] = done };

    private static JsonObject Proposal(string? font = null)
    {
        var args = new JsonObject
        {
            ["newClip"] = new JsonObject { ["kind"] = "stretch", ["title"] = "Updated cut" },
            ["parts"] = new JsonArray(new JsonObject { ["startWord"] = 14, ["endWord"] = 15 }),
            ["reason"] = "Use the opening."
        };
        if (font is not null) args["font"] = new JsonObject { ["family"] = font, ["weight"] = 400 };
        return new() { ["tool"] = "propose_timeline", ["args"] = args };
    }

    private static JsonObject ExportCall() => new() { ["tool"] = "export", ["args"] = new JsonObject() };

    private static JsonNode ToolResult(LlmRequest request)
    {
        var block = request.Instruction.Split("\n\n").Single(section => section.StartsWith("TOOL CALLS AND RESULTS THIS TURN", StringComparison.Ordinal));
        return Assert.Single(JsonNode.Parse(block[(block.IndexOf('\n') + 1)..])!.AsArray())!["result"]!;
    }

    private static JsonObject TimelineCall(JsonObject timeline, string? revises = null)
    {
        var args = new JsonObject { ["timelines"] = new JsonArray(timeline) };
        if (revises is not null) args["revises"] = revises;
        return new() { ["tool"] = "propose_timeline", ["args"] = args };
    }

    private static RawCompletion Completion(JsonNode reply, string model) => new(null, reply, model, new StopKind.Complete(), null, null);
}
