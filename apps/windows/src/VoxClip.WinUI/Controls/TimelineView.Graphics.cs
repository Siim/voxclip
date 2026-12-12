using System.Globalization;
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
/// cuts named for Narrator, and a selected range's brackets. Geometry comes from <see cref="TimelineMarksLayout"/>. The
/// shapes are kept and only their data changes, and only when what they show changes (G16).</summary>
public sealed partial class TimelineView
{
    private readonly CheckBox allTracks = new()
    {
        Content = "All tracks", MinWidth = 0, Width = TimelineLayout.HeaderWidth - 12, Height = 32, MinHeight = 32, FontSize = 12
    };
    private readonly Canvas graphicsLane = new() { IsHitTestVisible = false };
    private readonly Canvas seamNames = new() { IsHitTestVisible = false };
    private readonly Microsoft.UI.Xaml.Shapes.Rectangle rangeWash = new() { IsHitTestVisible = false };
    private readonly Microsoft.UI.Xaml.Shapes.Path rangeBracketHalo = new() { IsHitTestVisible = false, StrokeThickness = 3.5 };
    private readonly Microsoft.UI.Xaml.Shapes.Path rangeBrackets = new() { IsHitTestVisible = false, StrokeThickness = 1.5 };
    private readonly Microsoft.UI.Xaml.Shapes.Path hatchFill = new();
    private readonly Microsoft.UI.Xaml.Shapes.Path hatchHalo = new() { StrokeThickness = 2.4 };
    private readonly Microsoft.UI.Xaml.Shapes.Path hatchStripes = new() { StrokeThickness = 1.4 };
    private readonly Microsoft.UI.Xaml.Shapes.Path inkHalo = new() { StrokeThickness = 3.5 };
    private readonly Microsoft.UI.Xaml.Shapes.Path ink = new() { StrokeThickness = 1.5 };
    private readonly TextBlock joinHeaderId = new() { Text = "JN", FontSize = 10 };
    private readonly TextBlock joinHeaderName = new() { Text = "Joins", FontSize = 11 };
    private readonly TextBlock joinSizer = new() { FontSize = 12 };
    private readonly Dictionary<string, double> joinTextWidths = [];
    private readonly Dictionary<string, bool> allTracksByProject = [];
    /// <summary>Each drawn closed cut's Narrator target by the cut it names (G17), so focus survives a redraw.</summary>
    private readonly TimelineKeyedTargets<double, TextBlock> seamTargets = new();
    /// <summary>The story's joins and their ink, kept while the story, axis and parts stay the same (K4).</summary>
    private readonly TimelineJoinCache joinCache = new();
    private IReadOnlyList<TimelineJoinPlace> joinPlaces = [];
    private int joinLines = 1;
    private object? hatchKey;

    /// <summary>The story's joins on this axis.</summary>
    private TimelineJoinIndex StoryJoins => joinCache.Index;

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
        foreach (var shape in new[] { hatchFill, hatchHalo, hatchStripes, inkHalo, ink }) graphicsLane.Children.Add(shape);
        laneDrawing.Children.Add(graphicsLane);
        canvas.Children.Add(rangeWash);
        canvas.Children.Add(rangeBracketHalo);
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
    /// selected item or a proposal open, and an empty Words row too (G19).</summary>
    private IReadOnlySet<TimelineLane> CollapsedLanes()
    {
        var keep = new HashSet<TimelineLane>();
        foreach (var ghost in proposalGhosts) keep.Add(ghost.Lane);
        foreach (var item in itemLayout?.Items ?? [])
        {
            if (selectedItems.Contains(item.Id)) keep.Add(item.Lane);
            if (item.Lane == TimelineLane.CC) keep.Add(TimelineLane.CC);
        }
        var wordsEmpty = captionCues.Count == 0 || model?.CaptionStyleId == "off";
        return TimelineMarksLayout.Collapsed(AllTracks, keep, wordsEmpty);
    }

    /// <summary>The join row while the story has a join on this axis, with a line for each row of controls (G3, G11).</summary>
    private double JoinRowHeight => StoryJoins.Joins.Count > 0 ? TimelineMarksLayout.JoinRowHeightFor(joinLines) : 0;

    /// <summary>The story's joins on the axis, from the parts the edit keeps (G11), and their controls in
    /// <paramref name="window"/> (G3, G9, G16). Runs before the lanes are measured, since the row's lines set its height.</summary>
    private void PlanStoryJoins(TimelineWindow window, double width)
    {
        if (story is null || model?.ActiveClip?.Parts is not { Count: > 1 } parts)
        {
            joinCache.Clear(); joinPlaces = []; joinLines = 1;
            return;
        }
        var active = story;
        var joins = joinCache.Joins(active, Edited, parts, () =>
        {
            var kept = new HashSet<int>();
            foreach (var band in active.Bands(true)) kept.Add(band.Part.Number);
            var bands = new List<(int, double)>();
            foreach (var band in active.Bands(Edited)) bands.Add((band.Part.Number, band.Range.Start));
            return TimelineMarksLayout.Joins(parts, bands, kept);
        });
        var speech = TimelineMarksLayout.Speech(CultureInfo.CurrentCulture);
        (joinPlaces, joinLines) = TimelineMarksLayout.PlanJoins(joins, window, width, speech, MeasureJoinText);
    }

    /// <summary>A join label's width at the button's font, measured once per text and never from a collapsed button (G8).</summary>
    private double MeasureJoinText(string text)
    {
        if (joinTextWidths.TryGetValue(text, out var known)) return known;
        joinSizer.Text = text;
        joinSizer.Measure(new(double.PositiveInfinity, double.PositiveInfinity));
        var width = joinSizer.DesiredSize.Width;
        if (joinTextWidths.Count > 256) joinTextWidths.Clear();
        joinTextWidths[text] = width;
        return width;
    }

    private void DrawGraphics(double width, TimelineMediaTile tile)
    {
        allTracks.IsChecked = AllTracks;
        joinHeaderId.Visibility = joinHeaderName.Visibility = metrics.JoinHeight > 0 ? Visibility.Visible : Visibility.Collapsed;
        Canvas.SetTop(joinHeaderId, metrics.JoinTop + 9);
        Canvas.SetTop(joinHeaderName, metrics.JoinTop + 8);
        joinHeaderId.Foreground = Brush("VcTextSecondaryBrush");
        joinHeaderName.Foreground = Brush("VcTextTertiaryBrush");
        var marks = TimelineMarksLayout.Build(StoryJoins, rendered, width, Edited ? [] : tile.Gaps);
        var theme = ThemeKey;
        var hatches = (tile, metrics.VideoTop, metrics.VideoHeight, metrics.AudioTop, metrics.AudioHeight, theme);
        if (!Equals(hatchKey, hatches))
        {
            hatchKey = hatches;
            DrawHatches(marks.Hatches);
        }
        // The same view of the same joins keeps its ink (K4).
        if (joinCache.NeedsInk((rendered, width, metrics.VideoTop, metrics.AudioTop, metrics.AudioHeight, StoryJoins, theme)))
        {
            var lines = new List<(double X, double Y)[]>();
            foreach (var ramp in marks.Ramps) lines.AddRange(TimelineMarksLayout.RampLines(ramp.Lower, ramp.Upper, ramp.Transition, metrics.VideoTop, metrics.VideoHeight));
            foreach (var step in marks.Steps) lines.AddRange(TimelineMarksLayout.StepLines(step.Picture, step.Voice, metrics.AudioTop, metrics.AudioHeight));
            var segments = Segments(lines);
            // Ink over a 3.5 epx halo in the window colour, so a step or ramp reads over frames and the waveform (G14).
            inkHalo.Data = Geometry(segments, true); inkHalo.Stroke = Brush("VcBgWindowBrush");
            ink.Data = Geometry(segments, true); ink.Stroke = Brush("VcAccentTextBrush");
        }
        DrawSeamTargets(width, tile);
    }

    /// <summary>The removed spans on V1 and A1: a 16% coral fill under coral 45° stripes on a window-coloured halo, so the
    /// hatch never reads by colour alone and stays 3:1 over a ghosted waveform (G14).</summary>
    private void DrawHatches(IReadOnlyList<(double Lower, double Upper)> hatches)
    {
        var fills = new List<TimelineMark>();
        var stripes = new List<TimelineMark>();
        foreach (var (lower, upper) in hatches)
            foreach (var (top, height) in new[] { (metrics.VideoTop, metrics.VideoHeight), (metrics.AudioTop, metrics.AudioHeight) })
            {
                fills.Add(new(lower, top, upper - lower, height));
                foreach (var stripe in TimelineMarksLayout.HatchStripes(lower, upper, top, height))
                    stripes.Add(new(stripe.X1, stripe.Y1, stripe.X2 - stripe.X1, stripe.Y2 - stripe.Y1));
            }
        var coral = Brush("VcCutStrokeBrush");
        hatchFill.Data = Geometry(fills, false); hatchFill.Fill = coral; hatchFill.Opacity = TimelineLayout.CutOpacity(false);
        hatchHalo.Data = Geometry(stripes, true); hatchHalo.Stroke = Brush("VcBgWindowBrush");
        hatchStripes.Data = Geometry(stripes, true); hatchStripes.Stroke = coral;
    }

    /// <summary>Each drawn closed cut as a Narrator target that says what it removed (G17, G18): kept by the cut it names, moved
    /// on a redraw, and removed when the cut leaves the view. A TextBlock, so Narrator gets a text peer.</summary>
    private void DrawSeamTargets(double width, TimelineMediaTile tile)
    {
        var seams = Edited ? TimelineMarksLayout.Seams(tile.Pieces, rendered, width, TimelineMarksLayout.Speech(CultureInfo.CurrentCulture)) : [];
        var top = metrics.VideoTop;
        var height = metrics.AudioTop + metrics.AudioHeight - top;
        seamTargets.Update(seams.Select(seam => seam.Key).ToHashSet(), _ =>
        {
            var target = new TextBlock { Text = "" };
            AutomationProperties.SetAccessibilityView(target, AccessibilityView.Content);
            seamNames.Children.Add(target);
            return target;
        }, target => seamNames.Children.Remove(target));
        foreach (var (key, x, label) in seams)
        {
            var target = seamTargets.Targets[key];
            var span = TimelineGraphics.HitSpan(x, 0);
            target.Width = span.End - span.Start;
            target.Height = Math.Max(0, height);
            AutomationProperties.SetName(target, label);
            Canvas.SetLeft(target, span.Start);
            Canvas.SetTop(target, top);
        }
    }

    private static List<TimelineMark> Segments(IReadOnlyList<(double X, double Y)[]> lines)
    {
        var segments = new List<TimelineMark>();
        foreach (var line in lines)
            for (var index = 1; index < line.Length; index++)
                segments.Add(new(line[index - 1].X, line[index - 1].Y, line[index].X - line[index - 1].X, line[index].Y - line[index - 1].Y));
        return segments;
    }

    /// <summary>The selected range over the tracks at its true lane x (G4): a light wash clipped to the lane, and a bracket
    /// only at an end in view, over a window-coloured halo (G14); or nothing.</summary>
    private void DrawRangeBrackets(double? left, double? right, double width)
    {
        if (left is not { } lower || right is not { } upper || upper - lower < 1 || upper < 0 || lower > width)
        {
            rangeWash.Visibility = rangeBrackets.Visibility = rangeBracketHalo.Visibility = Visibility.Collapsed;
            return;
        }
        var top = TimelineLayout.OverviewHeight + TimelineLayout.RulerHeight;
        var bottom = metrics.MusicTop + metrics.MusicHeight;
        // The bracket strokes sit 0.75 epx inside the range's true ends; which ends show is read from the true ends (K10).
        var range = TimelineMarksLayout.Range(lower, upper, width, top, bottom, .75);
        rangeWash.Visibility = rangeBrackets.Visibility = rangeBracketHalo.Visibility = Visibility.Visible;
        rangeWash.Fill = Brush("VcTintWashBrush");
        var washLeft = Math.Clamp(lower, 0, width);
        rangeWash.Width = Math.Max(0, Math.Clamp(upper, 0, width) - washLeft);
        rangeWash.Height = Math.Max(0, bottom - top);
        Canvas.SetLeft(rangeWash, washLeft);
        Canvas.SetTop(rangeWash, top);
        rangeBracketHalo.Stroke = Brush("VcBgWindowBrush");
        rangeBracketHalo.Data = Geometry(Segments(range.Brackets), true);
        rangeBrackets.Stroke = Brush("VcAccentTextBrush");
        rangeBrackets.Data = Geometry(Segments(range.Brackets), true);
    }

    /// <summary>The theme the brushes come from, so a theme or contrast change rebuilds what holds a resolved brush (G15).</summary>
    private string ThemeKey => Ui.HighContrast ? "HighContrast:" + Ui.HighContrastScheme : ActualTheme.ToString();

    /// <summary>A join control's content: its silhouette and "J · 0.4 s → Part 2" (issue #136), rebuilt when its text or the
    /// theme changes, since the glyph holds a resolved brush (G15).</summary>
    private void SetJoinContent(Button button, TimelineJoinGraphic join, string text)
    {
        var key = TimelineMarksLayout.JoinContentKey(text, ThemeKey);
        if (button.Tag is string shown && shown == key) return;
        button.Tag = key;
        IReadOnlyList<(double X, double Y)[]> lines = join.Transition != JoinTransition.Cut
            ? TimelineMarksLayout.RampLines(1, 17, join.Transition, -1, 14)
            : join.AudioOffset != 0 ? TimelineMarksLayout.StepLines(9, join.AudioOffset < 0 ? 4 : 14, 0, 12)
            : [[(9d, 0d), (9d, 12d)]];
        var glyph = new Microsoft.UI.Xaml.Shapes.Path
        {
            Data = Geometry(Segments(lines), true), Stroke = Brush("VcTextPrimaryBrush"), StrokeThickness = 1.5,
            Width = 18, Height = 12, VerticalAlignment = VerticalAlignment.Center
        };
        // A control bounded by a narrow lane ends its text with an ellipsis rather than running over (K9).
        var label = new TextBlock { Text = text, FontSize = 12, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };
        var content = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        content.Children.Add(glyph);
        content.Children.Add(label);
        button.Content = content;
    }
}
