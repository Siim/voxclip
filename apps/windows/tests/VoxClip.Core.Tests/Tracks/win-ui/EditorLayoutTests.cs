#if WIN_UI_TESTS
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using Xunit;

namespace VoxClip.Ui.Tests;

/// <summary>The editor layout rules of implementation step 7: delta §3.3, §3.5, §3.7 and §5.1.</summary>
public sealed class EditorLayoutTests
{
    [Theory]
    [InlineData(960, 48, true)]
    [InlineData(1100, 48, false)]
    [InlineData(1280, 224, false)]
    [InlineData(1440, 224, false)]
    public void ProjectsCollapseBeforePanelTabs(double windowWidth, double projectsWidth, bool panelMenu)
    {
        var layout = EditorLayout.WorkspaceLayout(windowWidth);
        Assert.Equal(panelMenu, layout.PanelMenu);
        Assert.Equal(projectsWidth, layout.ProjectsWidth);
        Assert.Equal(projectsWidth == 48, layout.ProjectsRail);
    }

    [Theory]
    [InlineData(960, 324)]
    [InlineData(1280, 404)]
    [InlineData(1440, 444)]
    public void ChatAndViewerKeepTheirSpace(double windowWidth, double expectedStageWidth)
    {
        var layout = EditorLayout.WorkspaceLayout(windowWidth);
        var editorWidth = windowWidth - layout.ProjectsWidth;
        var preferredStageWidth = EditorLayout.RightColumnWidth(windowWidth, 300, 560);
        var stage = EditorLayout.WorkspaceStageWidth(editorWidth, 420, 12, 300, preferredStageWidth);
        Assert.Equal(expectedStageWidth, stage);
        Assert.True(editorWidth - stage - 12 >= 420);
    }

    [Theory]
    [InlineData(1024, 768, 0, 1, 228, 120)]
    [InlineData(1024, 768, 0, 3, 228, 120)]
    [InlineData(1024, 768, 28, 1, 200, 120)]
    [InlineData(1024, 768, 28, 3, 200, 120)]
    [InlineData(760, 600, 0, 1, 104, 76)]
    [InlineData(760, 600, 0, 3, 104, 76)]
    [InlineData(760, 600, 28, 1, 104, 48)]
    [InlineData(760, 600, 28, 3, 104, 48)]
    public void ShortWindowsLeaveRoomForTheStagePanelAndTimeline(double windowWidth, double windowHeight, double noticeHeight, int recordings,
        double expectedTimeline, double expectedViewer)
    {
        var editorWidth = windowWidth - EditorLayout.WorkspaceLayout(windowWidth).ProjectsWidth;
        var minimumStageWidth = Math.Min(300, editorWidth - 420 - 12);
        var stageWidth = EditorLayout.WorkspaceStageWidth(editorWidth, 420, 12, minimumStageWidth,
            EditorLayout.RightColumnWidth(windowWidth, 300, 560));
        const double windowChromeAndClipStrip = 140;
        var stageChrome = 120 + noticeHeight;
        var availableHeight = windowHeight - windowChromeAndClipStrip;
        var tracks = TimelineLayout.Tracks(1);
        var timelineHeight = TimelineLayout.ToolbarHeight + tracks.Height + 1 + recordings * 18;

        var minimumTimelineHeight = TimelineLayout.ToolbarHeight + tracks.MinimumViewportHeight + 1;
        var layout = EditorLayout.WorkspaceStageHeights(stageWidth - 32, availableHeight, stageChrome, timelineHeight, minimumTimelineHeight);

        var panelHeight = availableHeight - stageChrome - layout.TimelineHeight - layout.ViewerHeight;
        Assert.Equal((expectedTimeline, expectedViewer, 160d), (layout.TimelineHeight, layout.ViewerHeight, panelHeight));
        Assert.True(layout.TimelineHeight - TimelineLayout.ToolbarHeight - 1 >= tracks.CaptionTop + tracks.CaptionHeight);
    }

    [Fact]
    public void MissingMediaNoticeDoesNotConsumeTheTranscriptBody()
    {
        var root = Path.GetDirectoryName(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR"))!;
        var page = System.Xml.Linq.XDocument.Load(Path.Combine(root, "apps/windows/src/VoxClip.WinUI/Pages/EditorPage.xaml"));
        var names = System.Xml.Linq.XNamespace.Get("http://schemas.microsoft.com/winfx/2006/xaml");
        System.Xml.Linq.XElement Find(string name) => Assert.Single(page.Descendants(), element => (string?)element.Attribute(names + "Name") == name);
        // The notice row above the right column holds each notice as its own bar (r24 D2).
        Assert.Equal(Find("CaptionsHost"), Find("EditorNotices").Parent);
        Assert.Equal(Find("EditorNotices"), Find("EditorNotice").Parent);
        Assert.DoesNotContain(Find("TranscriptPane"), Find("EditorNotice").Ancestors());
    }

    [Fact]
    public void ChatAndStageShareTheTimeline()
    {
        var root = Path.GetDirectoryName(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR"))!;
        var page = System.Xml.Linq.XDocument.Load(Path.Combine(root, "apps/windows/src/VoxClip.WinUI/Pages/EditorPage.xaml"));
        var names = System.Xml.Linq.XNamespace.Get("http://schemas.microsoft.com/winfx/2006/xaml");
        System.Xml.Linq.XElement Find(string name) => Assert.Single(page.Descendants(), element => (string?)element.Attribute(names + "Name") == name);
        var chat = Find("ChatHost");
        var stage = Find("StageRegion");
        var timeline = Find("TimelineHost");
        Assert.Equal(Find("WorkArea"), chat.Parent!.Parent);
        Assert.Equal(chat.Parent.Parent, stage.Parent);
        Assert.Equal(stage.Parent, timeline.Parent);
        Assert.Equal("3", (string?)timeline.Attribute("Grid.ColumnSpan"));
        Assert.Equal("420", (string?)Find("ChatColumn").Attribute("MinWidth"));
    }

    [Theory]
    [InlineData(1200, false, false, 380)]
    [InlineData(1199, true, false, 360)]
    [InlineData(1040, true, false, 360)]
    [InlineData(1039, true, true, 360)]
    [InlineData(960, true, true, 360)]
    public void ChatOverlaysExplorerBeforeCondensingEmptyLanes(double width, bool overlay, bool compact, double rightWidth)
    {
        Assert.Equal((overlay, compact, rightWidth), EditorLayout.ChatLayout(width));
        var geometry = new TimelineTrackGeometry(1, null, compact ? new HashSet<TimelineLane> { TimelineLane.V1, TimelineLane.A1 } : null);
        foreach (var lane in Enum.GetValues<TimelineLane>())
            Assert.Equal(compact && lane is not (TimelineLane.V1 or TimelineLane.A1), geometry.LaneHeight(lane) == 10);
    }

    [Theory]
    [InlineData(ExportAspect.Landscape)]
    [InlineData(ExportAspect.Portrait)]
    [InlineData(ExportAspect.Square)]
    [InlineData(ExportAspect.Source)]
    public void AllExportAspectsShareOneViewerEnvelopeAndOneMountedTransport(ExportAspect aspect)
    {
        foreach (var inner in new[] { 268.0, 316, 356, 528 })
        {
            var viewer = EditorLayout.Viewer(inner);
            Assert.Equal(inner, viewer.Width);
            Assert.Equal(9.0 / 16, viewer.Height / viewer.Width, 8);
        }
        Assert.Contains(aspect, EditorLayout.Frames);
        var root = Path.Combine(Path.GetDirectoryName(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR"))!, "apps/windows/src/VoxClip.WinUI");
        var page = File.ReadAllText(Path.Combine(root, "Pages/EditorPage.Integration.cs"));
        var pane = File.ReadAllText(Path.Combine(root, "Controls/PreviewPane.cs"));
        Assert.Contains("PreviewPane.Children.Remove(PreviewStage)", page);
        Assert.Contains("PreviewPane.Children.Remove(TransportRow)", page);
        Assert.Contains("viewerHost.Attach(PreviewStage, TransportRow)", page);
        Assert.Equal(1, page.Split("viewerHost.Attach(", StringSplitOptions.None).Length - 1);
        Assert.Contains("controls.VerticalAlignment = VerticalAlignment.Bottom", pane);
    }

    [Theory]
    [InlineData(268, 40, 216, 12, false)]
    [InlineData(267.9, 40, 216, 12, true)]
    [InlineData(356, 40, 320, 12, true)]
    [InlineData(356, 40, 280, 12, false)]
    [InlineData(268, 112, 152, 4, false)]
    [InlineData(268, 112, 160, 4, true)]
    [InlineData(268, 112, 191, 4, true)]
    [InlineData(528, 112, 236, 4, false)]
    [InlineData(268, 0, 252, 4, false)]
    public void RowFallbackUsesMeasuredContentNotAWindowBreakpoint(double available, double leading, double trailing, double gap, bool stacked) =>
        Assert.Equal(stacked, EditorLayout.StackMeasuredRow(available, leading, trailing, gap));

    /// <summary>Design §5.1 and §15: the transport keeps Back 32, a 40 round Play and Forward 32 at every column width, and
    /// leads; the AI modified tag, then the time, trail as one group that MeasuredRow moves under the transport when it
    /// doesn't fit beside it.</summary>
    [Fact]
    public void TheViewerBarLeadsWithFullSizeTargetsAndTrailsTheTagThenTheTime()
    {
        var root = Path.GetDirectoryName(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR"))!;
        System.Xml.Linq.XNamespace xaml = "http://schemas.microsoft.com/winfx/2006/xaml";
        var row = System.Xml.Linq.XDocument.Load(Path.Combine(root, "apps/windows/src/VoxClip.WinUI/Pages/EditorPage.xaml")).Descendants()
            .Single(element => (string?)element.Attribute(xaml + "Name") == "TransportRow");
        var children = row.Elements().ToArray();
        Assert.Equal(2, children.Length);
        var buttons = children[0].Elements().Where(element => element.Name.LocalName == "Button").ToArray();
        Assert.Equal(["TransportBack", "TransportPlay", "TransportForward"], buttons.Select(button => (string?)button.Attribute("AutomationProperties.AutomationId")));
        foreach (var (button, size) in buttons.Zip(new[] { "32", "40", "32" }))
        {
            Assert.Equal(size, (string?)button.Attribute("Width"));
            Assert.Equal(size, (string?)button.Attribute("Height"));
        }
        Assert.Equal("20", (string?)buttons[1].Attribute("CornerRadius"));
        Assert.Null(buttons[1].Attribute("Style"));
        Assert.Equal("{ThemeResource SubtleButtonStyle}", (string?)buttons[0].Attribute("Style"));
        Assert.Equal("{ThemeResource SubtleButtonStyle}", (string?)buttons[2].Attribute("Style"));
        Assert.Equal(["PreviewAskClaude", "AiModified", "TransportTime"], children[1].Elements().Select(element => (string?)element.Attribute(xaml + "Name")));
        Assert.Equal("Right", (string?)children[1].Attribute("HorizontalAlignment"));
    }

    [Fact]
    public void FitProbeRetainsBothBoundsAndAllRequiredWidthsAndStates()
    {
        var root = Path.GetDirectoryName(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR"))!;
        var page = File.ReadAllText(Path.Combine(root, "apps/windows/src/VoxClip.WinUI/Pages/EditorPage.NativeProbe.cs"));
        var probe = File.ReadAllText(Path.Combine(root, "apps/windows/src/VoxClip.WinUI/Pages/EditorPage.FitProbe.cs"));
        Assert.Contains("(1280, 800, 404", page);
        Assert.Contains("(1440, 900, 300", page);
        Assert.Contains("(1440, 900, 560", page);
        Assert.Contains("(760, 600, 300", page);
        Assert.Contains("9:59:59.9", page);
        Assert.Contains("ColumnBoundsGate.Assess", probe);
        Assert.Contains("ColumnBoundsGate.RequiredFailures", probe);
        Assert.Contains("ColumnBoundsGate.TransportFailures", probe);
        Assert.Contains("RequiredPeers = coverage", probe);
        Assert.Contains("UnmeasurablePeers = unmeasurable", probe);
        Assert.Contains("IScrollItemProvider", probe);
        Assert.Contains("ColumnFitState.Rewrite", page);
        Assert.Contains("ColumnFitState.FineTune", page);
        Assert.Contains("peer.GetChildren()", probe);
        Assert.Contains("if (text.IsTextTrimmed) failures.Add", probe);
        Assert.Contains("-right-column.png", probe);
    }

    [Fact]
    public void RewriteAndViewerToggleShareTheViewerRoute()
    {
        var root = Path.GetDirectoryName(Environment.GetEnvironmentVariable("VOXCLIP_SHARED_DIR"))!;
        var source = File.ReadAllText(Path.Combine(root, "apps/windows/src/VoxClip.WinUI/Pages/EditorPage.xaml.cs"));
        var opening = source[source.IndexOf("private async Task OpenRewriteAsync", StringComparison.Ordinal)..source.IndexOf("private void CutSelectionClicked", StringComparison.Ordinal)];
        Assert.Contains("SetViewerVisible(true)", opening);
        Assert.DoesNotContain("ShowViewer(true)", opening);
        var toggle = source[source.IndexOf("private void ViewerClicked", StringComparison.Ordinal)..source.IndexOf("private static double Token", StringComparison.Ordinal)];
        Assert.Contains("SetViewerVisible(Viewer.IsChecked == true)", toggle);
        Assert.Contains("PreviewPane.Visibility = FrameRow.Visibility = visible", toggle);
        Assert.DoesNotContain("RightPane.Visibility =", toggle);
    }

    // Tokens.xaml: VcSizeRightColumnMin, VcSizeRightColumnMax; Workspace.xaml: VcLayoutTranscriptMinWidth; the splitter is 12.
    private const double Min = 300, Max = 560, TranscriptMin = 588, Splitter = 12, Pane = 224;

    [Theory]
    [InlineData(1440, 444)]
    [InlineData(1280, 404)]
    [InlineData(1024, 340)]
    [InlineData(2400, 560)]
    public void RightColumnFollowsTheWindowWidth(double window, double expected) => Assert.Equal(expected, EditorLayout.RightColumnWidth(window, Min, Max));

    /// <summary>ui.rightColumnWidth: null until the user moves the splitter; the schema allows 240–720 and the column keeps
    /// its own 300–560.</summary>
    [Theory]
    [InlineData(null, null)]
    [InlineData(420.0, 420.0)]
    [InlineData(240.0, 300.0)]
    [InlineData(720.0, 560.0)]
    [InlineData(double.NaN, null)]
    public void AStoredRightColumnWidthKeepsTheColumnsRange(double? stored, double? expected) => Assert.Equal(expected, EditorLayout.StoredRightColumnWidth(stored, Min, Max));

    [Theory]
    [InlineData(347.6, 348.0)]
    [InlineData(300.0, 300.0)]
    [InlineData(120.0, 300.0)]
    [InlineData(900.0, 560.0)]
    [InlineData(double.PositiveInfinity, null)]
    public void MovingTheSplitterStoresAWholeWidthInTheColumnsRange(double width, double? expected)
    {
        var stored = EditorLayout.RightColumnWidthToStore(width, Min, Max);
        Assert.Equal(expected, stored);
        // What the splitter stores is a width the schema accepts and reads back unchanged.
        if (stored is { } value)
        {
            Assert.InRange(value, 240, 720);
            Assert.Equal(value, EditorLayout.StoredRightColumnWidth(value, Min, Max));
        }
    }

    [Theory]
    [InlineData(1440, true)]
    [InlineData(1280, true)]
    [InlineData(1150, false)]
    [InlineData(1024, false)]
    public void TheViewerCollapsesWhenTheTranscriptWouldDropBelowItsMinimum(double window, bool fits)
    {
        var right = EditorLayout.RightColumnWidth(window, Min, Max);
        Assert.Equal(fits, EditorLayout.TranscriptFits(window - Pane, Splitter, right, TranscriptMin));
    }

    [Fact]
    public void AtTheDefaultWidthsTheMeasuresMatchTheBoard()
    {
        Assert.Equal(640, 1280 - Pane - Splitter - EditorLayout.RightColumnWidth(1280, Min, Max));
        Assert.Equal(760, 1440 - Pane - Splitter - EditorLayout.RightColumnWidth(1440, Min, Max));
    }

    [Theory]
    [InlineData(355, 199.6875)]
    [InlineData(300, 168.75)]
    [InlineData(560, 315)]
    public void TheViewerFillsItsEnvelopeAtEverySupportedColumnWidth(double width, double height)
    {
        Assert.Equal((width, height), EditorLayout.Viewer(width));
    }

    [Fact]
    public void InvalidViewerMeasurementsNeverCreateAnUnboundedSurface()
    {
        Assert.Equal((150.0, 84.375), EditorLayout.Viewer(150));
        foreach (var invalid in new[] { -20.0, double.NaN, double.PositiveInfinity })
            Assert.Equal((0.0, 0.0), EditorLayout.Viewer(invalid));
    }

    [Theory]
    [InlineData(161, 158, 94, 56)]
    [InlineData(461, 158, 94, 94)]
    [InlineData(516, 217, 59, 59)]
    public void LongCaptionHeadersScrollOnlyWhenTheColumnNeedsTheSpace(double available, double fixedContent,
        double measuredHeader, double expected) =>
        Assert.Equal(expected, EditorLayout.CaptionHeaderViewport(available, fixedContent, measuredHeader));

    [Fact]
    public void TheFrameRowListsPortraitFirstAndKeepsThePersistedValues()
    {
        Assert.Equal([ExportAspect.Portrait, ExportAspect.Square, ExportAspect.Landscape, ExportAspect.Source], EditorLayout.Frames);
        Assert.Equal(4, EditorLayout.Frames.Distinct().Count());
    }

    [Fact]
    public void ExportNamesWhyItIsUnavailable()
    {
        Assert.Equal("Demo projects have no video to export.", EditorLayout.ExportBlocked(true, true, true, true, false));
        Assert.Equal("Locate the video to export.", EditorLayout.ExportBlocked(false, true, true, true, false));
        Assert.Equal("Finish the current task first.", EditorLayout.ExportBlocked(false, false, true, false, true));
        Assert.Equal("Keep at least one word before exporting.", EditorLayout.ExportBlocked(false, false, false, false, true));
        Assert.Equal("Keep this clip to export it.", EditorLayout.ExportBlocked(false, false, false, true, true));
        Assert.Null(EditorLayout.ExportBlocked(false, false, false, true, false));
    }
}
#endif
