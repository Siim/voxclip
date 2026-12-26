using System.Text.Json.Nodes;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Project;
using VoxClip.Tests.Support;
using Xunit;
using ClipProject = VoxClip.Core.Domain.Shared.Project;

namespace VoxClip.Core.Tests.Tracks.WinAi;

/// <summary>The pictures' life (scene plan, package 2, review cause 4), as on the Mac: a look's pictures go out with the next
/// request and its retries only, a failed look leaves none, and done in the reply that looks waits until they were seen.</summary>
public sealed class AgentChatLookPicturesTests
{
    private static CancellationToken Cancellation => TestContext.Current.CancellationToken;

    private static JsonObject Reply(string say, bool done, params JsonNode[] calls) =>
        new() { ["say"] = say, ["calls"] = new JsonArray(calls), ["done"] = done };

    private static JsonObject Frames(double time) =>
        new() { ["tool"] = "read_frames", ["args"] = new JsonObject { ["times"] = new JsonArray(time) } };

    private static JsonObject ReadClips() => new() { ["tool"] = "read_clips", ["args"] = new JsonObject() };

    private static async Task<ClipProject> ProjectAsync()
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/story-clips/story-project.voxclip"));
        var source = new FileInfo(Path.Combine(FixtureLoader.SharedRoot, "fixtures", "media", "counter-1080p.mp4"));
        var key = await new ProjectStore().ComputeContentKeyAsync(source.FullName, null, Cancellation);
        return project with { Media = project.Media with { Source = project.Media.Source with
            { AbsolutePath = source.FullName, SizeBytes = source.Length, ContentKey = key } } };
    }

    /// <summary>Runs one request; each decoded frame is a new little picture, and a time past 100 s fails the read.</summary>
    private static async Task<(AgentChatSession Session, IReadOnlyList<LlmRequest> Requests, List<byte[]> Drawn)> RunAsync(params JsonObject[] replies)
    {
        var connector = new ScriptedConnector(replies.Cast<JsonNode?>().ToArray()) { SupportsImages = true };
        var drawn = new List<byte[]>();
        var session = new AgentChatSession(await ProjectAsync(), FixtureLoader.SharedRoot, connector, "fixture", decodeFrames: (_, times, _) =>
        {
            if (times.Any(time => time > 100)) throw new HarnessException("Give one to four project times inside a recording.");
            return times.Select(time =>
            {
                byte[] picture = [255, 216, (byte)(drawn.Count + 1), 255, 217];
                drawn.Add(picture);
                return new HarnessFrame(time, time, Convert.ToBase64String(picture));
            }).ToArray();
        });
        await session.SendAsync(new("Look at the clip.", []), Cancellation);
        return (session, connector.Requests, drawn);
    }

    private static string Log(AgentChatSession session) =>
        string.Join(" | ", session.Project.AgentThread!.Turns.Last().Steps.Select(step => $"{step.Tool} {step.Ok}: {step.Digest}"));

    /// <summary>Continue starts without pictures (review 2 of the finished picture, finding H), as on the Mac: a look in the
    /// last budgeted step waits, the project may change while the turn is paused, and Continue sends none of them; the
    /// look's result says they weren't shown.</summary>
    [Fact]
    public async Task ContinueDropsTheWaitingPicturesAndSaysSo()
    {
        var connector = new ScriptedConnector(new JsonNode?[] { Reply("Reading.", false, ReadClips()), Reply("Looking.", false, Frames(0.2)), Reply("Done.", true) })
            { SupportsImages = true };
        var session = new AgentChatSession(await ProjectAsync(), FixtureLoader.SharedRoot, connector, "fixture", stepBudget: 2,
            decodeFrames: (_, times, _) => times.Select(time => new HarnessFrame(time, time, Convert.ToBase64String(new byte[] { 255, 216, 1, 255, 217 }))).ToArray());
        await session.SendAsync(new("Look at the clip.", []), Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        Assert.IsType<AgentChatSession.SessionStatus.Budget>(session.Status);
        Assert.True(connector.Requests.Count == 2, Log(session));
        await session.ResumeAsync(Cancellation);
        await session.WaitUntilIdleAsync(Cancellation).WaitAsync(TimeSpan.FromSeconds(10), Cancellation);
        Assert.True(connector.Requests.Count == 3, Log(session));
        Assert.Empty(connector.Requests[2].Images);
        Assert.Contains(AgentChatSession.NotShownAfterContinue, connector.Requests[2].Instruction);
    }

    [Fact]
    public async Task ALooksPicturesGoWithTheNextRequestOnly()
    {
        var (session, requests, drawn) = await RunAsync(Reply("Looking.", false, Frames(0.2)), Reply("Reading.", false, ReadClips()), Reply("Done.", true));
        Assert.True(requests.Count == 3, Log(session));
        Assert.Equal([0, 1, 0], requests.Select(request => request.Images.Count));
        Assert.Equal(drawn, requests[1].Images.Select(image => image.Data));
    }

    [Fact]
    public async Task AFailedLookLeavesNoPicturesBehind()
    {
        var (session, requests, _) = await RunAsync(Reply("Looking.", false, Frames(0.2)), Reply("Looking further.", false, Frames(500)), Reply("Done.", true));
        Assert.True(requests.Count == 3, Log(session));
        Assert.Equal([0, 1, 0], requests.Select(request => request.Images.Count));
    }

    [Fact]
    public async Task DoneInTheReplyThatLooksWaitsUntilThePicturesAreSeen()
    {
        var (session, requests, drawn) = await RunAsync(Reply("It looks right.", true, Frames(0.2)), Reply("It looks right.", true));
        Assert.True(requests.Count == 2, Log(session));
        Assert.Equal([0, 1], requests.Select(request => request.Images.Count));
        Assert.Equal(drawn, requests[1].Images.Select(image => image.Data));
        Assert.Equal("It looks right.", session.Project.AgentThread!.Turns.Last().Summary);
    }
}
