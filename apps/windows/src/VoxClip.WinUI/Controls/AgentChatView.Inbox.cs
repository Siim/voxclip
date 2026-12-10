using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.LLM;
using Windows.System;

namespace VoxClip.App.Controls;

public sealed partial class AgentChatView
{
    private bool reviewDoneOpen;
    private int? announcedNeedsYou;
    private AgentChatViewModel.ReviewUndo? reviewUndoConfirmation;
    private AgentReviewLevel? selectedReviewLevel;
    private readonly Dictionary<string, Button> inboxButtons = new(StringComparer.Ordinal);

    private void InboxTabClicked(object sender, RoutedEventArgs args)
    {
        model.ShowChanges = ReferenceEquals(sender, ChangesTab);
        RefreshReviewInbox();
    }

    private void ReviewLevelClicked(object sender, RoutedEventArgs args)
    {
        var level = ReferenceEquals(sender, ReviewLess) ? AgentReviewLevel.Less :
            ReferenceEquals(sender, ReviewMore) ? AgentReviewLevel.More : AgentReviewLevel.Balanced;
        selectedReviewLevel = level;
        model.WriteReviewLevel?.Invoke(level);
        RefreshReviewInbox();
    }

    private void RefreshReviewInbox()
    {
        var level = model.ReadReviewLevel();
        if (selectedReviewLevel == level) selectedReviewLevel = null;
        level = selectedReviewLevel ?? level;
        ReviewLess.IsChecked = level == AgentReviewLevel.Less;
        ReviewBalanced.IsChecked = level == AgentReviewLevel.Balanced;
        ReviewMore.IsChecked = level == AgentReviewLevel.More;
        ReviewClipName.Text = model.ReviewClipTitle ?? string.Empty;
        ReviewClipName.Visibility = ReviewClipName.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        ChatTab.IsChecked = !model.ShowChanges;
        ChangesTab.IsChecked = model.ShowChanges;
        var count = model.NeedsYouCount;
        ChangesTab.Content = $"Changes {count}";
        AutomationProperties.SetName(ChangesTab, $"Changes, {count} need you");
        if (announcedNeedsYou is { } previous && previous != count) Ui.Announce(ChangesTab, $"Changes: {count} need you.", "chat.needsYou");
        announcedNeedsYou = count;
        ReviewScroll.Visibility = model.ShowChanges ? Visibility.Visible : Visibility.Collapsed;
        ThreadScroll.Visibility = model.ShowChanges ? Visibility.Collapsed : Visibility.Visible;
        if (!model.ShowChanges) return;

        var rows = model.ReviewRows;
        var waiting = rows.Where(row => row.State == AgentReviewState.NeedsYou).ToArray();
        var safe = rows.Where(row => row.IsSafe).ToArray();
        var done = rows.Where(row => row.State != AgentReviewState.NeedsYou && !row.IsSafe).ToArray();
        var focused = XamlRoot is { } root ? FocusManager.GetFocusedElement(root) : null;
        var focusedId = inboxButtons.FirstOrDefault(pair => ReferenceEquals(pair.Value, focused)).Key;
        inboxButtons.Clear();
        ReviewPanel.Children.Clear();
        ReviewPanel.Children.Add(ReviewHeading("Needs you", count));
        if (count == 0) ReviewPanel.Children.Add(Line("Nothing waits on you."));
        foreach (var row in waiting) ReviewPanel.Children.Add(RenderReviewRow(row));
        if (model.Question is { } question) RenderReviewQuestion(ReviewPanel, question, true);
        ReviewPanel.Children.Add(new Border { Height = 1, Background = Ui.ThemeBrush(this, "VcTextSecondaryBrush"), Opacity = 0.25 });
        var safeHeader = new Grid();
        safeHeader.Children.Add(ReviewHeading("Safe · Applied", safe.Length));
        var keepReason = model.EditReason ?? (safe.Length == 0 ? "No safe changes to keep." : null);
        var keep = ActionButton($"Keep all {safe.Length}", keepReason, model.KeepSafeReviewRows);
        keep.HorizontalAlignment = HorizontalAlignment.Right;
        safeHeader.Children.Add(keep);
        ReviewPanel.Children.Add(safeHeader);
        if (keepReason is not null) ReviewPanel.Children.Add(DetailLine(keepReason));
        foreach (var row in safe) ReviewPanel.Children.Add(RenderReviewRow(row));
        if (model.Session?.Status is AgentChatSession.SessionStatus.Running running)
        {
            ReviewPanel.Children.Add(ReviewHeading("Working", 1));
            var work = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            work.Children.Add(Line("All"));
            work.Children.Add(WorkingReviewLabel(running.Progress));
            work.Children.Add(new ProgressRing { Width = 14, Height = 14, IsActive = true });
            ReviewPanel.Children.Add(work);
        }
        var donePanel = new StackPanel { Spacing = 4 };
        foreach (var row in done) donePanel.Children.Add(RenderReviewRow(row));
        var expander = new Expander { Header = ReviewHeading("Done", done.Length), IsExpanded = reviewDoneOpen, Content = donePanel };
        expander.Expanding += (_, _) => reviewDoneOpen = true;
        expander.Collapsed += (_, _) => reviewDoneOpen = false;
        ReviewPanel.Children.Add(expander);
        if (focusedId is not null && inboxButtons.TryGetValue(focusedId, out var focus)) focus.Focus(FocusState.Programmatic);
    }

    private static TextBlock WorkingReviewLabel(string text)
    {
        var label = Line(text);
        Storyboard? shimmer = null;
        label.Loaded += (_, _) =>
        {
            if (!Ui.AnimationsEnabled || label.Foreground is not SolidColorBrush foreground) return;
            var dim = foreground.Color;
            dim.A = (byte)(dim.A * .72);
            var offset = new TranslateTransform { X = -1 };
            var gradient = new LinearGradientBrush { StartPoint = new(0, .5), EndPoint = new(1, .5), RelativeTransform = offset };
            gradient.GradientStops.Add(new GradientStop { Offset = .25, Color = dim });
            gradient.GradientStops.Add(new GradientStop { Offset = .5, Color = foreground.Color });
            gradient.GradientStops.Add(new GradientStop { Offset = .75, Color = dim });
            label.Foreground = gradient;
            var move = new DoubleAnimation { From = -1, To = 1, Duration = new Duration(TimeSpan.FromSeconds(1.7)),
                EnableDependentAnimation = true, RepeatBehavior = RepeatBehavior.Forever };
            Storyboard.SetTarget(move, offset);
            Storyboard.SetTargetProperty(move, "X");
            shimmer = new Storyboard();
            shimmer.Children.Add(move);
            shimmer.Begin();
        };
        label.Unloaded += (_, _) =>
        {
            shimmer?.Stop();
            shimmer = null;
            label.ClearValue(TextBlock.ForegroundProperty);
        };
        return label;
    }

    private static TextBlock ReviewHeading(string title, int count) => Line($"{title.ToUpperInvariant()} {count}", strong: true);

    private FrameworkElement RenderReviewRow(AgentChatViewModel.ReviewRow row)
    {
        var id = $"{row.Entry.Turn.Id}/{row.Change.Id}";
        var selected = model.IsOpenReviewRow(row);
        var (time, marker) = model.ReviewRowDetails(row);
        var content = new StackPanel { Spacing = 3 };
        var main = new Grid { ColumnSpacing = 8 };
        main.ColumnDefinitions.Add(new ColumnDefinition { Width = new(40) });
        main.ColumnDefinitions.Add(new ColumnDefinition { Width = new(1, GridUnitType.Star) });
        main.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var clock = Line(time);
        if (row.State == AgentReviewState.NeedsYou) clock.Foreground = Ui.ThemeBrush(this, "VcStatusWarningBrush");
        var title = Line(row.Change.Label);
        title.TextWrapping = TextWrapping.NoWrap;
        title.TextTrimming = TextTrimming.CharacterEllipsis;
        var badge = Line(marker);
        badge.Foreground = Ui.ThemeBrush(this, "VcTextSecondaryBrush");
        Grid.SetColumn(title, 1);
        Grid.SetColumn(badge, 2);
        main.Children.Add(clock);
        main.Children.Add(title);
        main.Children.Add(badge);
        content.Children.Add(main);
        if (row.Change.Check is { } check)
        {
            var reason = Line(check);
            reason.Foreground = Ui.ThemeBrush(this, "VcTextSecondaryBrush");
            reason.Margin = new(48, 0, 0, 0);
            content.Children.Add(reason);
        }
        var button = new Button { Content = content, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch };
        if (selected) button.Background = Ui.ThemeBrush(this, "VcBgElevatedBrush");
        button.Click += (_, _) => { reviewUndoConfirmation = null; model.OpenReviewRow(row); };
        button.KeyDown += (_, args) =>
        {
            if (args.Key is not (VirtualKey.Up or VirtualKey.Down)) return;
            var rows = model.ReviewRows;
            var visible = rows.Where(item => item.State == AgentReviewState.NeedsYou)
                .Concat(rows.Where(item => item.IsSafe)).Concat(rows.Where(item => reviewDoneOpen && item.State != AgentReviewState.NeedsYou && !item.IsSafe)).ToArray();
            var current = Array.FindIndex(visible, item => item.Change.Id == row.Change.Id && item.Entry.Turn.Id == row.Entry.Turn.Id);
            var next = current + (args.Key == VirtualKey.Up ? -1 : 1);
            if (current < 0 || next < 0 || next >= visible.Length) return;
            var target = visible[next];
            model.OpenReviewRow(target);
            if (inboxButtons.TryGetValue($"{target.Entry.Turn.Id}/{target.Change.Id}", out var focus)) focus.Focus(FocusState.Keyboard);
            args.Handled = true;
        };
        AutomationProperties.SetName(button, string.Join(", ", new[] { time, row.Change.Label,
            row.State == AgentReviewState.NeedsYou ? "Needs you" : marker, row.Change.Check }.OfType<string>()));
        inboxButtons[id] = button;
        if (!selected || row.State != AgentReviewState.NeedsYou) return button;

        var open = new StackPanel { Spacing = 4 };
        open.Children.Add(button);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var undo = model.UndoAction(row.Entry.Turn.Id, row.Change.Id);
        actions.Children.Add(ActionButton("Keep", model.EditReason, () => model.KeepReviewRow(row)));
        actions.Children.Add(ActionButton("Undo", undo.Reason, () =>
        {
            if (undo.Confirmed) { reviewUndoConfirmation = undo; RefreshReviewInbox(); }
            else if (undo.Plan is { } reviewed) model.UndoReviewed(reviewed);
        }));
        open.Children.Add(actions);
        if ((model.EditReason ?? undo.Reason) is { } disabledReason) open.Children.Add(DetailLine(disabledReason));
        if (reviewUndoConfirmation is { Plan: { } plan } confirmation && plan.TurnId == row.Entry.Turn.Id && plan.ChangeId == row.Change.Id)
        {
            open.Children.Add(Line(confirmation.Explanation ?? "Undo also restores later edits."));
            open.Children.Add(ActionButton("Undo Both", model.EditReason, () => { reviewUndoConfirmation = null; model.UndoReviewed(plan); }));
            open.Children.Add(ActionButton("Cancel", null, () => { reviewUndoConfirmation = null; RefreshReviewInbox(); }));
        }
        return open;
    }

    private void RenderReviewQuestion(Panel panel, AgentChatSession.Question question, bool inbox)
    {
        panel.Children.Add(Line(inbox ? $"All · {question.Text} · Needs your answer" : question.Text, strong: true));
        for (var index = 0; index < question.Answers.Count; index++)
        {
            var answer = question.Answers[index];
            panel.Children.Add(ActionRow($"{(char)('A' + index)} · {answer}", model.SendReason, () => _ = send(new(answer, []), false)));
        }
    }
}
