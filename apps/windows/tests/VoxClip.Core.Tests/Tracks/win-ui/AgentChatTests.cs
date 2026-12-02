#if WIN_UI_TESTS
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Tests.Tracks.WinAi;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests;

public sealed class AgentChatTests
{
    [Fact]
    public void ChatStartsSelectedAndSelectingAnotherTabLeavesJobsOpen()
    {
        var tabs = new RightColumnTabs();
        Assert.Equal(RightColumnTabs.Chat, tabs.Selected);
        Assert.Equal(["Chat", "Captions", "Music"], tabs.Available);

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
        Assert.Equal(RightColumnTabs.Chat, tabs.Selected);
        Assert.False(tabs.Select("Rewrite"));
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
        var chat = new AgentChatViewModel(() => project, (_, _) => false, openOffer: (item, _) =>
        {
            clicks.Add(item.Id);
            return Task.CompletedTask;
        }, cap: () => (1m, 2m));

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
        Assert.Equal("1 step · 2 s", folded.FoldedStepsLabel);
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

    private static Project Basis() => ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/projects/clip-from-long-take.voxclip"));

    private static AgentTurn Turn() => new("turn", AgentTurnKind.Agent, DateTimeOffset.UnixEpoch, new("Edit this", []),
        "claude-code", "fixture", "Changed the edit", [], AgentTurnState.Pending, [], [], []);
}
#endif
