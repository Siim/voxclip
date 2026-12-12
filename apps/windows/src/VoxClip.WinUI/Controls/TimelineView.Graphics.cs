using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;

namespace VoxClip.App.Controls;

/// <summary>The timeline's graphics (issue #136, doc/design.md §5.2): Words, Parts and Voice by default with an inline
/// All tracks checkbox, the join row, a J or L join's stepped voice edge, a transition's ramps, the Source hatch, closed
/// cuts named for Narrator, and a selected range's brackets. Geometry comes from <see cref="TimelineMarksLayout"/>.</summary>
public sealed partial class TimelineView
{
    private readonly CheckBox allTracks = new()
    {
        Content = "All tracks", MinWidth = 0, Width = TimelineLayout.HeaderWidth - 12, Height = 32, MinHeight = 32, FontSize = 12
    };
    private readonly Canvas graphicsLane = new() { IsHitTestVisible = false };
    private readonly Canvas seamNames = new() { IsHitTestVisible = false };
    private readonly Microsoft.UI.Xaml.Shapes.Rectangle rangeWash = new() { IsHitTestVisible = false };
    private readonly Microsoft.UI.Xaml.Shapes.Path rangeBrackets = new() { IsHitTestVisible = false, StrokeThickness = 1.5 };
    private readonly TextBlock joinHeaderId = new() { Text = "JN", FontSize = 10 };
    private readonly TextBlock joinHeaderName = new() { Text = "Joins", FontSize = 11 };
    private readonly Dictionary<string, bool> allTracksByProject = [];

    private void InitializeTimelineGraphics()
    {
        Canvas.SetLeft(allTracks, 8);
        Canvas.SetTop(allTracks, TimelineLayout.OverviewHeight + TimelineLayout.RulerHeight - 32);
        AutomationProperties.SetName(allTracks, "All tracks");
        AutomationProperties.SetAutomationId(allTracks, "Timeline.AllTracks");
        ToolTipService.SetToolTip(allTracks, "Show every track. Off, the timeline shows Words, Parts and Voice.");
        allTracks.Click += (_, _) => SetAllTracks(allTracks.IsChecked == true);
        headers.Children.Add(allTracks);
        joinHeaderId.FontFamily = time.FontFamily;
        headers.Children.Add(joinHeaderId);
        headers.Children.Add(joinHeaderName);
        Canvas.SetLeft(joinHeaderId, 8);
        Canvas.SetLeft(joinHeaderName, 34);
        laneDrawing.Children.Add(graphicsLane);
        canvas.Children.Add(rangeWash);
        canvas.Children.Add(rangeBrackets);
        canvas.Children.Add(seamNames);
    }

    /// <summary>All tracks for the open project: local settings, never the project file.</summary>
    private bool AllTracks
    {
        get
        {
            if (model is null) return true;
            var id = model.Project.Id;
            if (allTracksByProject.TryGetValue(id, out var value)) return value;
            return App.Services.Get(TimelineMarksLayout.AllTracksSetting(id), false);
        }
    }

    private void SetAllTracks(bool value)
    {
        if (model is null) return;
        var id = model.Project.Id;
        allTracksByProject[id] = value;
        _ = App.Services.SetAsync(TimelineMarksLayout.AllTracksSetting(id), value);
        Draw();
    }

    /// <summary>Lanes drawn as slivers: all but Words, Parts and Voice until All tracks, keeping any lane that holds a
    /// selected item or a proposal open.</summary>
    private IReadOnlySet<TimelineLane> CollapsedLanes()
    {
        var keep = new HashSet<TimelineLane>();
        foreach (var ghost in proposalGhosts) keep.Add(ghost.Lane);
        foreach (var item in itemLayout?.Items ?? [])
            if (selectedItems.Contains(item.Id)) keep.Add(item.Lane);
        return TimelineGraphics.CollapsedLanes(AllTracks, keep);
    }

    private bool HasStoryJoins => story is not null && model?.ActiveClip?.Parts is { Count: > 1 };

    private double JoinRowHeight => HasStoryJoins ? TimelineMarksLayout.JoinRowHeight : 0;

    /// <summary>The join into part <paramref name="partNumber"/>, if the open clip has it.</summary>
    private TimelineJoinGraphic? StoryJoin(int partNumber, double position) =>
        TimelineMarksLayout.Join(model?.ActiveClip?.Parts, partNumber, position);

    private void DrawGraphics(double width, TimelineMediaTile tile)
    {
        graphicsLane.Children.Clear();
        seamNames.Children.Clear();
        allTracks.IsChecked = AllTracks;
        joinHeaderId.Visibility = joinHeaderName.Visibility = metrics.JoinHeight > 0 ? Visibility.Visible : Visibility.Collapsed;
        Canvas.SetTop(joinHeaderId, metrics.JoinTop + 9);
        Canvas.SetTop(joinHeaderName, metrics.JoinTop + 8);
        joinHeaderId.Foreground = Brush("VcTextSecondaryBrush");
        joinHeaderName.Foreground = Brush("VcTextTertiaryBrush");
        var joins = new List<TimelineJoinGraphic>();
        if (story is not null)
            foreach (var seam in story.Seams(Edited))
                if (StoryJoin(seam.PartNumber, seam.Position) is { } join) joins.Add(join);
        var marks = TimelineMarksLayout.Build(joins, rendered, width, Edited ? [] : tile.Gaps);
        foreach (var hatch in marks.Hatches)
        {
            DrawHatch(hatch.Lower, hatch.Upper, metrics.VideoTop, metrics.VideoHeight);
            DrawHatch(hatch.Lower, hatch.Upper, metrics.AudioTop, metrics.AudioHeight);
        }
        foreach (var ramp in marks.Ramps)
            DrawInk(TimelineMarksLayout.RampLines(ramp.Lower, ramp.Upper, ramp.Transition, metrics.VideoTop, metrics.VideoHeight));
        foreach (var step in marks.Steps)
            DrawInk(TimelineMarksLayout.StepLines(step.Picture, step.Voice, metrics.AudioTop, metrics.AudioHeight));
        if (!Edited) return;
        var top = metrics.VideoTop;
        var height = metrics.AudioTop + metrics.AudioHeight - top;
        foreach (var (x, label) in TimelineMarksLayout.Seams(tile.Pieces, rendered, width))
        {
            var span = TimelineGraphics.HitSpan(x, 0);
            var target = new Border { Width = span.End - span.Start, Height = height, Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent) };
            AutomationProperties.SetName(target, label);
            AutomationProperties.SetAccessibilityView(target, AccessibilityView.Content);
            Canvas.SetLeft(target, span.Start);
            Canvas.SetTop(target, top);
            seamNames.Children.Add(target);
        }
    }

    /// <summary>A removed span: a 16% coral fill under coral 45° stripes, so it never reads by colour alone.</summary>
    private void DrawHatch(double lower, double upper, double top, double height)
    {
        var coral = Brush("VcCutStrokeBrush");
        var fill = new Microsoft.UI.Xaml.Shapes.Rectangle { Width = upper - lower, Height = height, Fill = coral, Opacity = TimelineLayout.CutOpacity(false) };
        Canvas.SetLeft(fill, lower);
        Canvas.SetTop(fill, top);
        graphicsLane.Children.Add(fill);
        var stripes = new List<TimelineMark>();
        foreach (var stripe in TimelineMarksLayout.HatchStripes(lower, upper, top, height))
            stripes.Add(new(stripe.X1, stripe.Y1, stripe.X2 - stripe.X1, stripe.Y2 - stripe.Y1));
        graphicsLane.Children.Add(new Microsoft.UI.Xaml.Shapes.Path { Data = Geometry(stripes, true), Stroke = coral, StrokeThickness = 1.4 });
    }

    /// <summary>Ink lines with a halo in the window colour, so a step or ramp reads over frames and the waveform.</summary>
    private void DrawInk(IReadOnlyList<(double X, double Y)[]> lines)
    {
        var segments = Segments(lines);
        graphicsLane.Children.Add(new Microsoft.UI.Xaml.Shapes.Path { Data = Geometry(segments, true), Stroke = Brush("VcBgWindowBrush"), StrokeThickness = 3.5 });
        graphicsLane.Children.Add(new Microsoft.UI.Xaml.Shapes.Path { Data = Geometry(segments, true), Stroke = Brush("VcAccentTextBrush"), StrokeThickness = 1.5 });
    }

    private static List<TimelineMark> Segments(IReadOnlyList<(double X, double Y)[]> lines)
    {
        var segments = new List<TimelineMark>();
        foreach (var line in lines)
            for (var index = 1; index < line.Length; index++)
                segments.Add(new(line[index - 1].X, line[index - 1].Y, line[index].X - line[index - 1].X, line[index].Y - line[index - 1].Y));
        return segments;
    }

    /// <summary>The selected range over the tracks: a light wash and bracket ends, or nothing.</summary>
    private void DrawRangeBrackets(double? left, double? right)
    {
        if (left is not { } lower || right is not { } upper || upper - lower < 1)
        {
            rangeWash.Visibility = rangeBrackets.Visibility = Visibility.Collapsed;
            return;
        }
        var top = TimelineLayout.OverviewHeight + TimelineLayout.RulerHeight;
        var bottom = metrics.MusicTop + metrics.MusicHeight;
        rangeWash.Visibility = rangeBrackets.Visibility = Visibility.Visible;
        rangeWash.Fill = Brush("VcTintWashBrush");
        rangeWash.Width = upper - lower;
        rangeWash.Height = Math.Max(0, bottom - top);
        Canvas.SetLeft(rangeWash, lower);
        Canvas.SetTop(rangeWash, top);
        rangeBrackets.Stroke = Brush("VcAccentTextBrush");
        rangeBrackets.Data = Geometry(Segments(TimelineMarksLayout.Brackets(lower + .75, upper - .75, top + .75, bottom - .75)), true);
    }

    /// <summary>A join control's content: its silhouette and "J · 0.4 s" (issue #136).</summary>
    private void SetJoinContent(Button button, TimelineJoinGraphic join)
    {
        if (button.Tag is string shown && shown == join.Label) return;
        button.Tag = join.Label;
        IReadOnlyList<(double X, double Y)[]> lines = join.Transition != JoinTransition.Cut
            ? TimelineMarksLayout.RampLines(1, 17, join.Transition, -1, 14)
            : join.AudioOffset != 0 ? TimelineMarksLayout.StepLines(9, join.AudioOffset < 0 ? 4 : 14, 0, 12)
            : [[(9d, 0d), (9d, 12d)]];
        var glyph = new Microsoft.UI.Xaml.Shapes.Path
        {
            Data = Geometry(Segments(lines), true), Stroke = Brush("VcTextPrimaryBrush"), StrokeThickness = 1.5,
            Width = 18, Height = 12, VerticalAlignment = VerticalAlignment.Center
        };
        var text = new TextBlock { Text = join.Label, FontSize = 12, VerticalAlignment = VerticalAlignment.Center };
        var content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        content.Children.Add(glyph);
        content.Children.Add(text);
        button.Content = content;
    }
}
