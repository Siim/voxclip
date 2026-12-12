using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;

namespace VoxClip.App.Controls;

public sealed partial class TimelineView
{
    private static readonly string[] JoinNames = ["Cut", "Dissolve", "Dip to black", "Dip to white", "Push", "Whip"];
    private static readonly JoinTransition[] JoinKinds = [JoinTransition.Cut, JoinTransition.Dissolve, JoinTransition.DipBlack,
        JoinTransition.DipWhite, JoinTransition.Push, JoinTransition.Whip];
    private readonly Canvas joinMarkers = new();
    private readonly Dictionary<int, Button> joinButtons = [];
    /// <summary>The join controls in view this draw, and those shown in the last one, so a redraw touches only those (L7).</summary>
    private readonly HashSet<int> visibleJoins = [];
    private readonly TimelineShownKeys<int> shownJoins = new();
    private readonly StackPanel joinRow = new() { Orientation = Orientation.Horizontal, Spacing = 8, Visibility = Visibility.Collapsed, Padding = new(8, 4, 8, 4) };
    private readonly ComboBox joinKind = new() { Header = "Join", ItemsSource = JoinNames };
    private readonly NumberBox joinDuration = new() { Header = "Duration (s)", Minimum = .2, Maximum = 1, SmallChange = .1, Width = 108 };
    private readonly NumberBox joinOffset = new() { Header = "Audio offset (s)", Minimum = -1, Maximum = 1, SmallChange = .1, Width = 112 };
    private string? joinClipId;
    private string? joinPartId;
    private bool updatingJoin;

    private void InitializeStoryJoinControls(Grid layout)
    {
        track.Children.Add(joinMarkers);
        Grid.SetRow(joinRow, layout.RowDefinitions.Count);
        layout.RowDefinitions.Add(new() { Height = GridLength.Auto });
        layout.Children.Add(joinRow);
        joinRow.Children.Add(joinKind); joinRow.Children.Add(joinDuration); joinRow.Children.Add(joinOffset);
        var done = new Button { Content = "Done", VerticalAlignment = VerticalAlignment.Bottom };
        done.Click += (_, _) => { joinPartId = null; RefreshStoryJoinRow(); };
        joinRow.Children.Add(done);
        AutomationProperties.SetAutomationId(joinRow, "TimelineStoryJoinRow");
        ToolTipService.SetToolTip(joinOffset, "Negative starts the next part's audio early. Positive keeps the previous part's audio longer.");
        joinKind.SelectionChanged += (_, _) =>
        {
            if (joinKind.SelectedIndex < 0) return;
            var kind = JoinKinds[joinKind.SelectedIndex];
            EditStoryJoin(part => part with { Transition = kind == JoinTransition.Cut ? null : kind,
                TransitionSeconds = kind == JoinTransition.Cut ? null : part.TransitionSeconds });
        };
        joinDuration.ValueChanged += (_, _) =>
        {
            if (double.IsFinite(joinDuration.Value)) EditStoryJoin(part => part with { TransitionSeconds = joinDuration.Value == .4 ? null : Math.Clamp(joinDuration.Value, .2, 1) });
        };
        joinOffset.ValueChanged += (_, _) =>
        {
            if (double.IsFinite(joinOffset.Value)) EditStoryJoin(part => part with { AudioOffsetSeconds = joinOffset.Value == 0 ? null : Math.Clamp(joinOffset.Value, -1, 1) });
        };
    }

    private Button StoryJoinButton(int partNumber)
    {
        if (joinButtons.TryGetValue(partNumber, out var existing)) return existing;
        var button = new Button { MinWidth = TimelineGraphics.MinimumHitTarget, MinHeight = TimelineGraphics.MinimumHitTarget, Padding = new Thickness(6, 0, 6, 0) };
        button.Click += (_, _) =>
        {
            if (model?.ActiveClip is not { Parts: { } parts } clip || partNumber < 2 || partNumber > parts.Count) return;
            var partId = parts[partNumber - 1].Id;
            joinPartId = joinClipId == clip.Id && joinPartId == partId ? null : partId;
            joinClipId = clip.Id;
            RefreshStoryJoinRow();
        };
        joinButtons.Add(partNumber, button);
        joinMarkers.Children.Add(button);
        return button;
    }

    private ClipPart? CurrentStoryJoin => model?.ActiveClip is { Parts: { } parts } clip && clip.Id == joinClipId
        ? parts.Skip(1).FirstOrDefault(part => part.Id == joinPartId) : null;

    private void EditStoryJoin(Func<ClipPart, ClipPart> change)
    {
        if (!updatingJoin && CurrentStoryJoin is { } part) model?.UpdateStoryJoin(change(part));
    }

    private void RefreshStoryJoinRow()
    {
        if (CurrentStoryJoin is not { } part)
        {
            joinRow.Visibility = Visibility.Collapsed;
            return;
        }
        updatingJoin = true;
        try
        {
            joinRow.Visibility = Visibility.Visible;
            joinKind.SelectedIndex = Array.IndexOf(JoinKinds, part.Transition ?? JoinTransition.Cut);
            joinDuration.Value = part.TransitionSeconds ?? .4;
            joinOffset.Value = part.AudioOffsetSeconds ?? 0;
            var editable = model?.CanEditParts == true;
            joinKind.IsEnabled = joinOffset.IsEnabled = editable;
            joinDuration.IsEnabled = editable && part.Transition is not (null or JoinTransition.Cut);
            ToolTipService.SetToolTip(joinDuration, !editable ? "The timeline is not ready to edit." : "Choose a transition to set its duration.");
        }
        finally { updatingJoin = false; }
    }
}
