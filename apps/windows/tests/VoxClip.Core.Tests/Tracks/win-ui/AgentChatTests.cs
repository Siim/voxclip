#if WIN_UI_TESTS
using VoxClip.App.ViewModels;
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
}
#endif
