using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;
using VoxClip.App.ViewModels;
using VoxClip.App.Services;
using VoxClip.Core.Domain.Captions;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.Transcript;
using VoxClip.Core.Domain.VoiceLab;
using Windows.Foundation;
using Windows.System;

namespace VoxClip.App.Controls;

public sealed partial class TimelineView : UserControl
{
    private const double TrackTop = TimelineLayout.TrackTop;
    private const double TrackHeight = 30;
    private readonly Canvas canvas = new() { IsHitTestVisible = false, HighContrastAdjustment = ElementHighContrastAdjustment.None };
    private readonly Canvas geometryBand = new() { Height = 60, IsHitTestVisible = false };
    private readonly CompositeTransform viewportTransform = new();
    private readonly CompositeTransform bracketTransform = new();
    private readonly TranslateTransform playheadTransform = new();
    private readonly TranslateTransform headTransform = new();
    private readonly Rectangle leftDim = new() { Height = TrackHeight };
    private readonly Rectangle rightDim = new() { Height = TrackHeight };
    private readonly TimelineScene scene = new();
    private readonly TimelineRetainedPool<FrameworkElement> retained;
    private TimelineWindow rendered = new(0, 1);
    private readonly Canvas handles = new();
    private readonly Grid track = new() { VerticalAlignment = VerticalAlignment.Top };
    private readonly ScrollViewer laneScroll = new()
    {
        HorizontalScrollMode = ScrollMode.Disabled, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
        VerticalScrollMode = ScrollMode.Enabled, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, IsTabStop = false
    };
    private readonly TimelineRangeControl slider = new("Playhead") { Height = TrackHeight, Margin = new Thickness(0, TrackTop, 0, 0), VerticalAlignment = VerticalAlignment.Top };
    private readonly TimelineRangeControl startHandle = new("Clip start") { Width = 32, Height = 32, Visibility = Visibility.Collapsed };
    private readonly TimelineRangeControl endHandle = new("Clip end") { Width = 32, Height = 32, Visibility = Visibility.Collapsed };
    // A 2 epx needle inside a 1 epx window-coloured halo, so it stays 3:1 over the waveform (G14).
    private readonly Rectangle playhead = new() { Width = 4, Height = TrackHeight + 2, StrokeThickness = 1, IsHitTestVisible = false };
    private readonly Polygon head = new() { Points = [new(0, 0), new(10.5, 0), new(10.5, 5.3), new(5.25, 10.6), new(0, 5.3)], IsHitTestVisible = false };
    private readonly StackPanel transport = new() { Orientation = Orientation.Horizontal, Spacing = 4, VerticalAlignment = VerticalAlignment.Center };
    private readonly SymbolIcon playGlyph = new(Symbol.Play);
    private readonly Button play;
    private readonly TextBlock time = new() { FontSize = 13, VerticalAlignment = VerticalAlignment.Center };
    private readonly Run clockPrefix = new();
    private readonly Run elapsed = new();
    private readonly Run clockFrames = new();
    private readonly Run sourceElapsed = new();
    private readonly Run sourceFrames = new();
    private readonly Run total = new();
    private readonly CommunityToolkit.WinUI.Controls.Segmented mode = new() { Height = 32, VerticalAlignment = VerticalAlignment.Center };
    private readonly DispatcherTimer animation = new() { Interval = TimeSpan.FromMilliseconds(16) };
    /// <summary>The closed cuts the lanes are showing: the tile's snapped marks while seams are drawn, none while a scope
    /// change animates or Source is showing. A double-click restores one of these.</summary>
    private IReadOnlyList<TimelineSeamMark> visibleSeams = [];
    private readonly Stopwatch animationClock = new();
    private EditorViewModel? model;
    private readonly TimelineViewportState viewport = new();
    private readonly TimelineFrame frame = new();
    private EditPlan? plan;
    private TimelineWindow view = new(0, 1);
    private TimelineWindow animationStart;
    private TimelineWindow animationEnd;
    private string? scope;
    private bool scrubbing;
    private bool trimming;
    private bool trimStart;
    private string? trimId;
    private int trimFirst;
    private int trimLast;
    private string? hoverWord;
    internal event EventHandler<TimelineSeek>? SeekRequested;
    /// <summary>The story's edited time of the last exact seek or preview position, which places the playhead where one source
    /// sample ends one part and starts another (<see cref="TimelineStory.Playhead"/>).</summary>
    private double? ShowCutsPlayhead => model?.ShowCutsPlayhead;
    public event EventHandler? PlayRequested;
    internal event EventHandler<double>? ChatTimeRequested;
    private AgentAim? chatAim;

    internal void SetChatAim(AgentAim aim)
    {
        if (chatAim == aim) return;
        chatAim = aim;
        Draw();
    }
    private bool edited = true;
    private bool Edited => edited;
    private TimelineStory? story;
    private readonly Canvas storyOverview = new() { IsHitTestVisible = false };
    private readonly Canvas recordingOverview = new() { IsHitTestVisible = false };
    private readonly Canvas storyLane = new() { IsHitTestVisible = false };
    private double frameWidth;
    private string transportLength = "";
    private bool? transportPlaying;
    private readonly Canvas headers = new() { Width = TimelineLayout.HeaderWidth };
    private readonly Canvas filmstrip = new() { IsHitTestVisible = false };
    private readonly Canvas captions = new() { IsHitTestVisible = false };
    private readonly Canvas rulerLabels = new() { IsHitTestVisible = false };
    private readonly Canvas laneDrawing = new() { IsHitTestVisible = false };
    private readonly CompositeTransform laneTransform = new();
    private readonly CompositeTransform audioTransform = new();
    private readonly CompositeTransform videoTransform = new();
    private readonly Canvas audioDrawing = new() { IsHitTestVisible = false };
    private readonly Canvas videoDrawing = new() { IsHitTestVisible = false };
    private readonly Microsoft.UI.Xaml.Shapes.Path[] mediaPaths = Enumerable.Range(0, 10).Select(_ => new Microsoft.UI.Xaml.Shapes.Path()).ToArray();
    private readonly Image[] thumbnails = Enumerable.Range(0, TimelineFilmstrip.Limit).Select(_ => new Image { Stretch = Stretch.UniformToFill }).ToArray();
    private readonly Thumbnails.FrameLease?[] thumbnailLeases = new Thumbnails.FrameLease?[TimelineFilmstrip.Limit];
    private readonly string?[] thumbnailKeys = new string?[TimelineFilmstrip.Limit];
    private readonly TimelineThumbnailSlot[] thumbnailSlots = new TimelineThumbnailSlot[TimelineFilmstrip.Limit];
    private readonly TextBlock[] ticks = Enumerable.Range(0, 20).Select(_ => new TextBlock { FontSize = 10 }).ToArray();
    private readonly Border[] cueBlocks = Enumerable.Range(0, 16).Select(_ => new Border { CornerRadius = new(2), Child = new TextBlock { FontSize = 11, Margin = new(4, 0, 4, 0), VerticalAlignment = VerticalAlignment.Center } }).ToArray();
    private readonly Microsoft.UI.Xaml.Shapes.Path cueCuts = new();
    private readonly Rectangle selectionBar = new() { Height = 3 };
    private readonly Rectangle overviewWindow = new() { Height = 20, StrokeThickness = 1 };
    private readonly Rectangle overviewHead = new() { Width = 1.5, Height = 20 };
    private readonly Microsoft.UI.Xaml.Shapes.Path overviewClips = new();
    private readonly Microsoft.UI.Xaml.Shapes.Path overviewWorking = new() { IsHitTestVisible = false };
    private IReadOnlySet<string> workingClips = new HashSet<string>();
    private Storyboard? workerShimmer;
    private Windows.UI.Color? workerShimmerColor;
    private readonly Microsoft.UI.Xaml.Shapes.Path overviewActive = new();
    private readonly Microsoft.UI.Xaml.Shapes.Path overviewSuggestions = new() { StrokeThickness = 1, StrokeDashArray = [3, 2] };
    private readonly Microsoft.UI.Xaml.Shapes.Path rulerTicks = new() { StrokeThickness = 1 };
    private readonly Microsoft.UI.Xaml.Shapes.Path wordTicks = new() { StrokeThickness = 1 };
    private readonly Microsoft.UI.Xaml.Shapes.Path trimBrackets = new() { StrokeThickness = 1.5 };
    private readonly TimelineRangeControl overview = new("Visible timeline window") { Height = TimelineLayout.OverviewHeight, VerticalAlignment = VerticalAlignment.Top };
    private readonly Slider zoom = new() { Minimum = 0, Maximum = 100, Width = 72, Height = 32, VerticalAlignment = VerticalAlignment.Center };
    private readonly ComboBox heightPicker = new() { Width = 58, Height = 32, MinHeight = 32, Padding = new(4, 0, 4, 0) };
    private readonly ToggleButton snapping = new() { Content = "Snap", IsChecked = true, MinWidth = 40, Height = 32, Padding = new(4, 0, 4, 0) };
    private readonly Button hide = new() { Content = "−", Width = 32, Height = 32, Padding = new(0), Visibility = Visibility.Collapsed };
    private readonly Button maximize = new() { Content = "↕", Width = 32, Height = 32, Padding = new(0), Visibility = Visibility.Collapsed };
    private readonly TextBlock sourceClock = new() { FontSize = 11, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock selectionLength = new() { FontSize = 11, VerticalAlignment = VerticalAlignment.Center };
    private readonly Run rangeLength = new();
    private readonly Run rangeSpan = new();
    private readonly TextBlock stateMessage = new() { FontSize = 11, Margin = new(6, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center, IsHitTestVisible = false };
    /// <summary>A range dragged across empty FX-lane time, for the toolbar's ✦ Ask Claude.</summary>
    private readonly Rectangle askRange = new() { IsHitTestVisible = false, RadiusX = 2, RadiusY = 2 };
    private readonly Button askClaude = new() { Height = 28, Padding = new(8, 0, 8, 0), Visibility = Visibility.Collapsed };
    private bool ranging;
    private double rangeAnchor;
    /// <summary>A Ctrl+drag's start on the display axis, where the press was, whether it moved 3 epx, and whether its first word
    /// is selected (issue #41).</summary>
    private double selectAnchor;
    private Point selectOrigin;
    private bool selectMoved;
    private bool wordAnchored;
    /// <summary>A Shift+press with a range or words: a click extends them on release; a 3 epx move makes it the Shift+drag scrub.</summary>
    private bool extendPending;
    private readonly TextBlock videoName = new() { FontSize = 9, IsHitTestVisible = false, TextTrimming = TextTrimming.CharacterEllipsis };
    private TimelineTrackGeometry metrics = TimelineLayout.Tracks(1);
    private TimelineWaveform? envelope;
    private CancellationTokenSource? waveformRequest;
    private CancellationTokenSource? filmstripRequest;
    private TimelineEditSession? trimSession;
    private IReadOnlyList<TimelineCaptions.Page> captionPages = [];
    private IReadOnlyList<TimelineCue> captionCues = [];
    private Project? captionSnapshot;
    private RenderTimeline? storyRendering;
    private Action? hideCommand;
    private Action? maximizeCommand;
    private bool updatingControls;
    private bool selecting;
    private bool disposed;
    private bool renderingBlocked;
    private bool waveformUnavailable;
    private bool overviewDragging;
    private double overviewGrab;
    private readonly TextBlock[] headerNames = Enum.GetValues<TimelineLane>().Select(_ => new TextBlock { FontSize = 11, TextTrimming = TextTrimming.CharacterEllipsis, Width = 77 }).ToArray();
    private readonly TextBlock[] headerIds = Enum.GetValues<TimelineLane>().Select(_ => new TextBlock { FontSize = 10, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold }).ToArray();
    private readonly LinkedList<(TimelineMediaTile Tile, TimelineMediaGeometry<PathGeometry> Geometry)> geometryCache = new();
    private readonly Microsoft.UI.Xaml.Shapes.Path cueBackgrounds = new();
    private readonly double[] overviewBadgeLeft = new double[TimelineRetainedPool<object>.Badges];
    private readonly bool[] overviewBadgeVisible = new bool[TimelineRetainedPool<object>.Badges];
    private readonly PathFigure[] bracketFigures = Enumerable.Range(0, 4).Select(_ => new PathFigure()).ToArray();
    private readonly LineSegment[] bracketLines = Enumerable.Range(0, 4).Select(_ => new LineSegment()).ToArray();
    private MediaReference? attachedSource;
    private readonly CancellationTokenSource?[] thumbnailLoading = new CancellationTokenSource?[TimelineFilmstrip.Limit];
    private readonly Microsoft.UI.Xaml.Shapes.Path videoSeams = new();
    /// <summary>A1's zero line under a measured piece and its kept-word capsules with no waveform (G2), the 1 epx rules either
    /// side of each coral seam on A1 and V1 (G14), and V1's seams above the thumbnails (G7).</summary>
    private readonly Microsoft.UI.Xaml.Shapes.Path audioBaseline = new();
    private readonly Microsoft.UI.Xaml.Shapes.Path wordCapsules = new();
    private readonly Microsoft.UI.Xaml.Shapes.Path audioSeamEdges = new();
    private readonly Microsoft.UI.Xaml.Shapes.Path videoSeamEdges = new();
    private readonly Canvas videoSeamDrawing = new() { IsHitTestVisible = false };
    private readonly CompositeTransform videoSeamTransform = new();
    private (object? Clock, IReadOnlyList<TimeRange>? Gaps) guardGapCache;
    private (object? State, IReadOnlyList<TimeRange>? Words) keptWordCache;
    private readonly Rectangle scrollThumb = new() { Height = 4, RadiusX = 2, RadiusY = 2 };
    private readonly TimelineRangeControl scrollRange = new("Timeline horizontal scroll") { Height = 10, VerticalAlignment = VerticalAlignment.Bottom };
    private readonly CompositeTransform rulerTransform = new();
    private readonly CompositeTransform captionTransform = new();
    private readonly double[] tickTimes = new double[20];
    private readonly double[] tickOffsets = new double[20];
    private int tickCount;
    private double preferredHeight;
    private string shownClockPrefix = "";
    private string shownElapsed = "";
    private string shownClockFrames = "";
    private string shownSourceElapsed = "";
    private string shownSourceFrames = "";
    public double PreferredPanelHeight => TimelineLayout.ToolbarHeight + metrics.Height + itemBarHeight + RecordingOverviewHeight;
    internal double MinimumLaneViewportHeight => metrics.MinimumViewportHeight;
    internal double MinimumPanelHeight => TimelineLayout.ToolbarHeight + MinimumLaneViewportHeight + itemBarHeight;
    private double RecordingOverviewHeight => (story?.RecordingOverview.Count ?? 0) * 18;
    private double SourceDuration => model?.ProjectClockDuration ?? 1;
    public event EventHandler<double>? PreferredPanelHeightChanged;
    public int TrackSize { get => Math.Max(0, heightPicker.SelectedIndex); set => heightPicker.SelectedIndex = Math.Clamp(value, 0, 2); }
    public event EventHandler<int>? TrackSizeChanged;
    public TimeRange VisibleRange => new(view.Start, view.End);
    public void SetVisibleRange(TimeRange value) => ChangeWindow(new(value.Start, value.End));
    public event EventHandler<TimeRange>? VisibleRangeChanged;
    public event EventHandler<bool>? ShowsCutsChanged;
    public bool ShowsCuts
    {
        get => !edited;
        set
        {
            if (edited == !value) return;
            var centre = FromDisplay((view.Start + view.End) / 2);
            edited = !value;
            updatingControls = true; mode.SelectedIndex = edited ? 0 : 1; updatingControls = false;
            var start = ToDisplay(centre) - view.Duration / 2;
            view = story is not null ? new(0, AxisDuration) : TimelineLayout.Clamp(new(start, start + view.Duration), AxisDuration);
            RefreshCues(); Draw(); ShowsCutsChanged?.Invoke(this, value);
        }
    }
    private double AxisDuration => story is not null ? Math.Max(.001, story.Duration(Edited)) :
        model is null ? 1 : Edited && plan is not null ? plan.Duration : SourceDuration;

    public TimelineView()
    {
        retained = new(CreateRetained);
        geometryBand.RenderTransform = viewportTransform;
        Canvas.SetTop(geometryBand, TrackTop);
        canvas.Children.Add(geometryBand);
        for (var index = 0; index < retained.Nodes.Count; index++)
            if (index < TimelineRetainedPool<object>.Layers) { if (index is 8 or 10) geometryBand.Children.Add(retained.Nodes[index]); }
            else canvas.Children.Add(retained.Nodes[index]);
        retained.Nodes[12].RenderTransform = bracketTransform;
        canvas.Children.Add(leftDim); canvas.Children.Add(rightDim);
        Canvas.SetTop(leftDim, TrackTop); Canvas.SetTop(rightDim, TrackTop);
        canvas.Children.Add(playhead); canvas.Children.Add(head);
        playhead.RenderTransform = playheadTransform;
        head.RenderTransform = headTransform;
        Canvas.SetTop(playhead, TrackTop - 1);
        Canvas.SetLeft(playhead, -1);
        Canvas.SetTop(head, TrackTop - 7);
        IsTabStop = false;
        var layout = new Grid();
        layout.RowDefinitions.Add(new() { Height = new(TimelineLayout.ToolbarHeight) });
        layout.RowDefinitions.Add(new());
        layout.RowDefinitions.Add(new() { Height = GridLength.Auto });
        var toolbar = new Grid { ColumnSpacing = 8, Padding = new(8, 0, 8, 0) };
        toolbar.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        toolbar.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        toolbar.ColumnDefinitions.Add(new());
        toolbar.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var title = new TextBlock { Text = "TIMELINE", FontSize = 11, VerticalAlignment = VerticalAlignment.Center };
        toolbar.Children.Add(title);
        mode.Items.Add(new CommunityToolkit.WinUI.Controls.SegmentedItem { Content = "Edited" });
        mode.Items.Add(new CommunityToolkit.WinUI.Controls.SegmentedItem { Content = "Source" });
        mode.SelectedIndex = 0;
        AutomationProperties.SetName(mode, "Timeline time");
        mode.SelectionChanged += (_, _) => { if (!updatingControls) ShowsCuts = mode.SelectedIndex == 1; };
        play = new Button { Width = 32, Height = 32, Padding = new Thickness(0), CornerRadius = new(16), Content = playGlyph };
        AutomationProperties.SetName(play, "Play");
        AutomationProperties.SetAcceleratorKey(play, "Space");
        ToolTipService.SetToolTip(play, "Play (Space)");
        play.Click += (_, _) => PlayRequested?.Invoke(this, EventArgs.Empty);
        time.FontFamily = (FontFamily)Application.Current.Resources["VcMonoFontFamily"];
        time.Inlines.Add(clockPrefix); time.Inlines.Add(elapsed); time.Inlines.Add(clockFrames); time.Inlines.Add(total);
        sourceClock.FontFamily = time.FontFamily; sourceClock.Inlines.Add(sourceElapsed); sourceClock.Inlines.Add(sourceFrames);
        var previous = Command("⏮", "Go to In", () => { if (SeekStoryBoundary(false)) return; if (ClipBounds() is { } bounds) Seek(bounds.Start); else Seek(0); });
        var next = Command("⏭", "Go to Out", () => { if (!SeekStoryBoundary(true)) Seek(ClipBounds()?.End ?? SourceDuration); });
        transport.Children.Add(previous); transport.Children.Add(play); transport.Children.Add(next); transport.Children.Add(time);
        transport.Children.Add(sourceClock); transport.Children.Add(selectionLength);
        InitializeCutEdgeRow(transport);
        selectionLength.Inlines.Add(rangeLength); selectionLength.Inlines.Add(rangeSpan);
        Grid.SetColumn(mode, 1); toolbar.Children.Add(mode);
        Grid.SetColumn(transport, 2); toolbar.Children.Add(transport);
        var tools = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2 };
        heightPicker.Items.Add("S"); heightPicker.Items.Add("M"); heightPicker.Items.Add("L"); heightPicker.SelectedIndex = 1;
        heightPicker.SelectionChanged += (_, _) => { Draw(); TrackSizeChanged?.Invoke(this, TrackSize); };
        AutomationProperties.SetName(heightPicker, "Timeline track height");
        AutomationProperties.SetName(snapping, "Snap timeline to words");
        AutomationProperties.SetName(zoom, "Timeline zoom");
        zoom.ValueChanged += (_, _) =>
        {
            if (updatingControls || model is null) return;
            var duration = Math.Max(.001, AxisDuration);
            var length = duration / Math.Pow(Math.Max(1, duration / .1), zoom.Value / 100);
            var anchor = Math.Clamp(view.X(DisplayedPlayhead, 1), 0, 1);
            ChangeWindow(TimelineLayout.Zoom(view, duration, view.Duration / length, anchor));
        };
        AutomationProperties.SetAutomationId(askClaude, "Timeline.AskClaude");
        askClaude.Click += (_, _) => model?.OpenAskClaudeOnTimeRange();
        tools.Children.Add(askClaude);
        tools.Children.Add(snapping); tools.Children.Add(heightPicker);
        tools.Children.Add(Command("−", "Zoom out", () => ChangeWindow(TimelineLayout.Zoom(view, AxisDuration, 1 / 1.5, .5))));
        tools.Children.Add(zoom);
        tools.Children.Add(Command("+", "Zoom in", () => ChangeWindow(TimelineLayout.Zoom(view, AxisDuration, 1.5, .5))));
        tools.Children.Add(Command("↔", "Show entire timeline", () => ChangeWindow(new(0, Math.Max(.001, AxisDuration)))));
        AutomationProperties.SetName(hide, "Hide timeline (Ctrl+J)");
        AutomationProperties.SetName(maximize, "Maximize timeline");
        hide.Click += (_, _) => hideCommand?.Invoke();
        maximize.Click += (_, _) => maximizeCommand?.Invoke();
        tools.Children.Add(maximize); tools.Children.Add(hide);
        Grid.SetColumn(tools, 3); toolbar.Children.Add(tools);
        layout.Children.Add(toolbar);
        var body = new Grid();
        body.RowDefinitions.Add(new() { Height = GridLength.Auto });
        body.RowDefinitions.Add(new() { Height = GridLength.Auto });
        body.ColumnDefinitions.Add(new() { Width = new(TimelineLayout.HeaderWidth) }); body.ColumnDefinitions.Add(new());
        body.Children.Add(headers);
        Grid.SetColumn(track, 1); body.Children.Add(track);
        Grid.SetRow(recordingOverview, 1); Grid.SetColumnSpan(recordingOverview, 2); body.Children.Add(recordingOverview);
        laneScroll.Content = body;
        Grid.SetRow(laneScroll, 1); layout.Children.Add(laneScroll);
        laneDrawing.RenderTransform = laneTransform;
        audioDrawing.RenderTransform = audioTransform; videoDrawing.RenderTransform = videoTransform;
        foreach (var path in mediaPaths.Take(8)) audioDrawing.Children.Add(path);
        audioDrawing.Children.Insert(1, audioBaseline); audioDrawing.Children.Add(wordCapsules); audioDrawing.Children.Add(audioSeamEdges);
        videoDrawing.Children.Add(mediaPaths[8]); videoDrawing.Children.Add(mediaPaths[9]);
        videoSeamDrawing.RenderTransform = videoSeamTransform;
        videoSeamDrawing.Children.Add(videoSeamEdges); videoSeamDrawing.Children.Add(videoSeams);
        // V1's seams over the thumbnails, as on the Mac, so a cut stays visible across the picture (G7, K11).
        var laneLayers = new Dictionary<string, UIElement>
        {
            ["video"] = videoDrawing, ["filmstrip"] = filmstrip, ["videoSeams"] = videoSeamDrawing, ["audio"] = audioDrawing,
            ["videoName"] = videoName, ["story"] = storyLane, ["wordTicks"] = wordTicks
        };
        foreach (var layer in TimelineMarksLayout.LaneLayers) laneDrawing.Children.Add(laneLayers[layer]);
        foreach (var image in thumbnails) filmstrip.Children.Add(image);
        foreach (var label in ticks) { label.FontFamily = time.FontFamily; rulerLabels.Children.Add(label); }
        foreach (var cue in cueBlocks) captions.Children.Add(cue);
        captions.Children.Insert(0, cueBackgrounds); captions.Children.Add(cueCuts);
        canvas.Children.Insert(0, laneDrawing);
        canvas.Children.Add(captions); canvas.Children.Add(overviewClips); canvas.Children.Add(overviewActive); canvas.Children.Add(overviewSuggestions);
        canvas.Children.Add(overviewWorking);
        canvas.Children.Add(storyOverview);
        canvas.Children.Add(overviewWindow); canvas.Children.Add(overviewHead);
        canvas.Children.Add(rulerTicks); canvas.Children.Add(rulerLabels); canvas.Children.Add(trimBrackets); canvas.Children.Add(selectionBar); canvas.Children.Add(scrollThumb);
        canvas.Children.Add(askRange);
        canvas.Children.Add(itemDrawing);
        captions.RenderTransform = captionTransform; rulerTicks.RenderTransform = rulerTransform;
        var bracketGeometry = new PathGeometry();
        for (var index = 0; index < bracketFigures.Length; index++)
        { bracketFigures[index].Segments.Add(bracketLines[index]); bracketGeometry.Figures.Add(bracketFigures[index]); }
        trimBrackets.Data = bracketGeometry;
        canvas.Children.Remove(playhead); canvas.Children.Remove(head);
        canvas.Children.Add(playhead); canvas.Children.Add(head);
        track.Children.Add(canvas); track.Children.Add(slider); track.Children.Add(overview); track.Children.Add(scrollRange); track.Children.Add(handles); track.Children.Add(stateMessage);
        handles.Children.Add(startHandle); handles.Children.Add(endHandle);
        InitializeItemEditing(layout);
        InitializeStoryJoinControls(layout);
        InitializeTimelineGraphics();
        Content = layout;
        for (var index = 0; index < headerNames.Length; index++)
        {
            headerIds[index].FontFamily = time.FontFamily;
            headers.Children.Add(headerNames[index]); headers.Children.Add(headerIds[index]);
            Canvas.SetLeft(headerIds[index], 8); Canvas.SetLeft(headerNames[index], 34);
        }
        overview.Read = () => new(0, Math.Max(0, AxisDuration - view.Duration), view.Start, Math.Min(view.Duration / 10, 1), "Visible timeline window");
        overview.Set = value => ChangeWindow(new(value, value + view.Duration));
        overview.PointerPressed += OverviewPressed;
        overview.PointerMoved += OverviewMoved;
        overview.PointerReleased += (_, args) => { FinishOverviewDrag(); overview.ReleasePointerCapture(args.Pointer); args.Handled = true; };
        overview.PointerCanceled += (_, _) => FinishOverviewDrag();
        overview.PointerCaptureLost += (_, _) => FinishOverviewDrag();
        overview.KeyDown += OverviewKeyDown;
        scrollRange.Read = overview.Read; scrollRange.Set = overview.Set;
        scrollRange.PointerPressed += OverviewPressed; scrollRange.PointerMoved += OverviewMoved;
        scrollRange.PointerReleased += (_, args) => { FinishOverviewDrag(); scrollRange.ReleasePointerCapture(args.Pointer); args.Handled = true; };
        scrollRange.PointerCanceled += (_, _) => FinishOverviewDrag();
        scrollRange.PointerCaptureLost += (_, _) => FinishOverviewDrag();
        scrollRange.KeyDown += OverviewKeyDown;
        slider.Read = ReadPlayhead;
        slider.Set = SeekDisplay;
        slider.KeyDown += PlayheadKeyDown;
        slider.PointerPressed += ScrubPressed;
        slider.PointerMoved += ScrubMoved;
        slider.PointerReleased += ScrubReleased;
        slider.PointerCanceled += (_, _) => EndTimelineCapture();
        slider.PointerCaptureLost += (_, _) => EndTimelineCapture();
        // Ctrl+N opens a window. During a Ctrl+drag selection (or Ctrl+Shift FX range) N only suspends Snap, so the timeline keeps it.
        slider.ProcessKeyboardAccelerators += (_, args) => { if ((selecting || ranging) && args.Key == VirtualKey.N) args.Handled = true; };
        slider.DoubleTapped += RestoreCut;
        ConfigureTrim(startHandle, true);
        ConfigureTrim(endHandle, false);
        track.SizeChanged += (_, _) => Draw();
        track.PointerWheelChanged += WheelChanged;
        SizeChanged += (_, _) =>
        {
            sourceClock.Visibility = selectionLength.Visibility = ActualWidth >= 1100 ? Visibility.Visible : Visibility.Collapsed;
            heightPicker.Visibility = ActualWidth >= 840 ? Visibility.Visible : Visibility.Collapsed;
        };
        ActualThemeChanged += (_, _) => { ApplyBrushes(); Draw(); };
        animation.Tick += (_, _) =>
        {
            var fraction = Math.Clamp(animationClock.Elapsed.TotalMilliseconds / 240, 0, 1);
            var eased = 1 - Math.Pow(1 - fraction, 3);
            view = new(animationStart.Start + (animationEnd.Start - animationStart.Start) * eased, animationStart.End + (animationEnd.End - animationStart.End) * eased);
            UpdateViewport();
            if (fraction >= 1) { animation.Stop(); Draw(); }
        };
        Loaded += (_, _) =>
        {
            if (disposed) return;
            Ui.EffectsChanged -= EffectsChanged; Ui.EffectsChanged += EffectsChanged;
            // A move to a display with another scale redraws, so seams stay on whole device pixels (K6).
            if (XamlRoot is { } root) { root.Changed -= XamlRootChanged; root.Changed += XamlRootChanged; }
            Draw();
        };
        Unloaded += (_, _) => { animation.Stop(); StopWorkerShimmer(); CancelTrim(); EndTimelineCapture(); ResetItemAudio(); ClearFilmstrip(); Ui.EffectsChanged -= EffectsChanged; if (XamlRoot is { } root) root.Changed -= XamlRootChanged; };
        ApplyBrushes();
    }

    private static Button Command(string text, string name, Action action)
    {
        var button = new Button { Content = text, Width = 32, Height = 32, Padding = new(0) };
        AutomationProperties.SetName(button, name); ToolTipService.SetToolTip(button, name);
        button.Click += (_, _) => action();
        return button;
    }

    public void SetPanelCommands(Action? hideTimeline, Action? maximizeTimeline)
    {
        hideCommand = hideTimeline; maximizeCommand = maximizeTimeline;
        hide.Visibility = hideTimeline is null ? Visibility.Collapsed : Visibility.Visible;
        maximize.Visibility = maximizeTimeline is null ? Visibility.Collapsed : Visibility.Visible;
    }

    internal bool ShowsTransport { set => transport.Visibility = value ? Visibility.Visible : Visibility.Collapsed; }
    internal Control FocusTarget => slider;
#if DEBUG
    internal Control DebugEndHandle => endHandle;
    internal IReadOnlyList<FrameworkElement> DebugDrawingNodes => retained.Nodes;
    internal int DebugBuildVersion => scene.BuildVersion;
    internal int DebugDrawingElementCount => CountDrawing(canvas) + CountDrawing(headers);
    private static int CountDrawing(FrameworkElement element) => element is Panel panel ? 1 + panel.Children.OfType<FrameworkElement>().Sum(CountDrawing)
        : element is Border { Child: FrameworkElement child } ? 1 + CountDrawing(child) : 1;
    internal void DebugMoveViewport(TimelineWindow window) { view = window; UpdateViewport(); }
    internal void DebugFrame(TimelineWindow window, double pointer, double source, bool trim)
    {
        view = window;
        trimming = trim;
        trimId = viewport.ActiveClip?.Id;
        trimStart = true;
        UpdateViewport(pointer, source);
        trimming = false;
    }
    internal void DebugCreateRangePeers()
    {
        AutomationProperties.SetAutomationId(slider, "NativeProbe.Playhead");
        _ = FrameworkElementAutomationPeer.CreatePeerForElement(slider);
        _ = FrameworkElementAutomationPeer.CreatePeerForElement(startHandle);
        _ = FrameworkElementAutomationPeer.CreatePeerForElement(endHandle);
    }
#endif
    internal void SetTransport(string elapsedTime, string length, bool playing)
    {
        if (transportLength != length) { transportLength = length; total.Text = " / " + length; }
        if (transportPlaying == playing) return;
        transportPlaying = playing;
        playGlyph.Symbol = playing ? Symbol.Pause : Symbol.Play;
        AutomationProperties.SetName(play, PlaybackPresentation.Name(playing));
        ToolTipService.SetToolTip(play, recordingPlaybackReason ?? PlaybackPresentation.Hint(playing));
    }
    private string? recordingPlaybackReason;
    internal void SetRecordingPlaybackReason(string? reason)
    {
        var changed = recordingPlaybackReason != reason;
        recordingPlaybackReason = reason;
        play.IsEnabled = slider.IsEnabled && reason is null;
        ToolTipService.SetToolTip(play, reason ?? PlaybackPresentation.Hint(transportPlaying == true));
        AutomationProperties.SetHelpText(play, reason ?? "");
        if (changed && editBar.Visibility == Visibility.Visible) RefreshEditBar();
    }
    internal void SetWaveform(IReadOnlyList<float> levels) => LoadWaveform(levels, .05);
    private IReadOnlyDictionary<string, MediaReference>? recordingMedia;
    internal void SetRecordingMedia(IReadOnlyDictionary<string, MediaReference>? files)
    {
        recordingMedia = files;
        ClearFilmstrip();
        Draw();
    }
    public void SetAudioEnvelope(AudioEnvelope? value) => LoadWaveform(value?.Rms ?? [], value?.FrameSeconds ?? .01);
    private async void LoadWaveform(IReadOnlyList<float> levels, double frameSeconds)
    {
        waveformRequest?.Cancel();
        var request = new CancellationTokenSource(); waveformRequest = request;
        var snapshot = model?.Project.Media.Source;
        var samples = levels.ToArray(); envelope = null; waveformUnavailable = false;
        try
        {
            var result = await Task.Run(() => TimelineWaveform.Create(samples, frameSeconds, request.Token), request.Token);
            if (!disposed && !request.IsCancellationRequested && ReferenceEquals(request, waveformRequest) && snapshot == model?.Project.Media.Source)
            { envelope = result; Draw(); }
        }
        catch (OperationCanceledException) { }
        catch (ArgumentException)
        {
            if (!disposed && ReferenceEquals(waveformRequest, request)) { waveformUnavailable = true; Draw(); }
        }
        finally { if (ReferenceEquals(waveformRequest, request)) waveformRequest = null; request.Dispose(); }
    }
    public void SetCaptionTrack(CaptionTrack? value, RenderTimeline mapping, Project expectedProject)
    {
        if (model is null || !ReferenceEquals(model.Project, expectedProject)) return;
        var attached = model;
        captionSnapshot = expectedProject;
        storyRendering = model.IsStoryClip ? mapping : null;
        captionPages = value is null ? [] : value.Pages.Select(page =>
        {
            var start = mapping.SourceTime(page.Start); var end = mapping.SourceTime(page.End);
            if (page.Words.Count > 0)
            {
                var first = attached.Index(value.Words[page.Words[0]].Id); var last = attached.Index(value.Words[page.Words[^1]].Id);
                if (first >= 0 && last >= first && last < attached.Words.Count) { start = attached.Words[first].Start; end = attached.Words[last].End; }
            }
            return new TimelineCaptions.Page(new(page.Start, page.End), new(start, end),
                string.Join(" ", page.Words.Select(index => value.Words[index].Text)));
        }).ToArray();
        if (storyRendering is not null) Rebuild(false);
        else { RefreshCues(); Draw(); }
    }
    private void RefreshCues()
    {
        var cuts = plan?.Cuts.Select(cut => new TimeRange(cut.StartSample / plan.SampleRate, cut.EndSample / plan.SampleRate)).ToArray() ?? [];
        captionCues = !Edited && story is not null ? story.OpenCaptionCues(captionPages) :
            TimelineCaptions.Cues(captionPages, Edited ? TimelineAxis.Edited : TimelineAxis.Source, cuts);
    }
    public void Attach(EditorViewModel value)
    {
        if (model is not null) Detach();
        disposed = false;
        model = value; model.Changed += Changed; model.SelectionChanged += SelectionChanged;
        model.PropertyChanged += PropertyChanged; model.AskClaudeChanged += AskClaudeChanged; model.CutEdgesChanged += CutEdgesChanged;
        Rebuild(true);
    }
    public void Detach()
    {
        if (model is not null) { model.Changed -= Changed; model.SelectionChanged -= SelectionChanged; model.PropertyChanged -= PropertyChanged; model.AskClaudeChanged -= AskClaudeChanged; model.CutEdgesChanged -= CutEdgesChanged; }
        disposed = true; CancelTrim(); EndTimelineCapture(); FinishOverviewDrag(); ResetItemAudio(); itemPeers.Children.Clear(); itemNodes.Clear(); keyframeNodes.Clear(); ClearFilmstrip(); waveformRequest?.Cancel();
        model?.CancelShowCutsSeek();
        model = null; plan = null; envelope = null; captionPages = []; captionCues = []; captionSnapshot = null; storyRendering = null; story = null;
        scene.Tiles.Clear(); geometryCache.Clear(); attachedSource = null;
        animation.Stop(); StopWorkerShimmer(); Ui.EffectsChanged -= EffectsChanged;
    }
    private void Changed(object? sender, EventArgs args)
    {
        CancelTrim();
        if (itemDrag is { Session.IsCurrent: false }) EndTimelineCapture();
        if (!ReferenceEquals(captionSnapshot, model?.Project)) { captionPages = []; captionCues = []; captionSnapshot = null; storyRendering = null; }
        Rebuild(false);
    }
    private void SelectionChanged(object? sender, EventArgs args)
    {
        // Words and the exact range replace an item selection (issue #41).
        if (model is { } current && (current.HasSelection || current.ExactRange is not null)) ClearItemSelection();
        Draw();
    }
    private void PropertyChanged(object? sender, System.ComponentModel.PropertyChangedEventArgs args)
    {
        if (args.PropertyName is nameof(EditorViewModel.IsReadOnly) or nameof(EditorViewModel.Busy)) { CancelTrim(); Draw(); }
    }
    private void EffectsChanged(object? sender, EventArgs args) => DispatcherQueue.TryEnqueue(() =>
    {
        if (!Ui.AnimationsEnabled && animation.IsEnabled) { animation.Stop(); view = animationEnd; }
        ApplyBrushes(); Draw();
    });
    private Brush Brush(string key) => Ui.ThemeBrush(this, key);
    private void ApplyBrushes()
    {
        total.Foreground = Brush("VcTextSecondaryBrush");
        clockPrefix.Foreground = Brush("VcTextTertiaryBrush");
        // The needle is ink, so it never reads as a coral cut seam (issue #136).
        playhead.Fill = head.Fill = Brush("VcTimelinePlayheadBrush");
        playhead.Stroke = Brush("VcBgWindowBrush");
        sourceClock.Foreground = selectionLength.Foreground = Brush("VcTextSecondaryBrush");
        rangeSpan.Foreground = Brush("VcTextTertiaryBrush");
        stateMessage.Foreground = videoName.Foreground = Brush("VcTextTertiaryBrush");
        foreach (var handle in new[] { startHandle, endHandle })
        {
            var clear = ((SolidColorBrush)Brush("VcTimelineTrackBrush")).Color; clear.A = 0;
            var hit = new Grid { Background = new SolidColorBrush(clear) };
            hit.Children.Add(new Border { Width = 2, Height = 22, Background = Brush("VcTimelineClipBracketBrush"), HorizontalAlignment = HorizontalAlignment.Center });
            handle.Content = hit;
        }
    }
    private double ToDisplay(double source) => story?.Display(source, Edited) ?? (Edited && plan is not null ? plan.MapTime(source) : source);
    /// <summary>Where the playhead stands on the axis: in a story where the last exact seek's or the preview's edited time plays it
    /// (<see cref="TimelineStory.Playhead"/>), else where the source time shows.</summary>
    private double DisplayedPlayhead => model is null ? 0 : story is { } active ? model.StoryPlayhead(active, Edited) : ToDisplay(model.SourceTime);
    private double FromDisplay(double displayed) => story?.SourceAt(displayed, Edited) ?? (Edited && plan is not null ? plan.SourceTime(displayed) : displayed);
    private (double Start, double End)? ClipBounds()
    {
        var pending = trimming && trimId == viewport.ActiveClip?.Id;
        return viewport.Bounds(pending ? trimFirst : viewport.First, pending ? trimLast : viewport.Last);
    }
    private void Rebuild(bool forceZoom)
    {
        if (model is null) return;
        if (attachedSource != model.Project.Media.Source)
        {
            waveformRequest?.Cancel(); envelope = null; waveformUnavailable = false; ClearFilmstrip();
            attachedSource = model.Project.Media.Source; scene.Tiles.Clear(); geometryCache.Clear();
        }
        renderingBlocked = false;
        if (!model.IsStoryClip)
        {
            try { model.RequireLegacyRendering(model.State is { } state ? state with { ActiveClipId = null } : null); }
            catch (VoiceLabProjectException) { renderingBlocked = true; }
        }
        viewport.Reset(model);
        if (AutomationProperties.GetName(startHandle) != viewport.StartName) AutomationProperties.SetName(startHandle, viewport.StartName);
        if (AutomationProperties.GetName(endHandle) != viewport.EndName) AutomationProperties.SetName(endHandle, viewport.EndName);
        plan = TimelineLayout.Plan(model);
        var wasStory = story is not null;
        var showingWholeStory = story is not null && view.Duration >= AxisDuration - .001;
        story = model.IsStoryClip ? new(model, plan, storyRendering) : null;
        if (mode.Items[1] is CommunityToolkit.WinUI.Controls.SegmentedItem showCuts)
            showCuts.Content = story is null ? "Source" : "Show cuts";
        viewport.Prepare(plan);
        var bounds = ClipBounds();
        var source = TimelineLayout.Window(SourceDuration, bounds?.Start, bounds?.End);
        var next = story is not null ? new(0, AxisDuration) : new TimelineWindow(ToDisplay(source.Start), ToDisplay(source.End));
        var changedScope = scope != model.State?.ActiveClipId || wasStory != (story is not null);
        scope = model.State?.ActiveClipId;
        animation.Stop();
        if ((changedScope || forceZoom) && !wasStory && story is null && Ui.AnimationsEnabled && IsLoaded)
        {
            animationStart = view; animationEnd = next; animationClock.Restart(); animation.Start();
        }
        else if (changedScope || forceZoom || showingWholeStory || scene.BuildVersion == 0) view = next;
        else view = TimelineLayout.Clamp(view, AxisDuration);
        RefreshCues();
        Draw();
    }
    /// <summary>Moves the playhead to <paramref name="source"/>.</summary>
    public void Position(double source)
    {
        if (model is null || plan is null || !double.IsFinite(source)) return;
        frame.ComputePlayhead(viewport, plan, view, frameWidth, source, Edited, story, model.TimelineEditedTime, ShowCutsPlayhead);
        MovePlayhead();
    }

    private TimelineRange ReadPlayhead()
    {
        return plan is null ? new(0, 1, 0, 0.1, "") : frame.Playhead;
    }
    /// <summary>Seeks to <paramref name="source"/>, or on a story's Edited axis to <paramref name="edited"/> with
    /// <paramref name="source"/> as the editor's source time.</summary>
    private void Seek(double source, double? edited = null, double? showCutsPosition = null)
    {
        if (model is null || renderingBlocked || model.IsReadOnly || !double.IsFinite(source)) return;
        source = model.ClampProjectTime(source);
        var seek = new TimelineSeek(source, edited, showCutsPosition);
        model.BeginTimelineSeek(seek);
        Position(source);
        SeekRequested?.Invoke(this, seek);
    }
    /// <summary>An exact seek to <paramref name="displayed"/> on the axis: on a story's Edited axis straight to that edited time
    /// (<see cref="TimelineStory.Seek"/>), else to the source shown there.</summary>
    private void SeekDisplay(double displayed)
    {
        if (story is null) { Seek(FromDisplay(displayed)); return; }
        var seek = story.Seek(displayed, Edited);
        Seek(seek.Source, seek.Edited, seek.ShowCutsPosition);
    }
    /// <summary>Home and End, Go to In and Go to Out in a story: the output's own ends on either axis (<see cref="TimelineStory.Boundary"/>).
    /// False off a story.</summary>
    private bool SeekStoryBoundary(bool end)
    {
        if (story is null) return false;
        var (source, edited) = story.Boundary(end);
        Seek(source, edited);
        return true;
    }
    private void PlayheadKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (model is null) return;
        if (args.Key is VirtualKey.Left or VirtualKey.Right)
        {
            var index = TimelineLayout.Step(model.Words, model.SourceTime, args.Key == VirtualKey.Right ? 1 : -1, InputState.Down(VirtualKey.Shift));
            if (index >= 0) Seek(model.Words[index].Start);
            args.Handled = true;
        }
        else if (args.Key is VirtualKey.Home or VirtualKey.End)
        {
            if (!SeekStoryBoundary(args.Key == VirtualKey.End)) SeekDisplay(args.Key == VirtualKey.Home ? view.Start : view.End);
            args.Handled = true;
        }
        else if (args.Key == VirtualKey.Space) { if (play.IsEnabled) PlayRequested?.Invoke(this, EventArgs.Empty); args.Handled = true; }
        else if (args.Key is VirtualKey.Add or VirtualKey.Subtract)
        { ChangeWindow(TimelineLayout.Zoom(view, AxisDuration, args.Key == VirtualKey.Add ? 1.5 : 1 / 1.5, .5)); args.Handled = true; }
        else if (args.Key is VirtualKey.PageUp or VirtualKey.PageDown)
        {
            var delta = view.Duration * (args.Key == VirtualKey.PageDown ? .8 : -.8);
            ChangeWindow(new(view.Start + delta, view.End + delta)); args.Handled = true;
        }
    }
    private double PointerTime(PointerRoutedEventArgs args) => FromDisplay(view.Time(args.GetCurrentPoint(track).Position.X, track.ActualWidth));
    private void ScrubPressed(object sender, PointerRoutedEventArgs args)
    {
        if (!args.GetCurrentPoint(slider).Properties.IsLeftButtonPressed) return;
        if (model is null || renderingBlocked || model.IsReadOnly) return;
        var point = args.GetCurrentPoint(track).Position;
        if (point.Y >= TimelineLayout.OverviewHeight && point.Y < TimelineLayout.OverviewHeight + TimelineLayout.RulerHeight &&
            InputState.Down(VirtualKey.Shift) && !InputState.Down(VirtualKey.Control) && ChatTimeRequested is { } insert)
        {
            var origin = Edited && ClipBounds() is { } clip ? ToDisplay(clip.Start) : 0;
            insert(this, Math.Max(0, view.Time(point.X, track.ActualWidth) - origin));
            args.Handled = true;
            return;
        }
        if (ItemPressed(point, args)) return;
        ClearItemSelection();
        scrubOrigin = CaptureDragPosition();
        var control = InputState.Down(VirtualKey.Control); var shift = InputState.Down(VirtualKey.Shift);
        if (control && shift && point.Y >= metrics.EffectsTop && point.Y < metrics.EffectsTop + metrics.EffectsHeight)
        {
            model.ClearExactRange();
            ranging = true; rangeAnchor = PointerTime(args);
            model.SetAskClaudeTimeRange(null);
            slider.Focus(FocusState.Pointer); slider.CapturePointer(args.Pointer); args.Handled = true;
            return;
        }
        var ruler = point.Y < TimelineLayout.OverviewHeight + TimelineLayout.RulerHeight;
        // Shift+click extends the range or the words to here on release: by frame with Snap off (or Alt or N held), else by word
        // (issue #41). Once the pointer moves 3 epx it is the Shift+drag scrub, snapped to word starts.
        extendPending = shift && !control && !ruler && model.TimelineActionRange is not null;
        // A click clears a range dragged in the FX lane; the exact range stays, so I and O can follow a scrub.
        if (!extendPending && model.AskClaudeTimeRange is not null && model.ExactRange is null) model.SetAskClaudeTimeRange(null);
        // The ruler only scrubs; Ctrl+drag on the tracks selects: words with Snap on, else an exact range.
        scrubbing = true; selecting = control && !ruler && model.Words.Count > 0;
        selectAnchor = view.Time(point.X, track.ActualWidth); selectOrigin = point; selectMoved = false; wordAnchored = false;
        slider.Focus(FocusState.Pointer); slider.CapturePointer(args.Pointer);
        if (selecting)
        {
            if (SnapsSelection) { model.Select(TimelineLayout.WordAt(model.Words, PointerTime(args))); wordAnchored = true; }
            else model.ClearSelection();
        }
        if (!extendPending) Scrub(args);
        args.Handled = true;
    }
    /// <summary>Whether a selection gesture snaps to words now: Snap on, and neither Alt nor N held.</summary>
    private bool SnapsSelection => snapping.IsChecked == true && !InputState.Down(VirtualKey.Menu) && !InputState.Down(VirtualKey.N);
    private void ScrubMoved(object sender, PointerRoutedEventArgs args)
    {
        if (ItemMoved(args)) return;
        UpdateItemHover(args.GetCurrentPoint(track).Position);
        if (ranging && model is not null) { model.SetAskClaudeTimeRange(Ordered(rangeAnchor, PointerTime(args))); return; }
        if (scrubbing) Scrub(args);
        if (model is null || model.Words.Count == 0) return;
        var word = model.Words[TimelineLayout.WordAt(model.Words, PointerTime(args))];
        if (hoverWord != word.Id) { hoverWord = word.Id; ToolTipService.SetToolTip(slider, $"{model.DisplayText(word)} · {EditorViewModel.Timecode(word.Start)}"); }
    }
    private void Scrub(PointerRoutedEventArgs args)
    {
        if (extendPending)
        {
            if (Math.Abs(args.GetCurrentPoint(track).Position.X - selectOrigin.X) < 3) return;
            extendPending = false;
        }
        var displayed = view.Time(args.GetCurrentPoint(track).Position.X, track.ActualWidth);
        var source = FromDisplay(displayed);
        // The scrub is exact unless Shift is held, which snaps it to word starts (design §5.2); Snap governs selection only.
        var snapped = InputState.Down(VirtualKey.Shift) && !selecting && model is { Words.Count: > 0 };
        if (snapped) source = model!.Words[TimelineLayout.WordAt(model.Words, source)].Start;
        if (selecting && model is { Words.Count: > 0 })
        {
            var point = args.GetCurrentPoint(track).Position;
            selectMoved |= Math.Abs(point.X - selectOrigin.X) >= 3;
            if (SnapsSelection)
            {
                if (!wordAnchored) { model.Select(TimelineLayout.WordAt(model.Words, FromDisplay(selectAnchor))); wordAnchored = true; }
                model.Select(TimelineLayout.WordAt(model.Words, source), true);
            }
            else
            {
                wordAnchored = false;
                if (selectMoved) SelectExactRange(view.Time(point.X, track.ActualWidth));
            }
        }
        if (snapped) Seek(source);
        else SeekDisplay(displayed);
    }
    /// <summary>A Ctrl+drag from the anchor to <paramref name="head"/> (display time) as an exact range. On Edited a range ending
    /// at a seam ends before the closed cut.</summary>
    private void SelectExactRange(double head)
    {
        model?.SetExactRangeByDrag(selectAnchor, head, AxisDuration, FromDisplay, Edited, plan?.SampleRate ?? 48000, story);
    }
    private static (double, double) Ordered(double a, double b) => (Math.Min(a, b), Math.Max(a, b));
    private void ScrubReleased(object sender, PointerRoutedEventArgs args)
    {
        if (ItemReleased(args)) return;
        if (ranging)
        {
            ranging = false; scrubOrigin = null; slider.ReleasePointerCapture(args.Pointer); args.Handled = true;
            model?.SetAskClaudeTimeRange(Ordered(rangeAnchor, PointerTime(args)));
            return;
        }
        if (!scrubbing) return;
        Scrub(args);
        if (extendPending && model is not null) { extendPending = false; model.ExtendTimelineSelection(view.Time(args.GetCurrentPoint(track).Position.X, track.ActualWidth), exact: !SnapsSelection, FromDisplay, Edited, plan?.SampleRate ?? 48000, story); Draw(); }
        scrubbing = selecting = false; scrubOrigin = null; slider.ReleasePointerCapture(args.Pointer); args.Handled = true;
    }
    private void RestoreCut(object sender, DoubleTappedRoutedEventArgs args)
    {
        if (HitItem(args.GetPosition(track)) is { } hit) { OpenItem(hit.Item); args.Handled = true; return; }
        if (model is null || model.IsReadOnly || model.Busy) return;
        var point = args.GetPosition(track);
        if (Edited)
        {
            if (TimelineMarksLayout.EditedSeam(point.X, point.Y, metrics, laneScroll.VerticalOffset, laneScroll.ViewportHeight, CollapsedLanes(), visibleSeams, !animation.IsEnabled) is { } seam)
                model.RestoreTimelineCut(seam.Cut.Time, true, 0.5 * view.Duration / Math.Max(1, track.ActualWidth));
            args.Handled = true;
            return;
        }
        var source = FromDisplay(view.Time(point.X, track.ActualWidth));
        model.RestoreTimelineCut(source, false, 0);
        args.Handled = true;
    }

    private void ConfigureTrim(TimelineRangeControl handle, bool start)
    {
        handle.Read = () => ReadTrim(start);
        handle.Set = value => ChangeTrim(start, (int)Math.Round(value));
        handle.KeyDown += (_, args) =>
        {
            if (args.Key is VirtualKey.Home or VirtualKey.End)
            {
                var range = ReadTrim(start);
                ChangeTrim(start, (int)(args.Key == VirtualKey.Home ? range.Minimum : range.Maximum)); args.Handled = true; return;
            }
            if (args.Key is not (VirtualKey.Left or VirtualKey.Right)) return;
            ChangeTrim(start, (int)ReadTrim(start).Value + (args.Key == VirtualKey.Right ? 1 : -1)); args.Handled = true;
        };
        handle.PointerPressed += (_, args) =>
        {
            if (model?.State?.ActiveClipId is not { } id || model.IsStoryClip || model.IsReadOnly || model.Busy || renderingBlocked || !args.GetCurrentPoint(handle).Properties.IsLeftButtonPressed) return;
            InterruptScopeAnimation();
            var clip = model.Clips.First(clip => clip.Id == id);
            trimId = id; trimFirst = model.Index(clip.Clip.StartWordId); trimLast = model.Index(clip.Clip.EndWordId);
            trimSession = new(model, id); trimming = true; trimStart = start;
            trimOriginX = args.GetCurrentPoint(track).Position.X; trimMoved = false;
            handle.Focus(FocusState.Pointer); handle.CapturePointer(args.Pointer); args.Handled = true;
        };
        handle.PointerMoved += (_, args) =>
        {
            if (!trimming || trimStart != start || trimSession?.IsCurrent != true) return;
            PreviewClipTrim(args.GetCurrentPoint(track).Position); args.Handled = true;
        };
        handle.PointerReleased += (_, args) =>
        {
            if (!trimming || trimStart != start) return;
            if (model is null || trimSession?.IsCurrent != true) { CancelTrim(); Draw(); return; }
            PreviewClipTrim(args.GetCurrentPoint(track).Position);
            var session = trimSession;
            trimSession = null;
            CancelTrim();
            if (trimMoved && session.Commit()) model.Announce(model.UndoActionName ?? "Trim clip");
            itemMessage = session.Reason;
            Draw(); args.Handled = true;
        };
        handle.PointerCanceled += (_, _) => { CancelTrim(); Draw(); };
        handle.PointerCaptureLost += (_, _) => { if (trimming) { CancelTrim(); Draw(); } };
    }
    private void PreviewClipTrim(Point point)
    {
        if (model is null || trimId is null || trimSession is null) return;
        trimMoved = Math.Abs(point.X - trimOriginX) >= 3;
        var edge = trimStart ? TimelineEdge.Start : TimelineEdge.End;
        var original = trimStart ? viewport.First : viewport.Last;
        if (trimMoved) UpdateViewport(point.X);
        else { trimFirst = viewport.First; trimLast = viewport.Last; UpdateViewport(); }
        var final = trimStart ? trimFirst : trimLast;
        if (!trimMoved || original == final || original < 0 || final < 0)
        {
            trimSession.Cancel(); gestureReadout = null; itemFeedbackOrigin = null; DrawItemFeedback(track.ActualWidth); return;
        }
        double Time(int index) => trimStart ? model.Words[index].Start : model.Words[index].End;
        trimSession.Preview([new TimelineEdit.Trim(new(TimelineItemType.Clip, trimId), edge, Time(final))]);
        if (trimSession.Reason is not null) { trimFirst = viewport.First; trimLast = viewport.Last; UpdateViewport(); }
        var length = model.Words[trimLast].End - model.Words[trimFirst].Start;
        gestureReadout = trimSession.Reason ?? $"{(trimStart ? "In" : "Out")} {TimelineItemEditing.Delta(Time(final) - Time(original))} · {TimelineItemEditing.Seconds(length)}";
        itemFeedbackOrigin = point;
        DrawItemFeedback(track.ActualWidth);
    }
    private TimelineRange ReadTrim(bool start)
    {
        return start ? frame.Start : frame.End;
    }
    private void ChangeTrim(bool start, int target)
    {
        if (model is null || model.IsReadOnly || model.Busy || renderingBlocked) return;
        if (model?.State?.ActiveClipId is not { } id || model.Clips.FirstOrDefault(clip => clip.Id == id) is not { } clip) return;
        var first = model.Index(clip.Clip.StartWordId); var last = model.Index(clip.Clip.EndWordId);
        (first, last) = TimelineLayout.Trim(first, last, target, model.Words.Count, start);
        TimelineLayout.CommitTrim(model, id, first, last);
    }
    private void CancelTrim()
    {
        if (trimming) { gestureReadout = null; itemFeedbackOrigin = null; }
        trimming = false; trimSession?.Cancel(); trimSession = null; trimId = null;
        startHandle.ReleasePointerCaptures(); endHandle.ReleasePointerCaptures();
    }

    private bool compactChat;
    internal void SetCompactChat(bool compact)
    {
        if (compactChat == compact) return;
        compactChat = compact;
        Draw();
    }

    private void Draw()
    {
        var width = track.ActualWidth;
        if (model is null || width <= 0 || plan is null) return;
        RefreshItemProjection();
        RefreshItemAudio();
        HashSet<TimelineLane>? occupied = null;
        if (compactChat)
        {
            occupied = [TimelineLane.V1, .. (itemLayout?.Items ?? []).Select(item => item.Lane), .. proposalGhosts.Select(ghost => ghost.Lane)];
            if (model.Project.Media.Source.Audio is not null) occupied.Add(TimelineLane.A1);
            if (captionCues.Count > 0) occupied.Add(TimelineLane.CC);
        }
        PlanStoryJoins(animation.IsEnabled ? new TimelineWindow(Math.Min(view.Start, animationEnd.Start), Math.Max(view.End, animationEnd.End)) : view, width);
        metrics = TimelineLayout.Tracks(heightPicker.SelectedIndex, itemLayout?.RowCounts, occupied, CollapsedLanes(), JoinRowHeight);
        RefreshItemBar();
        track.Height = canvas.Height = handles.Height = metrics.Height;
        // WinUI geometry is single-owner, including identical clips on separate layers.
        canvas.Clip = new RectangleGeometry { Rect = new(0, 0, width, metrics.Height) };
        handles.Clip = new RectangleGeometry { Rect = new(0, 0, width, metrics.Height) };
        canvas.Background = Brush("VcTimelineLaneBrush");
        leftDim.Fill = rightDim.Fill = Brush("VcTimelineScopeDimBrush");
        leftDim.Height = rightDim.Height = metrics.MusicTop + metrics.MusicHeight - metrics.CaptionTop;
        Canvas.SetTop(leftDim, metrics.CaptionTop); Canvas.SetTop(rightDim, metrics.CaptionTop);
        slider.Margin = new(0, TimelineLayout.OverviewHeight, 0, 0);
        slider.Height = metrics.Height - TimelineLayout.OverviewHeight;
        playhead.Height = metrics.MusicTop + metrics.MusicHeight - TimelineLayout.OverviewHeight - 11;
        Canvas.SetTop(playhead, TimelineLayout.OverviewHeight + 11); Canvas.SetTop(head, TimelineLayout.OverviewHeight + 11);
        geometryBand.Height = 30; Canvas.SetTop(geometryBand, metrics.VideoTop);
        viewportTransform.ScaleY = (metrics.MusicTop + metrics.MusicHeight - metrics.VideoTop) / 30;
        Canvas.SetTop(audioDrawing, metrics.AudioTop); audioTransform.ScaleY = metrics.AudioHeight / 30;
        Canvas.SetTop(videoDrawing, metrics.VideoTop); videoTransform.ScaleY = metrics.VideoHeight / 30;
        Canvas.SetTop(videoSeamDrawing, metrics.VideoTop); videoSeamTransform.ScaleY = metrics.VideoHeight / 30;
        videoDrawing.Visibility = filmstrip.Visibility = videoSeamDrawing.Visibility = videoName.Visibility = model.Project.Media.Source.Video is not null ? Visibility.Visible : Visibility.Collapsed;
        Canvas.SetTop(filmstrip, metrics.VideoTop + 11); filmstrip.Height = Math.Max(0, metrics.VideoHeight - 11);
        Canvas.SetTop(videoName, metrics.VideoTop); Canvas.SetLeft(videoName, 4); videoName.Width = Math.Max(0, width - 8);
        videoName.Text = System.IO.Path.GetFileNameWithoutExtension(model.Project.Media.Source.AbsolutePath);
        slider.IsEnabled = !renderingBlocked && !model.IsReadOnly;
        foreach (var button in transport.Children.OfType<Button>()) button.IsEnabled = slider.IsEnabled;
        play.IsEnabled = slider.IsEnabled && recordingPlaybackReason is null;
        stateMessage.Text = renderingBlocked ? "Timeline preview isn't available for this edit. Your media and edits are safe." : model.IsReadOnly ? "Relink the source to preview this take."
            : waveformUnavailable ? "Waveform unavailable. Your media and edits are safe." : "";
        stateMessage.Visibility = stateMessage.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        laneDrawing.Visibility = renderingBlocked || model.IsReadOnly ? Visibility.Collapsed : Visibility.Visible;
        rendered = animation.IsEnabled ? new(Math.Min(view.Start, animationEnd.Start), Math.Max(view.End, animationEnd.End)) : view;
        scene.Build(model, plan, rendered, [], width, Edited, story);
        var tile = scene.Tiles.Get(plan, envelope, rendered, width, Edited, story, KeptWords(), GuardGaps(), DevicePixels());
        var data = MediaGeometry(tile);
        // While a scope change animates, the tile spans both windows under a moving transform, so its seams would be spaced and
        // snapped for the wrong view: they wait for the final draw, picked and snapped for the view it ends on (L11).
        var seamsShown = !animation.IsEnabled;
        visibleSeams = seamsShown && Edited ? tile.SeamMarks : [];
        var namedPiece = tile.Video.FirstOrDefault(piece => piece.Width >= 60);
        videoName.Visibility = namedPiece.Width >= 60 && metrics.VideoHeight > 0 ? Visibility.Visible : Visibility.Collapsed;
        Canvas.SetLeft(videoName, namedPiece.X + 4); videoName.Width = Math.Max(0, namedPiece.Width - 8);
        for (var index = 0; index < mediaPaths.Length; index++) mediaPaths[index].Data = data.Paths[index];
        mediaPaths[0].Fill = Brush("VcTimelineAudioPieceBrush");
        mediaPaths[1].Fill = mediaPaths[2].Fill = Brush("VcTimelineWaveBrush"); mediaPaths[1].Opacity = .62;
        mediaPaths[3].Fill = mediaPaths[4].Fill = Brush("VcTimelineGhostWaveBrush");
        mediaPaths[5].Stroke = Brush("VcTimelineCutOutlineBrush"); mediaPaths[5].StrokeThickness = 1; mediaPaths[5].StrokeDashArray = [3, 3];
        mediaPaths[6].Fill = Brush("VcCutStrokeBrush");
        mediaPaths[7].Stroke = mediaPaths[9].Stroke = Brush("VcTimelinePieceBrush"); mediaPaths[7].StrokeThickness = mediaPaths[9].StrokeThickness = 1;
        mediaPaths[8].Fill = Brush("VcTimelineVideoPieceBrush");
        videoSeams.Data = data.VideoSeams; videoSeams.Fill = Brush("VcCutStrokeBrush");
        audioBaseline.Data = data.Baseline; audioBaseline.Fill = Brush("VcTimelineTickBrush");
        wordCapsules.Data = data.Capsules; wordCapsules.Fill = Brush("VcTimelineWaveBrush");
        audioSeamEdges.Data = data.SeamEdges; videoSeamEdges.Data = data.VideoSeamEdges;
        audioSeamEdges.Fill = videoSeamEdges.Fill = Brush("VcTimelineSeamBrush");
        mediaPaths[6].Visibility = videoSeams.Visibility = audioSeamEdges.Visibility = videoSeamEdges.Visibility =
            seamsShown ? Visibility.Visible : Visibility.Collapsed;
        // A contrast theme gives the ghosted waveform and the hatch the same GrayText, so the ghost gives way to the hatch (G14).
        mediaPaths[3].Visibility = mediaPaths[4].Visibility = Ui.HighContrast && !Edited ? Visibility.Collapsed : Visibility.Visible;
        scrollThumb.Fill = Brush("VcTimelineScrollerBrush"); Canvas.SetTop(scrollThumb, metrics.Height - 6);
        scrollRange.Visibility = scrollThumb.Visibility = view.Duration + .001 < AxisDuration ? Visibility.Visible : Visibility.Collapsed;
        for (var index = 0; index < scene.Layers.Length; index++)
        {
            var path = (Microsoft.UI.Xaml.Shapes.Path)retained.Nodes[index];
            path.Visibility = index is 8 or 10 ? Visibility.Visible : Visibility.Collapsed;
            if (index is not (8 or 10)) continue;
            path.Data = Geometry(scene.Layers[index], false);
            path.Fill = Brush(index == 8 ? "VcTintDefaultBrush" : "VcAiTintBrush");
            path.Opacity = index == 8 ? .07 : .1;
        }
        DrawHeaders(); DrawOverview(width); DrawRuler(width); DrawCaptions(width); DrawAskRange(width); DrawStory(width); DrawWordTicks(width);
        DrawGraphics(width, tile);
        DrawSelectionReadout();
        RefreshCutEdgeRow();
        updatingControls = true;
        zoom.Value = AxisDuration > .1 ? Math.Clamp(Math.Log(Math.Max(1, AxisDuration / view.Duration)) / Math.Log(AxisDuration / .1) * 100, 0, 100) : 0;
        updatingControls = false;
        if (!renderingBlocked && !model.IsReadOnly && model.Project.Media.Source.Video is not null && IsLoaded) RequestFilmstrip(tile, width);
        else ClearFilmstrip();
        UpdateViewport();
        UpdatePreferredPanelHeight();
    }

    private void UpdatePreferredPanelHeight()
    {
        var height = PreferredPanelHeight;
        if (height == preferredHeight) return;
        preferredHeight = height;
        PreferredPanelHeightChanged?.Invoke(this, height);
    }
    /// <summary>The kept words in take time while there is no waveform, for A1's capsules (G2); kept per edit state.</summary>
    private void XamlRootChanged(XamlRoot sender, XamlRootChangedEventArgs args) => Draw();

    /// <summary>Where the lanes land in device pixels (K6, L4): the display's scale and the canvas origin's signed device position,
    /// so the tiles snap seams and the zero line in device space by the shared rule.</summary>
    private TimelinePixels DevicePixels()
    {
        if (canvas.XamlRoot is not { } root) return TimelinePixels.Logical;
        var scale = root.RasterizationScale;
        var origin = canvas.TransformToVisual(null).TransformPoint(new Windows.Foundation.Point(0, 0));
        return TimelinePixels.At(scale, origin.X * scale, origin.Y * scale, metrics.AudioTop, metrics.AudioHeight);
    }

    private IReadOnlyList<TimeRange>? KeptWords()
    {
        if (envelope is not null || model?.State is not { } state) return null;
        if (ReferenceEquals(keptWordCache.State, state)) return keptWordCache.Words;
        var words = model.Words.Where(word => !state.CutWordIds.Contains(word.Id)).Select(word => new TimeRange(word.Start, word.End)).ToArray();
        keptWordCache = (state, words);
        return words;
    }

    /// <summary>The gaps between recordings in take time on Source, which hold no take, so they are never hatched (G12).</summary>
    private IReadOnlyList<TimeRange>? GuardGaps()
    {
        if (Edited || story is not null || model?.HasSeveralRecordings != true || model.RecordingClock is not { } clock) return null;
        if (ReferenceEquals(guardGapCache.Clock, clock)) return guardGapCache.Gaps;
        var gaps = clock.GuardGaps.Select(gap => new TimeRange((double)gap.Start / clock.SampleRate, (double)gap.End / clock.SampleRate)).ToArray();
        guardGapCache = (clock, gaps);
        return gaps;
    }

    private TimelineMediaGeometry<PathGeometry> MediaGeometry(TimelineMediaTile tile)
    {
        for (var node = geometryCache.First; node is not null; node = node.Next)
            if (ReferenceEquals(node.Value.Tile, tile))
            {
                var result = node.Value.Geometry; geometryCache.Remove(node); geometryCache.AddFirst(node); return result;
            }
        var data = new TimelineMediaGeometry<PathGeometry>(tile, (marks, rounded) => Geometry(marks, false, rounded));
        geometryCache.AddFirst((tile, data));
        if (geometryCache.Count > TimelineTileCache.Capacity) geometryCache.RemoveLast();
        return data;
    }
    private void DrawHeaders()
    {
        string[] names = [model?.CaptionStyleId == "off" ? "Captions off" : "Captions", "Titles & effects", "B-roll & pictures", "Zoom, looks & speed",
            "Video", model?.Project.Media.Source.Audio is null ? "No audio" : "Voice", "Sounds", "Music"];
        foreach (var lane in Enum.GetValues<TimelineLane>())
        {
            var index = (int)lane;
            headerIds[index].Text = lane.ToString();
            if (headerNames[index].Text != names[index])
            {
                headerNames[index].Text = names[index];
                ToolTipService.SetToolTip(headerNames[index], names[index]);
                ToolTipService.SetToolTip(headerIds[index], names[index]);
            }
            var sliver = metrics.RowHeight(lane) == 10;
            headerIds[index].FontSize = sliver ? 8 : 10;
            headerNames[index].FontSize = sliver ? 8 : 11;
            Canvas.SetTop(headerIds[index], metrics.Top(lane) + (sliver ? -1 : 4)); Canvas.SetTop(headerNames[index], metrics.Top(lane) + (sliver ? -1 : 4));
            headerIds[index].Foreground = Brush("VcTextSecondaryBrush"); headerNames[index].Foreground = Brush("VcTextTertiaryBrush");
        }
    }

    internal void SetWorkingClips(IReadOnlySet<string> clips)
    {
        if (workingClips.SetEquals(clips)) return;
        workingClips = clips;
        Draw();
    }

    private void DrawOverview(double width)
    {
        if (model is null) return;
        var duration = Math.Max(.001, AxisDuration);
        var all = new List<TimelineMark>(); var active = new List<TimelineMark>(); var suggested = new List<TimelineMark>();
        var working = new List<TimelineMark>();
        double[] rowEnds = [0, 0];
        var badgeIndex = 0;
        Array.Clear(overviewBadgeVisible);
        overview.Visibility = overviewWindow.Visibility = story is null ? Visibility.Visible : Visibility.Collapsed;
        foreach (var (clip, part) in story is null ? model.Clips.SelectMany(clip => clip.Clip.PlayParts.Select(part => (clip, part))) : [])
        {
            var first = model.Index(part.StartWordId); var last = model.Index(part.EndWordId);
            if (first < 0 || last < first || last >= model.Words.Count) continue;
            var left = Math.Clamp(ToDisplay(model.Words[first].Start) / duration * width, 0, width);
            var right = Math.Clamp(ToDisplay(model.Words[last].End) / duration * width, 0, width);
            if (right <= left) continue;
            var row = left >= rowEnds[0] ? 0 : 1;
            rowEnds[row] = Math.Max(rowEnds[row], right);
            var mark = new TimelineMark(left, 3 + row * 9, right - left, 8);
            (clip.IsSuggested ? suggested : clip.Id == model.State?.ActiveClipId ? active : all).Add(mark);
            if (workingClips.Contains(clip.Id)) working.Add(mark);
            if (right - left < 18 || badgeIndex >= TimelineRetainedPool<object>.Badges) continue;
            var badge = (Grid)retained.Nodes[TimelineRetainedPool<object>.Layers + badgeIndex];
            ((Rectangle)badge.Children[0]).Fill = null;
            var label = (TextBlock)badge.Children[1];
            label.Text = clip.Number.ToString(System.Globalization.CultureInfo.InvariantCulture);
            label.Foreground = Brush("VcTimelineClipBracketBrush"); label.FontSize = 9;
            badge.Height = 9; Canvas.SetTop(badge, mark.Y - 1); Canvas.SetLeft(badge, left);
            overviewBadgeLeft[badgeIndex] = left; overviewBadgeVisible[badgeIndex++] = true;
        }
        overviewClips.Data = Geometry(all, false); overviewActive.Data = Geometry(active, false); overviewSuggestions.Data = Geometry(suggested, false);
        overviewClips.Fill = overviewActive.Fill = overviewSuggestions.Stroke = Brush("VcTimelineClipBracketBrush");
        overviewClips.Opacity = .24; overviewActive.Opacity = .42;
        overviewWorking.Data = Geometry(working, false);
        UpdateWorkerShimmer(working.Count > 0);
        overviewWindow.Stroke = Brush("VcTextSecondaryBrush"); Canvas.SetTop(overviewWindow, 2);
        overviewHead.Fill = Brush("VcTintDefaultBrush"); Canvas.SetTop(overviewHead, 2);
        overview.Refresh();
    }

    private void UpdateWorkerShimmer(bool visible)
    {
        if (!visible || !IsLoaded || !Ui.AnimationsEnabled || Brush("VcTimelineClipBracketBrush") is not SolidColorBrush tint)
        {
            StopWorkerShimmer();
            overviewWorking.Fill = visible ? Brush("VcTimelineClipBracketBrush") : null;
            overviewWorking.Opacity = .72;
            return;
        }
        if (workerShimmer is not null && workerShimmerColor == tint.Color) return;
        StopWorkerShimmer();
        workerShimmerColor = tint.Color;
        var shaded = tint.Color;
        shaded.A = (byte)(shaded.A * .30);
        var offset = new TranslateTransform();
        var sweep = new LinearGradientBrush { StartPoint = new(0, .5), EndPoint = new(1, .5), RelativeTransform = offset };
        sweep.GradientStops.Add(new Microsoft.UI.Xaml.Media.GradientStop { Color = shaded, Offset = .25 });
        sweep.GradientStops.Add(new Microsoft.UI.Xaml.Media.GradientStop { Color = tint.Color, Offset = .5 });
        sweep.GradientStops.Add(new Microsoft.UI.Xaml.Media.GradientStop { Color = shaded, Offset = .75 });
        overviewWorking.Fill = sweep;
        overviewWorking.Opacity = .82;
        var move = new DoubleAnimation { From = -1, To = 1, Duration = new Duration(TimeSpan.FromSeconds(1.7)),
            EnableDependentAnimation = true, RepeatBehavior = RepeatBehavior.Forever };
        Storyboard.SetTarget(move, offset);
        Storyboard.SetTargetProperty(move, "X");
        workerShimmer = new Storyboard();
        workerShimmer.Children.Add(move);
        workerShimmer.Begin();
    }

    private void StopWorkerShimmer()
    {
        workerShimmer?.Stop();
        workerShimmer = null;
    }
    private void DrawStory(double width)
    {
        storyLane.Children.Clear(); storyOverview.Children.Clear(); recordingOverview.Children.Clear();
        joinMarkers.Width = width;
        joinMarkers.Height = metrics.Height;
        visibleJoins.Clear();
        RefreshStoryJoinRow();
        recordingOverview.Height = RecordingOverviewHeight;
        if (story is null || model is null)
        {
            foreach (var number in shownJoins.Leaving(visibleJoins)) joinButtons[number].Visibility = Visibility.Collapsed;
            AutomationProperties.SetHelpText(slider, GestureHelp);
            DrawRecordingSource(width);
            return;
        }
        var take = Math.Max(.001, SourceDuration);
        var multiRecording = model.StoryRecordingRegions.Count > 1;
        var height = metrics.AudioHeight;
        foreach (var band in story.Bands(Edited))
        {
            var left = Math.Clamp(rendered.X(band.Range.Start, width), 0, width);
            var right = Math.Clamp(rendered.X(band.Range.End, width), 0, width);
            if (right <= left) continue;
            var brush = multiRecording && band.Part.Recording is { } region
                ? RecordingStyle.Brush(this, region, band.Part.RecordingShade) : StoryPartStyle.Brush(this, band.Part.Number);
            Paint(storyLane, brush, left, metrics.AudioTop, right - left, height, .14);
            Paint(storyLane, brush, left, metrics.AudioTop, right - left, 2, 1);
            if (multiRecording && band.Part.Recording is { } recording)
            {
                Paint(storyLane, brush, left, metrics.VideoTop, right - left, 3, 1);
                storyLane.Children.Add(StoryLabel($"{recording.Label} · {band.Part.LocalTime(band.Part.Start)}",
                    left + 4, metrics.VideoTop + 5, Math.Max(0, right - left - 4)));
                if (recording.GainDb != 0)
                    storyLane.Children.Add(StoryLabel(FormattableString.Invariant($"{(recording.GainDb < 0 ? "−" : "+")}{Math.Abs(recording.GainDb):0.0} dB"),
                        left + 4, metrics.AudioTop + 15, Math.Max(0, right - left - 4)));
            }
            if (right - left >= 22)
            {
                var label = StoryLabel(right - left >= 75 ? $"{band.Part.Number} · {EditorViewModel.Duration(band.Part.Start)}" : $"{band.Part.Number}",
                    left + 4, metrics.AudioTop + 3, right - left - 4);
                label.Foreground = Brush("VcTextPrimaryBrush");
                ToolTipService.SetToolTip(label, $"Part {band.Part.Number} · {band.Part.TakeTime}");
                storyLane.Children.Add(label);
            }
        }
        foreach (var seam in story.Seams(Edited))
        {
            var left = rendered.X(seam.Position, width);
            if (left < 0 || left > width) continue;
            Paint(storyLane, Brush("VcTextPrimaryBrush"), left - seam.Width / 2.0, metrics.AudioTop, seam.Width, height, 1);
            if (multiRecording) Paint(storyLane, Brush("VcTextPrimaryBrush"), left - seam.Width / 2.0, metrics.VideoTop, seam.Width, metrics.VideoHeight, 1);
            var label = StoryLabel(seam.Label, left + 3, metrics.AudioTop + height - 15, Math.Max(0, width - left - 3));
            AutomationProperties.SetName(label, seam.Description);
            storyLane.Children.Add(label);
        }
        // Each join in view in the join row (issue #136): centred on its edit on the first line it clears, 32 epx at least,
        // never over another (G3), sized from its text rather than a collapsed button (G8), naming its incoming part (G9).
        foreach (var place in joinPlaces)
        {
            var number = place.Join.Position + 1;
            visibleJoins.Add(number);
            var button = StoryJoinButton(number);
            button.Visibility = Visibility.Visible;
            SetJoinContent(button, place.Join, place.Text);
            AutomationProperties.SetName(button, place.Spoken);
            ToolTipService.SetToolTip(button, place.Spoken);
            button.Width = place.Slot.Width;
            button.Height = TimelineGraphics.MinimumHitTarget;
            Canvas.SetLeft(button, place.Slot.Left);
            Canvas.SetTop(button, metrics.JoinTop + 1 + place.Slot.Line * (TimelineGraphics.MinimumHitTarget + 1));
        }
        // Only the controls that left the view since the last draw (L7); those in view were shown above, a returning one too.
        foreach (var number in shownJoins.Leaving(visibleJoins)) joinButtons[number].Visibility = Visibility.Collapsed;
        foreach (var position in story.RecordingOverview.Count == 0 ? story.Overview : [])
            Paint(storyOverview, StoryPartStyle.Brush(this, position.Part.Number), position.Range.Start / take * width, 7,
                Math.Max(1, (position.Range.End - position.Range.Start) / take * width), 10, .9);
        var rowIndex = 0;
        foreach (var row in story.RecordingOverview)
        {
            var top = rowIndex++ * 18;
            var laneStart = TimelineLayout.HeaderWidth;
            var duration = Math.Max(.001, row.Duration);
            recordingOverview.Children.Add(StoryLabel(row.Recording.Label, 8, top, laneStart - 8));
            Paint(recordingOverview, Brush("VcLineStrongBrush"), laneStart, top + 12, width, 1, .5);
            foreach (var band in row.Parts)
            {
                var left = laneStart + band.Range.Start / duration * width;
                var length = Math.Max(1, (band.Range.End - band.Range.Start) / duration * width);
                Paint(recordingOverview, RecordingStyle.Brush(this, row.Recording, band.Part.RecordingShade), left, top + 1, length, 11, .65);
                recordingOverview.Children.Add(StoryLabel($"{band.Part.Number}", left + 2, top - 2, Math.Max(0, length - 2)));
            }
        }
        AutomationProperties.SetHelpText(slider,
            "Parts in play order. Take positions: " + string.Join(", ", story.Overview.Select(band => $"part {band.Part.Number}, {band.Part.TakeTime}")) +
            ". " + string.Join(". ", story.Seams(Edited).Select(seam => seam.Description)));

    }

    private void DrawRecordingSource(double width)
    {
        if (Edited || model?.HasSeveralRecordings != true || model.RecordingClock is not { } clock) return;
        double At(long sample) => Math.Clamp(rendered.X((double)sample / clock.SampleRate, width), 0, width);
        foreach (var region in clock.Regions)
        {
            var left = At(region.OffsetSamples);
            var right = At(region.EndSample);
            if (right <= left) continue;
            Paint(storyLane, RecordingStyle.Brush(this, region), left, metrics.VideoTop, right - left, 3, 1);
            storyLane.Children.Add(StoryLabel(region.Label, left + 4, metrics.VideoTop + 5, Math.Max(0, right - left - 4)));
        }
        foreach (var gap in clock.GuardGaps)
        {
            var left = At(gap.Start);
            var right = At(gap.End);
            if (right <= left) continue;
            var height = metrics.AudioTop + metrics.AudioHeight - metrics.VideoTop;
            for (var position = left; position < right; position += 5)
                Paint(storyLane, Brush("VcLineStrongBrush"), position, metrics.VideoTop, Math.Min(2, right - position), height, .48);
            var label = StoryLabel("Between recordings", left + 2, metrics.VideoTop + 5, Math.Max(0, right - left - 2));
            ToolTipService.SetToolTip(label, "Between recordings");
            storyLane.Children.Add(label);
        }
    }

    private TextBlock StoryLabel(string text, double left, double top, double maxWidth)
    {
        var label = new TextBlock { Text = text, FontSize = 10, FontFamily = time.FontFamily, MaxWidth = maxWidth,
            TextTrimming = TextTrimming.CharacterEllipsis, Foreground = Brush("VcTextPrimaryBrush") };
        Canvas.SetLeft(label, left); Canvas.SetTop(label, top);
        return label;
    }
    private static void Paint(Canvas canvas, Brush brush, double left, double top, double markWidth, double markHeight, double opacity)
    {
        var mark = new Rectangle { Fill = brush, Width = markWidth, Height = markHeight, Opacity = opacity };
        Canvas.SetLeft(mark, left); Canvas.SetTop(mark, top);
        canvas.Children.Add(mark);
    }
    private void DrawRuler(double width)
    {
        if (model is null) return;
        var marks = new List<TimelineMark>();
        var bounds = ClipBounds();
        double[] brackets = bounds is { } range ? [view.X(ToDisplay(range.Start), width), view.X(ToDisplay(range.End), width)] : [];
        var count = 0;
        var origin = Edited && bounds is { } clip ? ToDisplay(clip.Start) : 0;
        foreach (var tick in TimelineRuler.Ticks(new(rendered.Start - origin, rendered.End - origin), width / rendered.Duration))
        {
            var horizontal = rendered.X(tick.Time + origin, width);
            marks.Add(new(horizontal, TimelineLayout.OverviewHeight + (tick.Major ? 0 : 16), 0, tick.Major ? 22 : 6));
            if (!tick.Major || tick.Time < 0 || count >= ticks.Length) continue;
            var label = ticks[count];
            label.Text = EditorViewModel.Timecode(tick.Time); label.Foreground = Brush("VcTimelineRulerLabelBrush");
            label.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
            if (TimelineRuler.LabelX(horizontal, label.DesiredSize.Width, brackets, brackets.Length > 0 ? brackets[0] : null, width) is not { } left) continue;
            label.Visibility = Visibility.Visible; Canvas.SetLeft(label, left); Canvas.SetTop(label, TimelineLayout.OverviewHeight - 2);
            tickTimes[count] = tick.Time + origin; tickOffsets[count] = left - horizontal; count++;
        }
        for (var index = count; index < ticks.Length; index++) ticks[index].Visibility = Visibility.Collapsed;
        tickCount = count;
        // 0.5 s, 0.1 s or frame ticks between the seconds, 3 epx tall (issue #41).
        foreach (var time in TimelineRuler.SubsecondTicks(new(rendered.Start - origin, rendered.End - origin), width / rendered.Duration, model.TimelineFrameRate))
            if (time >= 0) marks.Add(new(rendered.X(time + origin, width), TimelineLayout.OverviewHeight + TimelineLayout.RulerHeight - 3, 0, 3));
        rulerTicks.Data = Geometry(marks, true); rulerTicks.Stroke = Brush("VcTimelineTickBrush");
        trimBrackets.Stroke = Brush("VcTimelineClipBracketBrush");
        selectionBar.Fill = Brush("VcTintDefaultBrush");
        Canvas.SetTop(selectionBar, TimelineLayout.OverviewHeight + TimelineLayout.RulerHeight - 3);
        // The ruler's bar draws the exact range itself when there is one, else the selected words.
        var selected = model.ExactRangeSource is { } exact ? (exact.Start, exact.End)
            : model.HasSelection ? (model.Words[model.SelectionStart].Start, model.Words[model.SelectionEnd].End) : ((double, double)?)null;
        // In a story, from the first part it holds to the last, leaving out a part it only touches.
        var shown = selected is not { } span ? null : story is not null ? story.Span(new(span.Item1, span.Item2), Edited)
            : ((double Start, double End)?)(ToDisplay(span.Item1), ToDisplay(span.Item2));
        if (shown is { } bar)
        {
            var start = view.X(bar.Start, width);
            var end = view.X(bar.End, width);
            var left = Math.Clamp(start, 0, width);
            var right = Math.Clamp(end, 0, width);
            Canvas.SetLeft(selectionBar, left); selectionBar.Width = Math.Max(0, right - left);
            // The brackets at the range's true ends, so an end out of view draws none (G4).
            DrawRangeBrackets(start, end, width);
        }
        else
        {
            selectionBar.Width = 0;
            DrawRangeBrackets(null, null, width);
        }
    }
    /// <summary>From 100 epx per second, A1 ticks each word's start from its top and each end from its bottom, 1 epx wide and
    /// 5 tall in <c>timeline.tick</c>: what a word drag grabs (issue #41).</summary>
    private void DrawWordTicks(double width)
    {
        if (model is null || renderingBlocked || model.IsReadOnly || width / rendered.Duration < WordTickZoom) { wordTicks.Data = null; return; }
        var edges = model.TimelineWordEdges(rendered.Start, rendered.End, ToDisplay, story is null ? FromDisplay : null, Edited);
        var top = metrics.AudioTop + 2; var bottom = metrics.AudioTop + metrics.AudioHeight - 2 - WordTick;
        var marks = edges.Starts.Select(time => new TimelineMark(rendered.X(time, width) + .5, top, 0, WordTick))
            .Concat(edges.Ends.Select(time => new TimelineMark(rendered.X(time, width) - .5, bottom, 0, WordTick)));
        wordTicks.Data = Geometry(marks, true); wordTicks.Stroke = Brush("VcTimelineTickBrush");
    }
    /// <summary>The playhead's Narrator help on a single take or clip (issue #41).</summary>
    private const string GestureHelp = "Drag to scrub; Shift+drag snaps to word starts. Ctrl+drag selects words, or keeps an exact range with Snap off. " +
        "Shift+click extends the selection. Comma and period step one frame; with Shift, to the previous or next word edge. I and O set the range's In and Out.";
    private const double WordTickZoom = 100;
    private const double WordTick = 5;
    private void DrawCaptions(double width)
    {
        var blocks = new List<TimelineMark>(); var cuts = new List<TimelineMark>();
        var indices = TimelineCaptions.Indices(captionCues, new(rendered.Start, rendered.End));
        var labelIndex = 0; var previousPixel = -1;
        var visible = model?.CaptionStyleId != "off" && !renderingBlocked;
        for (var index = indices.Start.Value; visible && index < indices.End.Value; index++)
        {
            var cue = captionCues[index];
            var left = Math.Clamp(rendered.X(cue.Range.Start, width), 0, width);
            var right = Math.Clamp(rendered.X(cue.Range.End, width), 0, width);
            if (right <= left || (int)left == previousPixel) continue;
            previousPixel = (int)left;
            var span = Math.Max(1, right - left - 1);
            blocks.Add(new(left, metrics.CaptionTop + 2, span, metrics.CaptionHeight - 4));
            foreach (var cut in cue.Cuts)
            {
                var cutLeft = Math.Clamp(rendered.X(cut.Start, width), left, right);
                var cutRight = Math.Clamp(rendered.X(cut.End, width), cutLeft, right);
                cuts.Add(new(cutLeft, metrics.CaptionTop + 2, cutRight - cutLeft, metrics.CaptionHeight - 4));
            }
            if (span < 24 || labelIndex >= cueBlocks.Length) continue;
            var block = cueBlocks[labelIndex++];
            var text = (TextBlock)block.Child;
            double Measure(string candidate) { text.Text = candidate; text.Measure(new(double.PositiveInfinity, double.PositiveInfinity)); return text.DesiredSize.Width; }
            text.Text = TimelineLayout.FitWords(cue.Text, span, Measure);
            text.Foreground = Brush("VcTimelineCueTextBrush");
            block.Visibility = Visibility.Visible; block.Width = span; block.Height = metrics.CaptionHeight - 4;
            Canvas.SetLeft(block, left); Canvas.SetTop(block, metrics.CaptionTop + 2);
        }
        for (var index = labelIndex; index < cueBlocks.Length; index++) cueBlocks[index].Visibility = Visibility.Collapsed;
        cueBackgrounds.Data = Geometry(blocks, false, true); cueBackgrounds.Fill = Brush("VcTimelineCueBrush");
        cueCuts.Data = Geometry(cuts, false); cueCuts.Fill = Brush("VcTimelineLaneBrush"); cueCuts.Opacity = .42;
    }
    private void AskClaudeChanged(object? sender, EventArgs args) => DispatcherQueue.TryEnqueue(Draw);

    /// <summary>The FX lane: each Ask Claude effect of the open scope as a labelled block (source times on the display axis), the
    /// dragged range, and the toolbar's "✦ Ask Claude · 0:12–0:15" while a range is marked.</summary>
    private void DrawAskRange(double width)
    {
        // The exact range draws its own band and carries ✦ Ask Claude in the edit bar (issue #41).
        var exact = model?.ExactRange is not null;
        (double Start, double End)? aimed = null;
        if (model is not null && chatAim is { Kind: AgentAimKind.Range, Start: { } start, End: { } end } &&
            chatAim.ClipId == model.Project.Edits.ActiveClipId)
        {
            try
            {
                var axis = RenderCallerInputs.Timeline(model.Project, chatAim.ClipId);
                aimed = (axis.SourceTime(start), axis.SourceTime(end));
            }
            catch (VoxClipException) { }
        }
        if ((aimed ?? (exact ? null : model?.AskClaudeTimeRange)) is { } range)
        {
            var left = Math.Clamp(rendered.X(ToDisplay(range.Start), width), 0, width);
            var right = Math.Clamp(rendered.X(ToDisplay(range.End), width), 0, width);
            askRange.Visibility = Visibility.Visible;
            askRange.Fill = Brush("VcTintDefaultBrush"); askRange.Opacity = .35;
            askRange.Width = Math.Max(1, right - left); askRange.Height = Math.Max(0, metrics.EffectsHeight - 2);
            Canvas.SetLeft(askRange, left); Canvas.SetTop(askRange, metrics.EffectsTop + 1);
        }
        else askRange.Visibility = Visibility.Collapsed;
        var title = model?.AskClaudeTimeRangeTitle;
        askClaude.Visibility = title is null || ranging || exact ? Visibility.Collapsed : Visibility.Visible;
        askClaude.Content = title ?? "";
        AutomationProperties.SetName(askClaude, title ?? "Ask Claude");
    }

    /// <summary>The toolbar's selection readout: "0.43 s · 12:04.10–12:04.53" for an exact range (length in <c>text.primary</c>, In
    /// and Out in the recording's time in <c>text.tertiary</c>), else "1.6 s selected" for words.</summary>
    private void DrawSelectionReadout()
    {
        if (model is null) return;
        if (model.ExactRangeReadoutParts is { } parts)
        {
            rangeLength.Text = parts.Length; rangeLength.Foreground = Brush("VcTextPrimaryBrush");
            rangeSpan.Text = " · " + parts.Span;
            AutomationProperties.SetName(selectionLength, "Exact range, " + model.ExactRangeReadout);
            return;
        }
        rangeLength.Text = model.HasSelection ? string.Create(System.Globalization.CultureInfo.InvariantCulture,
            $"{Math.Max(0, ToDisplay(model.Words[model.SelectionEnd].End) - ToDisplay(model.Words[model.SelectionStart].Start)):0.0} s selected") : "";
        rangeLength.Foreground = Brush("VcTextSecondaryBrush");
        rangeSpan.Text = "";
        AutomationProperties.SetName(selectionLength, rangeLength.Text);
    }

    /// <summary>Stops a scope animation that a press interrupts and draws once at the view it stopped on, as
    /// <see cref="ChangeWindow"/> does, before the drag starts: the animation hid the seams, and nothing else draws them again
    /// until the drag ends (M4).</summary>
    private void InterruptScopeAnimation()
    {
        if (!animation.IsEnabled) return;
        animation.Stop(); Draw();
    }
    private void ChangeWindow(TimelineWindow next)
    {
        animation.Stop(); CancelTrim();
        view = TimelineLayout.Clamp(next, AxisDuration); Draw(); VisibleRangeChanged?.Invoke(this, VisibleRange);
    }
    private void WheelChanged(object sender, PointerRoutedEventArgs args)
    {
        var point = args.GetCurrentPoint(track);
        var delta = point.Properties.MouseWheelDelta;
        if (InputState.Down(VirtualKey.Control))
            ChangeWindow(TimelineLayout.Zoom(view, AxisDuration, Math.Pow(1.2, delta / 120.0), Math.Clamp(point.Position.X / Math.Max(1, track.ActualWidth), 0, 1)));
        else
        {
            if (laneScroll.ScrollableHeight > 0 && !point.Properties.IsHorizontalMouseWheel && !InputState.Down(VirtualKey.Shift)) return;
            var offset = -delta / 120.0 * view.Duration * .1;
            ChangeWindow(new(view.Start + offset, view.End + offset));
        }
        args.Handled = true;
    }
    private void OverviewPressed(object sender, PointerRoutedEventArgs args)
    {
        if (!args.GetCurrentPoint(overview).Properties.IsLeftButtonPressed) return;
        overviewOrigin = view;
        overviewPosition = CaptureDragPosition();
        var time = Math.Clamp(args.GetCurrentPoint(track).Position.X / Math.Max(1, track.ActualWidth), 0, 1) * AxisDuration;
        overviewGrab = time >= view.Start && time <= view.End ? time - view.Start : view.Duration / 2;
        var target = (TimelineRangeControl)sender;
        overviewDragging = true; target.Focus(FocusState.Pointer); target.CapturePointer(args.Pointer);
        ChangeWindow(new(time - overviewGrab, time - overviewGrab + view.Duration)); args.Handled = true;
    }
    private void OverviewMoved(object sender, PointerRoutedEventArgs args)
    {
        if (!overviewDragging) return;
        var time = Math.Clamp(args.GetCurrentPoint(track).Position.X / Math.Max(1, track.ActualWidth), 0, 1) * AxisDuration;
        ChangeWindow(new(time - overviewGrab, time - overviewGrab + view.Duration)); args.Handled = true;
    }
    private void FinishOverviewDrag() { overviewDragging = false; overviewPosition = null; }
    private void OverviewKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (args.Key is not (VirtualKey.Left or VirtualKey.Right or VirtualKey.Home or VirtualKey.End)) return;
        var start = args.Key switch { VirtualKey.Home => 0, VirtualKey.End => AxisDuration - view.Duration, VirtualKey.Left => view.Start - view.Duration / 10, _ => view.Start + view.Duration / 10 };
        ChangeWindow(new(start, start + view.Duration)); args.Handled = true;
    }
    private async void RequestFilmstrip(TimelineMediaTile tile, double width)
    {
        if (model is null) return;
        var source = model.Project.Media.Source;
        var clock = model.State?.ProjectClock is { Regions.Count: > 1 } projectClock ? projectClock : null;
        var service = App.Services.Thumbnails;
        var count = TimelineFilmstrip.Fill(thumbnailSlots, tile.Pieces, rendered, width, Edited || story is not null ? TimelineAxis.Edited : TimelineAxis.Source);
        var requests = new (MediaReference? Source, double Seconds, string? Key)[count];
        for (var index = 0; index < count; index++)
        {
            var seconds = thumbnailSlots[index].SourceTime;
            var reference = source;
            if (clock is not null)
            {
                if (clock.LocalTime(seconds) is not { } local ||
                    recordingMedia is null || !recordingMedia.TryGetValue(local.Key, out reference) || reference.Video is null) continue;
                seconds = local.LocalSeconds;
            }
            requests[index] = (reference, seconds, service.TimelinePathFor(reference.ContentKey, seconds, reference.Video?.RotationDegrees ?? 0));
        }
        var changed = false;
        for (var index = 0; index < thumbnails.Length; index++)
        {
            var key = index < count ? requests[index].Key : null;
            if (thumbnailKeys[index] != key) changed = true;
        }
        if (changed || filmstripRequest is null) { filmstripRequest?.Cancel(); filmstripRequest?.Dispose(); filmstripRequest = new(); }
        var request = filmstripRequest;
        var jobs = new List<Task>();
        for (var index = 0; index < thumbnails.Length; index++)
        {
            var image = thumbnails[index];
            var item = index < count ? requests[index] : default;
            var key = item.Key;
            if (thumbnailKeys[index] != key)
            {
                image.Source = null; thumbnailLeases[index]?.Dispose(); thumbnailLeases[index] = null; thumbnailKeys[index] = key;
            }
            if (key is not null && item.Source is { } file && request is not null && thumbnailLeases[index] is null && !ReferenceEquals(thumbnailLoading[index], request))
            { thumbnailLoading[index] = request; jobs.Add(LoadThumbnail(index, item.Seconds, key, file, service, request)); }
            image.Visibility = key is null ? Visibility.Collapsed : Visibility.Visible;
            if (index >= count) continue;
            Canvas.SetLeft(image, thumbnailSlots[index].X); image.Width = thumbnailSlots[index].Width; image.Height = Math.Max(0, metrics.VideoHeight - 11);
        }
        if (jobs.Count == 0) return;
        try { await Task.WhenAll(jobs); }
        finally
        {
            if (request is not null && !ReferenceEquals(filmstripRequest, request)) request.Dispose();
        }
    }
    private async Task LoadThumbnail(int index, double seconds, string key, MediaReference source, Thumbnails service, CancellationTokenSource request)
    {
        Thumbnails.FrameLease? lease = null;
        try
        {
            lease = await service.GetTimelineAsync(source.ContentKey, source.AbsolutePath, seconds, source.Video?.RotationDegrees ?? 0, request.Token);
            if (lease is null || disposed || request.IsCancellationRequested || !ReferenceEquals(filmstripRequest, request) ||
                model is null || model.IsReadOnly || renderingBlocked || thumbnailKeys[index] != key || !IsLoaded) return;
            var bitmap = new BitmapImage(new Uri(lease.Path));
            thumbnailLeases[index]?.Dispose(); thumbnailLeases[index] = lease; lease = null;
            thumbnails[index].Source = bitmap;
        }
        catch (OperationCanceledException) { }
        catch (Exception exception) when (exception is VoxClipException or IOException or UnauthorizedAccessException or ArgumentException)
        {
            if (ReferenceEquals(filmstripRequest, request) && thumbnailKeys[index] == key) thumbnails[index].Source = null;
        }
        finally
        {
            lease?.Dispose();
            if (ReferenceEquals(thumbnailLoading[index], request)) thumbnailLoading[index] = null;
        }
    }
    private void ClearFilmstrip()
    {
        filmstripRequest?.Cancel(); filmstripRequest?.Dispose(); filmstripRequest = null;
        for (var index = 0; index < thumbnails.Length; index++)
        {
            thumbnails[index].Source = null; thumbnailKeys[index] = null;
            thumbnailLeases[index]?.Dispose(); thumbnailLeases[index] = null;
        }
    }
    private static FrameworkElement CreateRetained(int index)
    {
        if (index < TimelineRetainedPool<object>.Layers) return new Microsoft.UI.Xaml.Shapes.Path();
        var badge = new Grid { Width = 18, Height = 18, Visibility = Visibility.Collapsed };
        badge.Children.Add(new Rectangle { RadiusX = 4, RadiusY = 4, StrokeThickness = 1 });
        badge.Children.Add(new TextBlock { FontSize = 11, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            FontFamily = (FontFamily)Application.Current.Resources["VcMonoFontFamily"], HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center });
        Canvas.SetTop(badge, TimelineLayout.BadgeTop);
        return badge;
    }
    private void UpdateViewport(double? pointer = null, double? source = null)
    {
        if (model is null || plan is null) return;
        frameWidth = track.ActualWidth;
        frame.Compute(viewport, scene, plan, rendered, view, frameWidth, source ?? model.SourceTime, Edited,
            trimming, trimStart, trimId, trimFirst, trimLast, !model.IsReadOnly && !model.Busy, pointer, story, model.TimelineEditedTime, ShowCutsPlayhead);
        trimFirst = frame.First; trimLast = frame.Last;
        retained.Move(view);
        viewportTransform.ScaleX = frame.Scale;
        viewportTransform.TranslateX = frame.Translation;
        laneTransform.ScaleX = frame.Scale; laneTransform.TranslateX = frame.Translation;
        captionTransform.ScaleX = frame.Scale; captionTransform.TranslateX = frame.Translation;
        rulerTransform.ScaleX = frame.Scale; rulerTransform.TranslateX = frame.Translation;
        var bounds = ClipBounds();
        var inBracket = bounds is { } inside ? view.X(ToDisplay(inside.Start), frameWidth) : double.NegativeInfinity;
        var outBracket = bounds is { } outside ? view.X(ToDisplay(outside.End), frameWidth) : double.PositiveInfinity;
        for (var index = 0; index < tickCount; index++)
        {
            var position = view.X(tickTimes[index], frameWidth) + tickOffsets[index];
            var end = position + ticks[index].DesiredSize.Width;
            Canvas.SetLeft(ticks[index], position);
            ticks[index].Visibility = position >= 0 && end <= frameWidth + 6 &&
                !(position - 3 <= inBracket && inBracket <= end + 2) && !(position - 3 <= outBracket && outBracket <= end + 2) ? Visibility.Visible : Visibility.Collapsed;
        }
        leftDim.Width = frame.LeftDim; rightDim.Width = frame.RightDim; Canvas.SetLeft(rightDim, frame.RightEdge);
        bracketTransform.ScaleX = frame.BracketScale; bracketTransform.TranslateX = frame.BracketTranslation;
        startHandle.Visibility = !model.IsStoryClip && frame.HasTrim && frame.StartVisible ? Visibility.Visible : Visibility.Collapsed;
        endHandle.Visibility = !model.IsStoryClip && frame.HasTrim && frame.EndVisible ? Visibility.Visible : Visibility.Collapsed;
        if (frame.HasTrim)
        {
            startHandle.IsEnabled = endHandle.IsEnabled = frame.TrimEnabled && !renderingBlocked;
            Canvas.SetLeft(startHandle, frame.StartLeft); Canvas.SetLeft(endHandle, frame.EndLeft);
            Canvas.SetTop(startHandle, TimelineLayout.OverviewHeight - 5); Canvas.SetTop(endHandle, TimelineLayout.OverviewHeight - 5);
            startHandle.Refresh(); endHandle.Refresh();
        }
        var top = TimelineLayout.OverviewHeight;
        var left = frame.StartVisible ? frame.StartLeft + 16 : -10;
        var right = frame.EndVisible ? frame.EndLeft + 16 : frameWidth + 10;
        bracketFigures[0].StartPoint = new(left, top); bracketLines[0].Point = new(left, top + TimelineLayout.RulerHeight);
        bracketFigures[1].StartPoint = new(left, top); bracketLines[1].Point = new(left + 4, top);
        bracketFigures[2].StartPoint = new(right, top); bracketLines[2].Point = new(right, top + TimelineLayout.RulerHeight);
        bracketFigures[3].StartPoint = new(right, top); bracketLines[3].Point = new(right - 4, top);
        trimBrackets.Visibility = frame.HasTrim ? Visibility.Visible : Visibility.Collapsed;
        overviewWindow.Width = Math.Min(frameWidth, view.Duration / Math.Max(.001, AxisDuration) * frameWidth);
        Canvas.SetLeft(overviewWindow, view.Start / Math.Max(.001, AxisDuration) * frameWidth);
        scrollThumb.Width = overviewWindow.Width; Canvas.SetLeft(scrollThumb, view.Start / Math.Max(.001, AxisDuration) * frameWidth); scrollRange.Refresh();
        DrawItems(frameWidth);
        MovePlayhead();
    }
    private void MovePlayhead()
    {
        playheadTransform.X = frame.PlayheadLeft;
        headTransform.X = frame.HeadLeft;
        playhead.Visibility = head.Visibility = frame.PlayheadVisible && !renderingBlocked ? Visibility.Visible : Visibility.Collapsed;
        var source = frame.Source;
        var clock = Math.Max(0, ToDisplay(source) - (Edited && ClipBounds() is { } bounds ? ToDisplay(bounds.Start) : 0));
        SetClockRun(clockPrefix, viewport.DimClock(clock), ref shownClockPrefix);
        SetClockRun(elapsed, viewport.Clock(clock), ref shownElapsed);
        SetClockRun(clockFrames, viewport.Frames(clock), ref shownClockFrames);
        SetClockRun(sourceElapsed, viewport.SourceClock(source), ref shownSourceElapsed);
        SetClockRun(sourceFrames, viewport.Frames(source), ref shownSourceFrames);
        var overviewX = (story is not null ? source / Math.Max(.001, SourceDuration) : ToDisplay(source) / Math.Max(.001, AxisDuration)) * frameWidth;
        Canvas.SetLeft(overviewHead, Math.Clamp(overviewX, 0, Math.Max(0, frameWidth - 1.5)));
        for (var index = 0; index < overviewBadgeVisible.Length; index++)
            retained.Nodes[TimelineRetainedPool<object>.Layers + index].Visibility = overviewBadgeVisible[index] && Math.Abs(overviewBadgeLeft[index] + 9 - overviewX) > 14 ? Visibility.Visible : Visibility.Collapsed;
        slider.Refresh();
        if (RefreshItemActions()) { MeasureItemBar(); UpdatePreferredPanelHeight(); }
    }
    private static void SetClockRun(Run run, string value, ref string shown)
    {
        if (ReferenceEquals(shown, value)) return;
        shown = value; run.Text = value;
    }
    private static PathGeometry Geometry(IEnumerable<TimelineMark> marks, bool lines, bool rounded = false)
    {
        var geometry = new PathGeometry();
        foreach (var mark in marks)
        {
            var figure = new PathFigure { StartPoint = new(mark.X, mark.Y), IsClosed = !lines, IsFilled = !lines };
            if (lines) figure.Segments.Add(new LineSegment { Point = new(mark.X + mark.Width, mark.Y + mark.Height) });
            else if (rounded)
            {
                var radius = Math.Min(2, Math.Min(mark.Width, mark.Height) / 2);
                figure.StartPoint = new(mark.X + radius, mark.Y);
                void Line(double horizontal, double vertical) => figure.Segments.Add(new LineSegment { Point = new(horizontal, vertical) });
                void Arc(double horizontal, double vertical) => figure.Segments.Add(new ArcSegment { Point = new(horizontal, vertical), Size = new(radius, radius), SweepDirection = SweepDirection.Clockwise });
                Line(mark.X + mark.Width - radius, mark.Y); Arc(mark.X + mark.Width, mark.Y + radius);
                Line(mark.X + mark.Width, mark.Y + mark.Height - radius); Arc(mark.X + mark.Width - radius, mark.Y + mark.Height);
                Line(mark.X + radius, mark.Y + mark.Height); Arc(mark.X, mark.Y + mark.Height - radius);
                Line(mark.X, mark.Y + radius); Arc(mark.X + radius, mark.Y);
            }
            else
            {
                figure.Segments.Add(new LineSegment { Point = new(mark.X + mark.Width, mark.Y) });
                figure.Segments.Add(new LineSegment { Point = new(mark.X + mark.Width, mark.Y + mark.Height) });
                figure.Segments.Add(new LineSegment { Point = new(mark.X, mark.Y + mark.Height) });
            }
            geometry.Figures.Add(figure);
        }
        return geometry;
    }
#if DEBUG
    internal static Canvas CutPattern(double width, bool pause, SolidColorBrush stroke)
    {
        var hatch = new Canvas { Width = width, Height = TrackHeight, Clip = new RectangleGeometry { Rect = new(0, 0, width, TrackHeight) } };
        var area = new TimelineMark(0, 0, width, TrackHeight);
        hatch.Children.Add(new Microsoft.UI.Xaml.Shapes.Path { Data = Geometry([area], false), Fill = stroke, Opacity = TimelineLayout.CutOpacity(pause) });
        hatch.Children.Add(new Microsoft.UI.Xaml.Shapes.Path { Data = Geometry(TimelineScene.HatchMarks(area, TimelineLayout.HatchPeriod(pause)), true), Stroke = stroke, StrokeThickness = 2 });
        return hatch;
    }
#endif
}
