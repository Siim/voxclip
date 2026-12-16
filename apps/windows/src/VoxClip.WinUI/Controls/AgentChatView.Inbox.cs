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
    private int? announcedNeedsYou;
    private AgentReviewLevel? selectedReviewLevel;
    private readonly Dictionary<string, Button> inboxButtons = new(StringComparer.Ordinal);

    private void InboxTabClicked(object sender, RoutedEventArgs args)
    {
        if (ReferenceEquals(sender, ChangesTab) && model.OpenChange is not null) model.CloseChangeCard();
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
        // One card per answerable question, the list the count reads, in clip-tab order; each answers its own question on its
        // own clip (#114 V7, #112, r17 R7).
        foreach (var open in model.InboxQuestions)
            RenderReviewQuestion(ReviewPanel, new(open.Turn, open.Question, model.QuestionReason(open.Turn), open.Scope), true);
        ReviewPanel.Children.Add(new Border { Height = 1, Background = Ui.ThemeBrush(this, "VcTextSecondaryBrush"), Opacity = 0.25 });
        var safeHeader = new Grid();
        safeHeader.Children.Add(ReviewHeading("Safe · Applied", safe.Length));
        var keepReason = model.EditReason ?? (safe.Length == 0 ? "No safe changes to keep." : null);
        var keep = ActionButton($"Keep safe · {safe.Length}", keepReason, model.KeepSafeReviewRows);
        keep.HorizontalAlignment = HorizontalAlignment.Right;
        safeHeader.Children.Add(keep);
        ReviewPanel.Children.Add(safeHeader);
        if (keepReason is not null) ReviewPanel.Children.Add(DetailLine(keepReason));
        foreach (var row in safe) ReviewPanel.Children.Add(RenderReviewRow(row));
        var activity = model.ActivityList;
        if (activity.Any(item => item.Kind is "running" or "waiting"))
        {
            ReviewPanel.Children.Add(ReviewHeading("Working", activity.Count(item => item.Kind == "running")));
            foreach (var item in activity)
            {
                if (item.Kind == "running" && model.WorkingRows.FirstOrDefault(row => row.Id == item.Id) is { } row)
                    ReviewPanel.Children.Add(RenderWorkingTurnRow(row));
                else if (item.Kind == "runOn" && model.QueueRunOn is { } runOn)
                    ReviewPanel.Children.Add(RenderQueueRunOnHeader(runOn, model.SendReason));
                else if (item.Kind == "waiting" && model.QueuedBubbles.FirstOrDefault(bubble => bubble.Id == item.Id) is { } queued)
                    ReviewPanel.Children.Add(RenderQueuedWorkingRow(queued));
            }
        }
        else if (model.Session?.Status is AgentChatSession.SessionStatus.Running running)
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
        var expander = new Expander { Header = ReviewHeading("Done", done.Length), IsExpanded = model.ReviewDoneOpen, Content = donePanel };
        expander.Expanding += (_, _) => model.ReviewDoneOpen = true;
        expander.Collapsed += (_, _) => model.ReviewDoneOpen = false;
        ReviewPanel.Children.Add(expander);
        if (focusedId is not null && inboxButtons.TryGetValue(focusedId, out var focus)) focus.Focus(FocusState.Programmatic);
        // A focused answer whose card has left the inbox hands focus to the composer (#114 A5).
        else if (focusedId?.StartsWith(InboxQuestionPrefix, StringComparison.Ordinal) == true) Composer.Focus(FocusState.Programmatic);
    }

    private const string InboxQuestionPrefix = "Chat.InboxQuestion.";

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
        button.Click += (_, _) => model.OpenReviewRow(row);
        if (row.Change.PreviousLabel is { } previous) ToolTipService.SetToolTip(button, $"v{row.Change.ReviewVersion - 1} · {previous}");
        button.KeyDown += (_, args) =>
        {
            if (args.Key is not (VirtualKey.Up or VirtualKey.Down)) return;
            if (model.HandleChangeKey(args.Key == VirtualKey.Up ? "up" : "down")) { args.Handled = true; return; }
            var visible = model.VisibleReviewRows;
            var current = Array.FindIndex(visible, item => item.Change.Id == row.Change.Id && item.Entry.Turn.Id == row.Entry.Turn.Id);
            var next = current + (args.Key == VirtualKey.Up ? -1 : 1);
            if (current < 0 || next < 0 || next >= visible.Length) return;
            var target = visible[next];
            model.OpenReviewRow(target);
            args.Handled = true;
        };
        AutomationProperties.SetName(button, row.AccessibilityName(time, marker));
        inboxButtons[id] = button;
        return button;
    }

    private sealed record WorkingRowItem(string Key, AgentWorkingTurnRow? Turn = null, AgentQueuedBubble? Queued = null,
        string? ActionReason = null, AgentQueueRunOn? RunOn = null);

    private sealed record WorkingRowHolder(string Key, TextBlock? Primary = null, TextBlock? Secondary = null,
        TextBlock? Detail = null, Button? Action = null);

    private UIElement CreateWorkingListItem(WorkingRowItem item)
    {
        if (item.Turn is { } turn) return RenderWorkingTurnRow(turn, item.Key);
        if (item.Queued is { } queued) return RenderQueuedWorkingRow(queued, item.Key);
        return RenderQueueRunOnHeader(item.RunOn!, item.ActionReason, item.Key);
    }

    private void UpdateWorkingListItem(UIElement element, WorkingRowItem item)
    {
        if (element is not FrameworkElement { Tag: WorkingRowHolder holder }) return;
        if (item.Turn is { } turn)
        {
            if (holder.Primary is { } scope && scope.Text != turn.ScopeLabel) scope.Text = turn.ScopeLabel;
            if (holder.Secondary is { } label && label.Text != turn.Label) label.Text = turn.Label;
            if (holder.Action is { } stop)
            {
                var stopText = turn.Stopping ? "Stopping…" : "Stop";
                SetButtonText(stop, stopText, $"Stop {turn.ScopeLabel}");
                SetAvailable(stop, turn.Stopping ? "Stopping at the next safe point." : null);
            }
            return;
        }
        if (item.Queued is { } queued)
        {
            var request = QueuedRequestLabel(queued);
            var status = $"{queued.StatusLabel} · {queued.ScopeLabel}";
            if (holder.Primary is { } title && title.Text != request) title.Text = request;
            if (holder.Secondary is { } line && line.Text != status) line.Text = status;
            if (holder.Detail is { } reason)
            {
                reason.Text = queued.RemoveReason ?? "";
                reason.Visibility = queued.RemoveReason is null ? Visibility.Collapsed : Visibility.Visible;
            }
            if (holder.Action is { } remove)
            {
                AutomationProperties.SetName(remove, $"Remove {queued.StatusLabel} {queued.ScopeLabel}");
                // The × on screen follows its reason on every update (r25 E5).
                SetAvailable(remove, queued.RemoveReason);
            }
            return;
        }
        if (item.RunOn is not null && holder.Action is { } action) SetAvailable(action, item.ActionReason);
    }

    /// <summary>The saved queue waits for the creator (#112): one line above the queued rows names the agent it would run on,
    /// with one action that runs it there. The action carries the binding this line showed, so an agent changed since is
    /// refused.</summary>
    private Grid RenderQueueRunOnHeader(AgentQueueRunOn runOn, string? reason, string? key = null)
    {
        var grid = new Grid { ColumnSpacing = 8 };
        grid.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var title = DetailLine(runOn.Header ?? "");
        title.VerticalAlignment = VerticalAlignment.Center;
        if (runOn.Header is null) title.Visibility = Visibility.Collapsed;
        var binding = runOn.Binding;
        var action = ActionButton(runOn.Action, reason, () => _ = runQueue(binding), runOn.Action, "Chat.Queue.runOn");
        Grid.SetColumn(action, 1);
        grid.Children.Add(title);
        grid.Children.Add(action);
        if (key is not null) grid.Tag = new WorkingRowHolder(key, Primary: title, Action: action);
        return grid;
    }

    private Grid RenderWorkingTurnRow(AgentWorkingTurnRow row, string? key = null)
    {
        var grid = new Grid { ColumnSpacing = 8 };
        grid.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var scope = DetailLine(row.ScopeLabel);
        scope.VerticalAlignment = VerticalAlignment.Center;
        var label = WorkingReviewLabel(row.Label);
        label.VerticalAlignment = VerticalAlignment.Center;
        var spinner = new ProgressRing { Width = 14, Height = 14, IsActive = true, VerticalAlignment = VerticalAlignment.Center };
        var stop = ActionButton(row.Stopping ? "Stopping…" : "Stop",
            row.Stopping ? "Stopping at the next safe point." : null,
            () => model.Stop(row.Id), $"Stop {row.ScopeLabel}", $"Chat.Working.{row.Id}.stop");
        Grid.SetColumn(label, 1);
        Grid.SetColumn(spinner, 2);
        Grid.SetColumn(stop, 3);
        grid.Children.Add(scope);
        grid.Children.Add(label);
        grid.Children.Add(spinner);
        grid.Children.Add(stop);
        if (key is not null) grid.Tag = new WorkingRowHolder(key, Primary: scope, Secondary: label, Action: stop);
        return grid;
    }

    private static string QueuedRequestLabel(AgentQueuedBubble item) =>
        item.SkillName is { } skill ? $"/{skill} {item.Text}".Trim()
        : item.StyleKitName is { } kit ? $"@{kit} {item.Text}".Trim()
        : item.Text;

    private StackPanel RenderQueuedWorkingRow(AgentQueuedBubble item, string? key = null)
    {
        var box = Ui.Stack(2);
        var grid = new Grid { ColumnSpacing = 8 };
        grid.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var title = Line(QueuedRequestLabel(item));
        title.TextWrapping = TextWrapping.NoWrap;
        title.TextTrimming = TextTrimming.CharacterEllipsis;
        title.VerticalAlignment = VerticalAlignment.Center;
        var remove = ActionButton("×", item.RemoveReason, () => model.RemoveQueued(item.Id),
            $"Remove {item.StatusLabel} {item.ScopeLabel}", $"Chat.WorkingQueued.{item.Id}.remove");
        Grid.SetColumn(remove, 1);
        grid.Children.Add(title);
        grid.Children.Add(remove);
        box.Children.Add(grid);
        var status = DetailLine($"{item.StatusLabel} · {item.ScopeLabel}");
        box.Children.Add(status);
        var reason = DetailLine(item.RemoveReason ?? "");
        reason.Visibility = item.RemoveReason is null ? Visibility.Collapsed : Visibility.Visible;
        box.Children.Add(reason);
        AutomationProperties.SetAutomationId(box, $"Chat.Activity.{item.Id}");
        if (key is not null) box.Tag = new WorkingRowHolder(key, Primary: title, Secondary: status, Detail: reason, Action: remove);
        return box;
    }

    /// <summary>One question card: its clip label, always shown and spoken, so two clips' questions are told apart, and its
    /// options. An option answers this card's own question (#114 R2, V4, V7; #112); the card's reason disables it.</summary>
    private void RenderReviewQuestion(Panel panel, AgentChatQuestionCard card, bool inbox)
    {
        var scopeLabel = card.Scope is { } scope ? model.ScopeLabel(scope) : "All";
        var presented = AgentChatViewModel.PresentQuestion(card.Question, inbox, scopeLabel);
        var heading = Line(presented.HeaderText, strong: true);
        AutomationProperties.SetName(heading, presented.SpokenHeader);
        panel.Children.Add(heading);
        var waitReason = model.QuestionWaitReason(card.Turn.Id);
        var disabledReason = card.Reason ?? waitReason;
        for (var index = 0; index < presented.Answers.Count; index++)
        {
            var option = presented.Answers[index];
            // Each button is keyed by its card's turn and its answer, and stays focusable while disabled, so focus survives the
            // card rendering again with a new reason (#114 XR5).
            var actionId = $"{(inbox ? InboxQuestionPrefix : "Chat.Question.")}{card.Turn.Id}.{card.Turn.CreatedAtMs}.{index}";
            var row = ActionRow(option.Label, disabledReason, () => _ = answerQuestion(card.Turn, option.Answer),
                actionId: actionId, accessibleName: option.SpokenName);
            if (row.Children[0] is Button button)
            {
                button.AllowFocusWhenDisabled = true;
                // The inbox keeps focus on its answer when it renders again, as for its change rows (#114 A5).
                if (inbox) inboxButtons[actionId] = button;
            }
            panel.Children.Add(row);
        }
        if (waitReason is not null) panel.Children.Add(DetailLine(waitReason, warning: true));
    }
}
