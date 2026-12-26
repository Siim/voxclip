using System.Text.Json;
using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>A proposal never lands on an effect by its position (scene plan, package 2, look and fix), as on the Mac. Planned
/// effect and punch-in ids count from 0 in every proposal, so a later proposal never takes an id the project already uses for
/// another item; a fix that proposes this turn's text again replaces it, and nothing kept or made by the creator is touched.
/// The final summary is checked against the titles the turn added.</summary>
[Trait("Track", "win-ai")]
public sealed class AgentChatProposalIdsTests
{
    private const string Clip = "clip-2f1c";
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

    private static ClipProject Fixture() =>
        ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));

    private static JsonObject Effect(string kind, int start, int end, string? text = null, bool bottom = false, double? scale = null)
    {
        var fields = new JsonObject { ["kind"] = kind, ["startWord"] = start, ["endWord"] = end, ["reason"] = "Name it." };
        if (text is not null) fields["text"] = text;
        if (bottom) fields["region"] = new JsonObject { ["x"] = 0.3, ["y"] = 0.8, ["width"] = 0.4, ["height"] = 0.1 };
        if (scale is { } value) fields["scale"] = value;
        return fields;
    }

    private static JsonObject Propose(JsonObject[] effects, params JsonObject[] edits)
    {
        var args = new JsonObject { ["clipId"] = Clip, ["reason"] = "On screen.", ["effects"] = new JsonArray([.. effects]) };
        if (edits.Length > 0) args["edits"] = new JsonArray([.. edits]);
        return new JsonObject { ["tool"] = "propose_timeline", ["args"] = args };
    }

    private static JsonObject Reply(string say, bool done, params JsonNode[] calls) =>
        new() { ["say"] = say, ["calls"] = new JsonArray(calls), ["done"] = done };

    private static JsonObject[] Titles() => [Effect("motionTitle", 9, 11, "The main point"), Effect("motionTitle", 13, 16, "What comes next")];

    private static async Task<(AgentChatSession Session, IReadOnlyList<string> Requests)> TurnAsync(ClipProject project, params JsonObject[] replies)
    {
        var connector = new ScriptedConnector(replies.Cast<JsonNode?>().ToArray());
        var session = new AgentChatSession(project, FixtureLoader.SharedRoot, connector, "fixture");
        await session.SendAsync(new("Put the words on screen.", [], AgentAim.Clip(Clip)), Cancellation);
        return (session, connector.Requests.Select(request => request.Instruction).ToArray());
    }

    /// <summary>One turn of scripted proposals, then an answer; every proposal must apply.</summary>
    private static async Task<AgentChatSession> RunAsync(ClipProject project, params JsonObject[] proposals)
    {
        var (session, requests) = await TurnAsync(project, [.. proposals.Select(proposal => Reply("Working on it.", false, proposal)), Reply("Done.", true)]);
        var steps = session.Project.AgentThread!.Turns[^1].Steps;
        Assert.True(proposals.Length + 1 == requests.Count, string.Join(" | ", steps.Select(step => $"{step.Tool} {step.Ok}: {step.Digest}")));
        Assert.All(steps, step => Assert.True(step.Ok, step.Digest));
        return session;
    }

    private static string? Text(JsonElement effect) => effect.TryGetProperty("text", out var text) ? text.GetString() : null;

    private static JsonElement[] Of(ClipProject project, string kind) => project.ClipEffects
        .Where(effect => effect.GetProperty("clipId").GetString() == Clip && effect.GetProperty("kind").GetString() == kind)
        .OrderBy(effect => effect.GetProperty("start").GetDouble()).ToArray();

    private static string?[] Texts(ClipProject project, string kind = "title") => Of(project, kind).Select(Text).ToArray();

    private static JsonElement Title(ClipProject project, string text) => Assert.Single(Of(project, "title"), effect => Text(effect) == text);

    private static bool AtBottom(JsonElement effect) => effect.TryGetProperty("rect", out var rect) && rect.GetProperty("y").GetDouble() > 0.5;

    private static ClipProject WithKeptTitle(out JsonElement kept)
    {
        kept = JsonSerializer.SerializeToElement(new JsonObject
        {
            ["id"] = $"{Clip}-plan-fx-0", ["clipId"] = Clip, ["kind"] = "title", ["start"] = 5.9, ["end"] = 6.9, ["text"] = "Kept title",
            ["position"] = "top"
        });
        return ClipEffects.Adding([kept], Fixture());
    }

    [Theory]
    [InlineData("The main point")]
    [InlineData("What comes next")]
    public async Task AFixOfOneTitleReplacesThatTitleAndKeepsTheOther(string moved)
    {
        var (start, end) = moved == "The main point" ? (9, 11) : (13, 16);
        var session = await RunAsync(Fixture(), Propose(Titles()), Propose([Effect("motionTitle", start, end, moved, bottom: true)]));
        Assert.Equal(["The main point", "What comes next"], Texts(session.Project));
        var fixedTitle = Title(session.Project, moved);
        Assert.True(AtBottom(fixedTitle));
        Assert.False(AtBottom(Title(session.Project, moved == "The main point" ? "What comes next" : "The main point")));
        var changes = session.Project.AgentThread!.Turns[^1].Changes;
        Assert.Equal(2, changes.Count);
        var prefix = $"/clipEffects[id={fixedTitle.GetProperty("id").GetString()}]";
        Assert.NotEmpty(changes[^1].Patch);
        Assert.All(changes[^1].Patch, patch => Assert.StartsWith(prefix, patch.Path, StringComparison.Ordinal));
    }

    [Theory]
    [InlineData("Main point")]
    [InlineData("The main point")]
    public async Task AFixThatDeletesTheOldTitleAndAddsANewOneKeepsTheNewOne(string text)
    {
        var first = await RunAsync(Fixture(), Propose(Titles()));
        var old = Title(first.Project, "The main point").GetProperty("id").GetString();
        var session = await RunAsync(Fixture(), Propose(Titles()),
            Propose([Effect("motionTitle", 9, 11, text, bottom: true)], new JsonObject { ["op"] = "delete", ["item"] = $"effect:{old}" }));
        Assert.Equal(new[] { text, "What comes next" }.Order(), Texts(session.Project).Order());
        Assert.True(AtBottom(Title(session.Project, text)));
    }

    [Fact]
    public async Task AnEarlierTitleIsNeverOverwrittenByANewEffectsNumber()
    {
        var session = await RunAsync(WithKeptTitle(out var kept), Propose([Effect("lowerThird", 13, 16, "Ada Example")]));
        Assert.Contains(session.Project.ClipEffects, effect => JsonElement.DeepEquals(effect, kept));
        Assert.Equal(["Ada Example"], Texts(session.Project, "lowerThird"));
        Assert.Equal(["Kept title"], Texts(session.Project));
    }

    [Fact]
    public async Task APunchInAtAnotherTimeIsNotRefusedForAnEarlierOnesNumber()
    {
        var earlier = new MotionCue($"{Clip}-plan-fx-0", Clip, 5.9, 6.5, [new MotionKeyframe(0, 1.1, 0.5, 0.5), new MotionKeyframe(1, 1.1, 0.5, 0.5)]);
        var project = ClipAutopilotMapping.AddingMotionCue(earlier, Fixture());
        Assert.NotNull(project);
        var session = await RunAsync(project, Propose([Effect("punchIn", 14, 15, scale: 1.1)]));
        var cues = session.Project.MotionCues.Where(cue => cue.ClipID == Clip).ToArray();
        Assert.Equal(2, cues.Length);
        Assert.Contains(cues, cue => cue.Id == earlier.Id && cue.SourceStart == earlier.SourceStart && cue.SourceEnd == earlier.SourceEnd);
    }

    [Fact]
    public async Task UndoOfEachChangeBringsBackWhatWasThereBeforeIt()
    {
        var original = Fixture();
        var session = await RunAsync(original, Propose(Titles()), Propose([Effect("motionTitle", 13, 16, "What comes next", bottom: true)]));
        var project = session.Project;
        var turn = project.AgentThread!.Turns[^1];
        var (titles, fix) = (turn.Changes[0].Id, turn.Changes[1].Id);
        var withoutFix = AgentTurns.Undo(project, AgentTurns.PlanUndo(project, turn.Id, fix));
        Assert.Equal(["The main point", "What comes next"], Texts(withoutFix));
        Assert.DoesNotContain(withoutFix.ClipEffects, AtBottom);
        var plan = AgentTurns.PlanUndo(withoutFix, turn.Id, titles);
        var bare = AgentTurns.Undo(withoutFix, plan, confirmed: plan.RequiresConfirmation);
        Assert.Empty(original.ClipEffects);
        Assert.Empty(bare.ClipEffects);
        var both = AgentTurns.PlanUndo(project, turn.Id, titles);
        Assert.Equal([fix], both.Dependants.Select(dependant => dependant.ChangeId));
        var undone = AgentTurns.Undo(project, both, confirmed: true);
        Assert.Empty(undone.ClipEffects);
    }

    [Fact]
    public void ACommandLineProposalNeverOverwritesAnEarlierEffect()
    {
        var project = WithKeptTitle(out var kept);
        var args = Propose([Effect("motionTitle", 13, 16, "What comes next")])["args"]!;
        var proposal = new HarnessProposal(HarnessTimeline.ReadSeries(JsonSerializer.SerializeToElement(args)), project);
        var reviewed = proposal.Review(project, FixtureLoader.SharedRoot).Project;
        Assert.Contains(reviewed.ClipEffects, effect => JsonElement.DeepEquals(effect, kept));
        Assert.Equal(["Kept title", "What comes next"], Texts(reviewed));
    }

    [Fact]
    public async Task AddedTitlesMatchTheTitlesTheProposalAdded()
    {
        var (session, requests) = await TurnAsync(Fixture(), Reply("Adding the titles.", false, Propose(Titles())), Reply("Added two titles.", true));
        Assert.Equal(2, requests.Count);
        Assert.DoesNotContain(requests, request => request.Contains("Your summary mentions", StringComparison.Ordinal));
        Assert.Equal("Added two titles.", session.Project.AgentThread!.Turns[^1].Summary);
    }

    [Fact]
    public async Task ATitleTheTurnDidntAddStillGetsTheRetry()
    {
        var (_, requests) = await TurnAsync(Fixture(), Reply("Adding the name.", false, Propose([Effect("lowerThird", 13, 16, "Ada Example")])),
            Reply("Added a title.", true), Reply("Added a lower third with the name.", true));
        Assert.Equal(3, requests.Count);
        Assert.Contains("Your summary mentions title, but no title change was made.", requests[2], StringComparison.Ordinal);
    }
}
