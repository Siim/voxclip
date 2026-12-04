#if WIN_UI_TESTS
using System.Text.Json;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Ui.Tests;

public sealed class HarnessReviewTests
{
    [Fact]
    public void KeepingACompanionStoryAndItsRecordingTakesOneUndo()
    {
        using var input = FixtureLoader.ReadJson("fixtures/recordings/harness-cases.json");
        var vector = input.RootElement;
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText($"fixtures/recordings/{vector.GetProperty("project").GetString()}"));
        var transcript = Assert.Single(project.Media.SpokenSources!).Transcript;
        transcript = transcript with { Engine = transcript.Engine with { Id = TranscriptEngine.Whispercpp } };
        project = project with
        {
            Media = project.Media with { SpokenSources = null }, SchemaVersion = 6,
            Transcript = project.Transcript! with { Engine = project.Transcript.Engine with { Id = TranscriptEngine.Whispercpp } },
            Edits = project.Edits with { Clips = [], ActiveClipId = null }
        };
        using var review = new ReviewProject(ProjectSerialization.Serialize(project));
        review.Stage(vector.GetProperty("timeline").GetRawText());
        var pending = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path));
        Assert.Null(review.Editor.KeepHarnessTimeline(pending, review.Path, FixtureLoader.SharedRoot, 0, out var assets, out var rewrites, transcript, -3.2));
        Assert.Empty(assets);
        Assert.Empty(rewrites);
        Assert.Equal(-3.2, Assert.Single(review.Editor.Project.Media.SpokenSources!).GainDb);
        Assert.Equal(-3.2, review.Editor.RecordingRegions[1].GainDb);
        Assert.Equal(new[] { "w1", "r2.w1" }, Assert.Single(review.Editor.Project.Edits.Clips).PlayParts.Select(part => part.StartWordId));
        Assert.Null(review.Editor.ReadHarnessProposal(review.Path));
        review.Editor.Undo();
        Assert.Null(review.Editor.Project.Media.SpokenSources);
        Assert.Empty(review.Editor.Project.Edits.Clips);
        Assert.False(review.Editor.CanUndo);
    }

    [Fact]
    public void ARefusedTimelineEditBlocksTheRowAndKeepsTheWholeProjectUnchanged()
    {
        using var review = new ReviewProject();
        const string edit = """{"op":"trim","item":"clip:clip-2f1c","edge":"start","toWord":10}""";
        review.Stage($$"""{"clipId":"clip-2f1c","reason":"Trim the opening.","edits":[{{edit}},{"op":"delete","items":["missing"]}]}""");
        var pending = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path));
        const string refusal = "Select an item on this timeline.";
        Assert.Equal(refusal, review.Editor.DescribeHarnessProposal(pending, FixtureLoader.SharedRoot).Blocked);
        Assert.Equal(refusal, Assert.Throws<HarnessTimelineEditException>(() =>
            review.Editor.KeepHarnessProposal(pending, review.Path, FixtureLoader.SharedRoot)).Message);
        Assert.Same(review.Original, review.Editor.Project);
        Assert.False(review.Editor.CanUndo);
        Assert.True(pending.Matches(review.Editor.ReadHarnessProposal(review.Path)));
        review.Editor.DismissHarnessProposal(pending, review.Path);

        review.Stage($$"""{"clipId":"clip-2f1c","reason":"Trim the opening.","edits":[{{edit}}]}""");
        var trim = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path));
        Assert.Null(review.Editor.KeepHarnessProposal(trim, review.Path, FixtureLoader.SharedRoot));
        Assert.Equal("w11", review.Editor.Project.Edits.Clips[0].StartWordId);
        review.Editor.Undo();
        Assert.Equal(review.Original.Edits.Clips[0], review.Editor.Project.Edits.Clips[0]);
        Assert.False(review.Editor.CanUndo);
    }

    [Theory]
    [InlineData(true, null)]
    [InlineData(false, null)]
    [InlineData(false, "write")]
    [InlineData(false, "cancel")]
    [InlineData(false, "write", true)]
    public async Task ChatIllustrationRecordsTheChargeEvenWhenTheAssetCannotBePlaced(bool handEdit, string? failure, bool saveFails = false)
    {
        using var review = new ReviewProject();
        var editor = review.Editor;
        var clip = editor.Project.Edits.Clips[0].Id;
        var offer = new AgentOffer("offer", AgentOfferKind.Illustration, "Illustrate", "0.05", AgentOfferState.Offered, Target: clip);
        var turn = new AgentTurn("turn", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Edit this", []),
            "claude-code", "fixture", "Offered an illustration", [], AgentTurnState.Pending, [], [offer], []);
        Assert.True(editor.ReplaceChatProject(AgentTurns.Record(turn, editor.Project, "thread"), "Chat update"));
        var imageFile = $"{editor.Project.Id}/illustration-{new string('f', 64)}.png";
        var sent = 0;
        var saves = 0;
        Exception? purchaseError = failure switch
        {
            "write" => new IOException("Fixture could not save the PNG."),
            "cancel" => new OperationCanceledException(),
            _ => null
        };
        editor.SaveProjectWork = () =>
        {
            Assert.True(editor.HasProjectWorkInFlight);
            Assert.Equal(0.03m, AgentOffers.Spent(editor.Project));
            saves++;
            return saveFails ? Task.FromException(new IOException("Fixture could not save the project.")) : Task.CompletedTask;
        };
        var leave = new ProjectLeaveBoundary(editor);
        Exception? refused = null;
        editor.AskClaudeServices = new()
        {
            Ask = (_, _) => throw new InvalidOperationException("No connector request expected."),
            Available = () => true,
            CostLine = () => "Fixture only",
            Assets = new(0.03m, _ => Task.FromResult<string?>("fixture"), (_, _) => null,
                (_, _, _) => throw new InvalidOperationException("No sound was requested."), async (_, _, _, accepted, _) =>
                {
                    sent++;
                    refused = await Record.ExceptionAsync(() => leave.BeginAsync(() => Task.CompletedTask));
                    leave.Resume();
                    accepted();
                    accepted();
                     if (purchaseError is not null) throw purchaseError;
                    if (handEdit)
                    {
                        var edited = editor.Project.Edits.Clips.Select(item => item.Id == clip ? item with { Title = "Hand edit" } : item).ToArray();
                        Assert.True(editor.ReplaceChatProject(editor.Project with { Edits = editor.Project.Edits with { Clips = edited } }, "Chat update"));
                    }
                    return JsonSerializer.SerializeToElement(new { id = offer.Id, clipId = clip, kind = "illustration", start = 1.0, end = 1.2, imageFile });
                })
        };
        var budget = new MakeItBudget(0.05m);
        var chat = new AgentChatViewModel(() => editor.Project, editor.ReplaceChatProject, cap: () => budget);
        var request = new ClipAutopilotAction.Asset(offer.Id, "illustration", clip, 1, 1.2, "A lighthouse");

        if (failure is null)
            Assert.Equal(!handEdit, await editor.BuyChatIllustrationAsync(offer, request, chat, TestContext.Current.CancellationToken));
        else
            Assert.Same(purchaseError, await Record.ExceptionAsync(() => editor.BuyChatIllustrationAsync(offer, request, chat, TestContext.Current.CancellationToken)));
        if (saveFails) Assert.StartsWith("Couldn't save this project.", editor.Notice);

        Assert.Equal(1, sent);
        Assert.Equal(!handEdit && failure is null, editor.Project.ClipEffects.Any(effect => effect.GetProperty("id").GetString() == offer.Id));
        if (handEdit) Assert.Equal("Hand edit", editor.Project.Edits.Clips[0].Title);
        var bought = Assert.Single(Assert.Single(editor.Project.AgentThread!.Turns).Offers);
        Assert.Equal((AgentOfferState.Bought, failure is null ? imageFile : null), (bought.State, bought.AssetId));
        Assert.Equal(0.03m, AgentOffers.Spent(editor.Project));
        Assert.IsType<ProjectLeaveHeldException>(refused);
        Assert.Equal(1, saves);
        Assert.False(editor.HasProjectWorkInFlight);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task TimelineIllustrationHoldsTheProjectOpenDuringGeneration(bool askClaude)
    {
        using var review = new ReviewProject();
        var editor = review.Editor;
        var leave = new ProjectLeaveBoundary(editor);
        var clip = editor.Project.Edits.Clips[0].Id;
        var request = new ClipAutopilotAction.Asset("art", "illustration", clip, 1, 1.2, "A lighthouse");
        var imageFile = $"{editor.Project.Id}/illustration-{new string('f', 64)}.png";
        Exception? refused = null;
        editor.AskClaudeServices = new()
        {
            Ask = (_, _) => throw new InvalidOperationException("No connector request expected."),
            Available = () => true,
            CostLine = () => "Fixture only",
            Assets = new(0.03m, _ => Task.FromResult<string?>("fixture"), (_, _) => null,
                (_, _, _) => throw new InvalidOperationException("No sound was requested."), async (_, _, _, accepted, _) =>
                {
                    refused = await Record.ExceptionAsync(() => leave.BeginAsync(() => Task.CompletedTask));
                    leave.Resume();
                    accepted();
                    return JsonSerializer.SerializeToElement(new { id = request.Id, clipId = clip, kind = "illustration", start = 1.0, end = 1.2, imageFile });
                })
        };
        if (askClaude)
        {
            editor.AskClaude.IllustrationReady = true;
            editor.AskClaude.Run = new("Illustrate", new(new AskClaudeSelection.Scope.Clip(clip), clip), "Clip");
            editor.AskClaude.Run.Rows.Add(new(new(request.Id, ClipAutopilotDecision.Overlay, request, ""), AskClaudeRowStatus.Asset, "Illustrate", "", null));
            await editor.ApplyAskAssetAsync(request.Id);
        }
        else Assert.True(await editor.ApplyHarnessAssetAsync(request, editor.Project, 0.03m, TestContext.Current.CancellationToken));

        Assert.IsType<ProjectLeaveHeldException>(refused);
        Assert.Single(editor.Project.ClipEffects);
    }

    [Fact]
    public async Task KeepingAnIllustrationDoesNotSendAndOnlyItsQuotedClickCanGenerate()
    {
        using var review = new ReviewProject();
        var sends = 0;
        review.Editor.AskClaudeServices = new AskClaudeServices
        {
            Ask = (_, _) => throw new InvalidOperationException("The harness must not ask the connector."),
            Available = () => true,
            CostLine = () => "Fixture only",
            Assets = new(0.03m, _ => Task.FromResult<string?>("fixture"), (_, _) => null,
                (_, _, _) => throw new InvalidOperationException("No sound was requested."), (_, _, _, accepted, _) =>
                {
                    accepted();
                    sends++;
                    return Task.FromResult(JsonSerializer.SerializeToElement(new
                    {
                        id = "fixture-illustration", clipId = "clip-2f1c", kind = "illustration", start = 1.0, end = 1.2,
                        imageFile = $"{review.Editor.Project.Id}/illustration-{new string('f', 64)}.png"
                    }));
                })
        };
        review.Stage("""
            {"clipId":"clip-2f1c","reason":"Show the scene.","effects":[{"kind":"illustration","startWord":9,"endWord":9,
                "prompt":"A lighthouse","reason":"Show the place."}]}
            """);
        var pending = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path));
        Assert.Null(review.Editor.KeepHarnessProposal(pending, review.Path, FixtureLoader.SharedRoot, out var assets));
        Assert.False(review.Editor.CanUndo);
        Assert.Equal(0, sends);
        var asset = Assert.Single(assets);
        var snapshot = review.Editor.Project;
        Assert.False(await review.Editor.ApplyHarnessAssetAsync(asset, snapshot, 0.01m, TestContext.Current.CancellationToken));
        Assert.Equal(0, sends);
        Assert.True(await review.Editor.ApplyHarnessAssetAsync(asset, snapshot, 0.03m, TestContext.Current.CancellationToken));
        Assert.Equal(1, sends);
        Assert.True(review.Editor.CanUndo);
    }

    [Fact]
    public void KeepingThePendingTimelineIsOneUndoableEditAndDoesNotGenerateMusic()
    {
        using var review = new ReviewProject();
        review.Stage();
        var pending = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path));
        var details = review.Editor.DescribeHarnessProposal(pending, FixtureLoader.SharedRoot);
        Assert.Null(details.Blocked);
        Assert.Equal("Make the point clear.", details.Reason);
        Assert.Contains("Title card “A faster edit”: Name the point.", details.Changes);
        Assert.Equal("A warm instrumental", details.MusicPrompt);
        Assert.StartsWith("$", details.MusicEstimate);

        var music = review.Editor.KeepHarnessProposal(pending, review.Path, FixtureLoader.SharedRoot);

        Assert.Equal(("clip-2f1c", "A warm instrumental"), (music?.ClipId, music?.Prompt));
        Assert.Equal("Keep timeline proposal", review.Editor.UndoActionName);
        Assert.Equal("A faster edit", review.Editor.Project.Edits.Clips[0].Title);
        Assert.Equal("titleCard", Assert.Single(review.Editor.Project.ClipEffects).GetProperty("template").GetProperty("name").GetString());
        Assert.Equal(review.Original.Music.ToArray(), review.Editor.Project.Music.ToArray());
        Assert.Equal(MusicPanelPhase.Idle, review.Editor.Music.Phase);
        Assert.Null(review.Editor.ReadHarnessProposal(review.Path));
        Assert.Equal(review.OriginalText, File.ReadAllText(review.Path));

        review.Editor.Undo();
        Assert.Equal(review.Original.Edits.Clips.ToArray(), review.Editor.Project.Edits.Clips.ToArray());
        Assert.Empty(review.Editor.Project.ClipEffects);
        Assert.False(review.Editor.CanUndo);
        Assert.Null(review.Editor.ReadHarnessProposal(review.Path));
    }

    [Fact]
    public void UnsavedEditsMakeTheProposalStaleButUndoCanDismissIt()
    {
        using var review = new ReviewProject();
        review.Stage();
        var pending = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path));
        Assert.True(review.Editor.Apply(new EditOperation.RenameClip("clip-2f1c", "Creator's edit")));
        var edited = review.Editor.Project;

        Assert.Contains("project changed", review.Editor.DescribeHarnessProposal(pending, FixtureLoader.SharedRoot).Blocked);
        Assert.Contains("project changed", Assert.Throws<HarnessException>(() =>
            review.Editor.KeepHarnessProposal(pending, review.Path, FixtureLoader.SharedRoot)).Message);
        Assert.Same(edited, review.Editor.Project);
        Assert.True(pending.Matches(review.Editor.ReadHarnessProposal(review.Path)));

        review.Editor.DismissHarnessProposal(pending, review.Path);
        Assert.Same(edited, review.Editor.Project);
        Assert.Null(review.Editor.ReadHarnessProposal(review.Path));
        review.Editor.Undo();
        Assert.False(review.Editor.CanUndo);
        Assert.Throws<HarnessException>(() => review.Editor.KeepHarnessProposal(pending, review.Path, FixtureLoader.SharedRoot));
        Assert.False(review.Editor.CanUndo);
    }

    [Fact]
    public void KeepAndUndoCannotConsumeAReplacementEvenWithTheSameId()
    {
        using var review = new ReviewProject();
        review.Stage();
        var pending = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path));
        var changed = pending.ToJson();
        changed["timelines"]![0]!["title"] = "Not the reviewed title";
        File.WriteAllText(review.Sidecar, changed.ToJsonString());

        Assert.Throws<HarnessException>(() => review.Editor.DismissHarnessProposal(pending, review.Path));
        Assert.Throws<HarnessException>(() => review.Editor.KeepHarnessProposal(pending, review.Path, FixtureLoader.SharedRoot));
        Assert.Equal(changed.ToJsonString(), File.ReadAllText(review.Sidecar));
        Assert.False(review.Editor.CanUndo);
    }

    [Fact]
    public void ReadOnlyAndBusyEditorsCannotKeepTheProposal()
    {
        using var review = new ReviewProject();
        review.Stage();
        var pending = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path));
        review.Editor.SetMediaUnavailable(true);
        Assert.Throws<HarnessException>(() => review.Editor.KeepHarnessProposal(pending, review.Path, FixtureLoader.SharedRoot));
        review.Editor.SetMediaUnavailable(false);
        review.Editor.Busy = true;
        Assert.Throws<HarnessException>(() => review.Editor.KeepHarnessProposal(pending, review.Path, FixtureLoader.SharedRoot));
        Assert.True(pending.Matches(review.Editor.ReadHarnessProposal(review.Path)));
        Assert.False(review.Editor.CanUndo);
    }

    [Fact]
    public void SelectingAnotherClipDoesNotInvalidateTheProposalOrSwitchTabsOnKeep()
    {
        using var review = new ReviewProject();
        review.Stage();
        var pending = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path));
        Assert.True(review.Editor.SetScope("clip-9a0b"));

        review.Editor.KeepHarnessProposal(pending, review.Path, FixtureLoader.SharedRoot);

        Assert.Equal("clip-9a0b", review.Editor.Project.Edits.ActiveClipId);
        Assert.Equal("A faster edit", review.Editor.Project.Edits.Clips[0].Title);
    }

    [Fact]
    public void AForeignOrMalformedSidecarCannotEditTheProject()
    {
        using var review = new ReviewProject();
        review.Stage();
        var wire = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path)).ToJson();
        wire["projectId"] = "a-different-project";
        File.WriteAllText(review.Sidecar, wire.ToJsonString());
        var foreign = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path));
        Assert.Throws<HarnessException>(() => review.Editor.KeepHarnessProposal(foreign, review.Path, FixtureLoader.SharedRoot));

        wire["approved"] = true;
        File.WriteAllText(review.Sidecar, wire.ToJsonString());
        Assert.Throws<HarnessException>(() => review.Editor.ReadHarnessProposal(review.Path));
        File.WriteAllBytes(review.Sidecar, new byte[HarnessProposal.MaximumBytes + 1]);
        Assert.Contains("too large", Assert.Throws<HarnessException>(() => review.Editor.ReadHarnessProposal(review.Path)).Message);
        Assert.False(review.Editor.CanUndo);
        Assert.Equal(review.OriginalText, File.ReadAllText(review.Path));
    }

    [Fact]
    public void ABriefWithoutFreeEditsDoesNotCreateAnUndoStep()
    {
        using var review = new ReviewProject();
        review.Stage("""{"clipId":"clip-2f1c","reason":"Set the mood.","generateMusic":"A warm instrumental"}""");
        var pending = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path));

        Assert.NotNull(review.Editor.KeepHarnessProposal(pending, review.Path, FixtureLoader.SharedRoot));
        Assert.Null(review.Editor.ReadHarnessProposal(review.Path));
        Assert.Same(review.Original, review.Editor.Project);
        Assert.False(review.Editor.CanUndo);
        Assert.Equal(MusicPanelPhase.Idle, review.Editor.Music.Phase);
    }

    [Fact]
    public void SeriesCanKeepAndDismissIndividualTimelinesWithOneUndoEach()
    {
        using var review = new ReviewProject();
        using var cases = FixtureLoader.ReadJson("fixtures/clips-mode/harness-proposal-cases.json");
        var story = HarnessTimeline.Read(cases.RootElement.GetProperty("story"));
        var title = HarnessTimeline.Read(JsonSerializer.SerializeToElement(new { clipId = "clip-2f1c", title = "A faster edit", reason = "Clarify the point." }));
        var series = new HarnessProposal([story, title, title], review.Original);
        File.WriteAllText(review.Sidecar, series.ToJson().ToJsonString());

        review.Editor.DismissHarnessProposal(series, review.Path, 2);
        var two = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path));
        Assert.Equal(2, two.Timelines.Count);
        Assert.False(review.Editor.CanUndo);
        Assert.Equal("Result first", review.Editor.DescribeHarnessProposal(two, FixtureLoader.SharedRoot, 0).ClipTitle);
        review.Editor.KeepHarnessTimeline(two, review.Path, FixtureLoader.SharedRoot, 1, out _, out _);
        Assert.Equal("A faster edit", review.Editor.Project.Edits.Clips[0].Title);
        var one = Assert.IsType<HarnessProposal>(review.Editor.ReadHarnessProposal(review.Path));
        Assert.Equal(two.ClipIdAt(0), one.ClipIdAt(0));
        Assert.Single(one.Timelines);

        review.Editor.KeepHarnessTimeline(one, review.Path, FixtureLoader.SharedRoot, 0, out _, out var rewrites);
        Assert.Equal("Result first", review.Editor.Project.Edits.Clips.Last().Title);
        Assert.Single(rewrites);
        Assert.Null(review.Editor.ReadHarnessProposal(review.Path));
        review.Editor.Undo();
        Assert.Equal(2, review.Editor.Project.Edits.Clips.Count);
        Assert.Equal("A faster edit", review.Editor.Project.Edits.Clips[0].Title);
        review.Editor.Undo();
        Assert.Equal(review.Original.Edits.Clips[0].Title, review.Editor.Project.Edits.Clips[0].Title);
    }

    private sealed class ReviewProject : IDisposable
    {
        private readonly DirectoryInfo folder = Directory.CreateTempSubdirectory("voxclip-harness-review-");
        public string OriginalText { get; }
        public string Path => System.IO.Path.Combine(folder.FullName, "fixture.voxclip");
        public string Sidecar => Path + ".proposal.json";
        public Project Original { get; }
        public EditorViewModel Editor { get; }

        public ReviewProject(string? originalText = null)
        {
            OriginalText = originalText ?? FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip");
            Original = ProjectSerialization.Deserialize(OriginalText);
            Editor = new(Original);
            File.WriteAllText(Path, OriginalText);
        }

        public void Stage(string? timeline = null)
        {
            using var raw = JsonDocument.Parse(timeline ?? """
                {"clipId":"clip-2f1c","reason":"Make the point clear.","title":"A faster edit","generateMusic":"A warm instrumental",
                 "effects":[{"kind":"motionTemplate","startWord":9,"endWord":10,"reason":"Name the point.",
                             "template":{"name":"titleCard","text":"A faster edit"}}]}
                """);
            File.WriteAllText(Sidecar, new HarnessProposal(HarnessTimeline.Read(raw.RootElement), Original).ToJson().ToJsonString());
        }

        public void Dispose() => folder.Delete(recursive: true);
    }
}
#endif
