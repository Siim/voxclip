using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinAi;

[Trait("Track", "win-ai")]
public sealed class AgentChatSessionTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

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

        await session.SendAsync(new("Export this", []), Cancellation);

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

    private static AgentChatSession Session(ScriptedConnector connector, int budget = 8) => new(
        ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip")),
        FixtureLoader.SharedRoot, connector, "fixture", stepBudget: budget);

    private static JsonObject Reply(string say, bool done = true, params JsonNode[] calls) =>
        new() { ["say"] = say, ["calls"] = new JsonArray(calls), ["done"] = done };

    private static JsonObject ExportCall() => new() { ["tool"] = "export", ["args"] = new JsonObject() };

    private static RawCompletion Completion(JsonNode reply, string model) => new(null, reply, model, new StopKind.Complete(), null, null);
}
