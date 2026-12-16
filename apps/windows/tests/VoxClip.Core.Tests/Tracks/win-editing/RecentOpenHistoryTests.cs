using VoxClip.Core.Domain.Shared;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinEditing;

public sealed class RecentOpenHistoryTests
{
    [Fact]
    public void RecordsRoundTripsMovesAndCapsLocalLastOpenedTimestamps()
    {
        Assert.Equal("ui.recentOpenedAt", RecentOpenHistory.SettingsKey);
        var @base = new DateTimeOffset(2026, 10, 25, 16, 0, 0, TimeSpan.Zero);
        var history = new RecentOpenHistory();
        history.Record(@"C:\Takes\Small Hours.voxclip", @base);
        history.Record(@"C:\Takes\Room Between.voxclip", @base.AddMinutes(2));
        var decoded = RecentOpenHistory.Parse(history.Serialize());
        Assert.Equal(@base, decoded.OpenedAt(@"c:\takes\small hours.voxclip"));
        Assert.Equal(@base.AddMinutes(2), decoded.OpenedAt(@"C:\Takes\Room Between.voxclip"));

        decoded.Move(@"C:\Takes\Small Hours.voxclip", @"C:\Takes\Small Hours v2.voxclip", @base.AddMinutes(4));
        Assert.Null(decoded.OpenedAt(@"C:\Takes\Small Hours.voxclip"));
        Assert.Equal(@base.AddMinutes(4), decoded.OpenedAt(@"C:\Takes\Small Hours v2.voxclip"));

        decoded.Remove(@"C:\Takes\Room Between.voxclip");
        Assert.Null(decoded.OpenedAt(@"C:\Takes\Room Between.voxclip"));

        var many = new RecentOpenHistory();
        for (var index = 0; index < 60; index++)
            many.Record($@"C:\Takes\Take {index}.voxclip", @base.AddMinutes(index));
        var capped = RecentOpenHistory.Parse(many.Serialize());
        Assert.Equal(RecentOpenHistory.MaxEntries, capped.Entries.Count);
        Assert.Null(capped.OpenedAt(@"C:\Takes\Take 0.voxclip"));
        Assert.NotNull(capped.OpenedAt(@"C:\Takes\Take 59.voxclip"));
    }

    [Fact]
    public void ContinueOpenedLineUsesLastOpenedAndFallsBackHonestlyToEdited()
    {
        var today = new DateTimeOffset(2026, 10, 26, 12, 0, 0, TimeSpan.Zero);
        var yesterday = today.AddDays(-1);
        var friday = today.AddDays(-3);
        var dec12 = today.AddDays(-14);
        string Relative(DateTimeOffset date, DateTimeOffset _) =>
            date == today ? "Today" : date == yesterday ? "Yesterday" : date == friday ? "Friday" : "Dec 12";

        Assert.Equal("Last opened today", RecentOpenHistory.ContinueOpenedLine(today, dec12, false, today, Relative));
        Assert.Equal("Last opened yesterday", RecentOpenHistory.ContinueOpenedLine(yesterday, dec12, false, today, Relative));
        Assert.Equal("Last opened Friday", RecentOpenHistory.ContinueOpenedLine(friday, dec12, false, today, Relative));
        Assert.Equal("Last opened Dec 12", RecentOpenHistory.ContinueOpenedLine(dec12, today, false, today, Relative));
        Assert.Equal("Edited today", RecentOpenHistory.ContinueOpenedLine(null, today, false, today, Relative));
        Assert.Equal("Edited yesterday", RecentOpenHistory.ContinueOpenedLine(null, yesterday, false, today, Relative));
        Assert.Equal("Edited Dec 12", RecentOpenHistory.ContinueOpenedLine(null, dec12, false, today, Relative));
        Assert.Equal("Open now", RecentOpenHistory.ContinueOpenedLine(dec12, dec12, true, today, Relative));
    }

    [Fact]
    public void FormatsFullTakeTagContinueSummaryAndCardMeta()
    {
        Assert.Equal("FULL TAKE / 02:36", RecentOpenHistory.FullTakeTag(156));
        Assert.Equal("FULL TAKE / 00:45", RecentOpenHistory.FullTakeTag(45));
        Assert.Equal("FULL TAKE / 1:01:01", RecentOpenHistory.FullTakeTag(3661));
        Assert.Equal("FULL TAKE", RecentOpenHistory.FullTakeTag(null));
        Assert.Equal("FULL TAKE", RecentOpenHistory.FullTakeTag(-1));
        Assert.Equal("FULL TAKE", RecentOpenHistory.FullTakeTag(double.PositiveInfinity));
        Assert.Equal("FULL TAKE", RecentOpenHistory.FullTakeTag(double.NaN));
        Assert.Equal("FULL TAKE / 596523:14:07", RecentOpenHistory.FullTakeTag(1e30));
        Assert.Equal("596523:14:07", RecentOpenHistory.ShortDuration(1e30));
        Assert.Equal("0:00", RecentOpenHistory.ShortDuration(double.PositiveInfinity));

        Assert.Equal("3 clips · 2:36 edited", RecentOpenHistory.ContinueSummary(3, 156, 200));
        Assert.Equal("1 clip · 0:45 edited", RecentOpenHistory.ContinueSummary(1, 45, 90));
        Assert.Equal("No clips yet · 2:36", RecentOpenHistory.ContinueSummary(0, null, 156));
        Assert.Equal("2 clips", RecentOpenHistory.ContinueSummary(2, null, null));

        Assert.Equal("5 clips · Today", RecentOpenHistory.CardMeta(5, "Today", false));
        Assert.Equal("1 clip · Yesterday", RecentOpenHistory.CardMeta(1, "Yesterday", false));
        Assert.Equal("No clips yet · Dec 12", RecentOpenHistory.CardMeta(0, "Dec 12", false));
        Assert.Equal("3 clips · Open now", RecentOpenHistory.CardMeta(3, "Today", true));
    }
}
