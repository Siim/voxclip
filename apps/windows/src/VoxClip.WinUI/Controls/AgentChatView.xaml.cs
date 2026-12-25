using System.Globalization;
using System.Collections.ObjectModel;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Autopilot;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.ContextDemo;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Effects;
using VoxClip.Core.Services.LLM;

namespace VoxClip.App.Controls;

public sealed partial class AgentChatView : UserControl
{
    private sealed record Starter(string Text);
    internal Border ChangeCardHost { get; } = new() { Padding = new(8, 4, 8, 4) };
    private StackPanel? changeOwner;
    private int focusedRequest;

    private void DetachChangeCard()
    {
        changeOwner?.Children.Remove(ChangeCardHost);
        changeOwner = null;
    }

    private void AttachChangeCard(StackPanel panel)
    {
        if (ReferenceEquals(changeOwner, panel)) return;
        DetachChangeCard();
        changeOwner = panel;
        panel.Children.Add(ChangeCardHost);
    }

    private int ReplyIndex(string turnId)
    {
        for (var index = 0; index < ThreadItems.Count; index++)
            if (ThreadItems[index] is AgentChatTurnRow row && row.Turn.Id == turnId) return index;
        return -1;
    }

    private void RevealDecision()
    {
        if (model.OpenChange is not { } row) { DetachChangeCard(); return; }
        if (model.ShowChanges || focusedRequest == model.ChangeFocusRequest) return;
        var request = focusedRequest = model.ChangeFocusRequest;
        DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
        {
            if (model.ShowChanges || request != model.ChangeFocusRequest || model.OpenChange is null) return;
            var index = ReplyIndex(row.Entry.Turn.Id);
            if (index < 0 || ThreadRows.GetOrCreateElement(index) is not StackPanel panel) return;
            AttachChangeCard(panel);
            ThreadRows.UpdateLayout();
            ChangeCardHost.StartBringIntoView(new BringIntoViewOptions { AnimationDesired = false, VerticalAlignmentRatio = 0.5 });
            if (ChangeCardHost.Child is StackPanel content)
            {
                var selector = content.Children.OfType<VersionSelectionPanel>().FirstOrDefault();
                var selected = selector?.Children.OfType<VersionOptionButton>().FirstOrDefault(item => item.OptionId == model.ActiveAlternateId(row));
                if (selected is not null) selected.Focus(FocusState.Programmatic);
                else if (FocusManager.FindFirstFocusableElement(ChangeCardHost) is Control first) first.Focus(FocusState.Programmatic);
            }
        });
    }

    internal void ReturnFromChange(string turnId, string changeId)
    {
        if (model.ShowChanges)
        {
            if (inboxButtons.TryGetValue($"{turnId}/{changeId}", out var button)) button.Focus(FocusState.Programmatic);
            return;
        }
        var index = ReplyIndex(turnId);
        if (index < 0 || ThreadItems[index] is not AgentChatTurnRow row) return;
        ThreadRows.GetOrCreateElement(index).StartBringIntoView();
        RestoreActionFocus(index, row, $"Chat.{turnId}.change-review.{changeId}", FocusState.Programmatic);
    }

    private readonly AgentChatViewModel model;
    private readonly CancellationToken lifetime;
    private readonly Action<AgentLink> follow;
    private readonly Func<AgentRequest, bool, Task> send;
    private readonly Func<AgentChatSession.TurnKey, string, Task> answerQuestion;
    private readonly Func<string, Task> act;
    private readonly Func<string?, Task> runQueue;
    private readonly Func<AgentChatApproval, bool, Task> respond;
    private readonly HashSet<string> expanded = [];
    private readonly HashSet<string> expandedSteps = [];
    private readonly HashSet<string> expandedClipOutlines = [];
    private readonly DispatcherQueueTimer workingClock;
    private Storyboard? workingPulse;
    internal ObservableCollection<object> ThreadItems { get; } = [];

    internal AgentChatView(AgentChatViewModel model, CancellationToken lifetime, Action<AgentLink> follow,
        Func<AgentRequest, bool, Task> send, Func<AgentChatSession.TurnKey, string, Task> answerQuestion, Func<string, Task> act, Func<AgentChatApproval, bool, Task> respond,
        Func<IReadOnlyList<(string Label, Func<Task> Action)>> fixes, Action<AgentMode> chooseMode, Func<ConnectorId, Task> chooseAgent,
        Func<string?, Task> runQueue)
    {
        this.model = model;
        this.lifetime = lifetime;
        this.follow = follow;
        this.send = send;
        this.answerQuestion = answerQuestion;
        this.act = act;
        this.runQueue = runQueue;
        this.respond = respond;
        InitializeComponent();
        AutomationProperties.SetAutomationId(ChangeCardHost, "Chat.ChangeCard");
        ThreadRows.ElementClearing += (_, args) => { if (ReferenceEquals(args.Element, changeOwner)) DetachChangeCard(); };
        ThreadRows.ElementPrepared += (_, args) =>
        {
            if (args.Element is StackPanel panel && panel.DataContext is AgentChatTurnRow row &&
                model.OpenChange?.Entry.Turn.Id == row.Turn.Id) AttachChangeCard(panel);
        };
        InitializeComposer(fixes, chooseMode, chooseAgent);
        workingClock = DispatcherQueue.CreateTimer();
        workingClock.Interval = TimeSpan.FromSeconds(1);
        workingClock.Tick += (_, _) => RefreshWorkingActivity(timerTickOnly: true);
        Loaded += (_, _) => { model.Changed += ModelChanged; Ui.EffectsChanged += WorkingEffectsChanged; App.SkillLibraryChanged += SkillLibraryChanged; ModelChanged(this, EventArgs.Empty); };
        Unloaded += (_, _) => { model.Changed -= ModelChanged; Ui.EffectsChanged -= WorkingEffectsChanged; App.SkillLibraryChanged -= SkillLibraryChanged; workingClock.Stop(); SetWorkingPulse(false); model.EndEffectAdjustment(); };
    }

    private void SkillLibraryChanged(object? sender, EventArgs args) => model.RefreshSkillLibrary();

    private void ModelChanged(object? sender, EventArgs args)
    {
        RefreshComposer();
        RefreshWorkingActivity();
        RefreshSuggestions();
        RefreshReviewInbox();
        var stickToBottom = ThreadScroll.ScrollableHeight - ThreadScroll.VerticalOffset < 24;
        ShowStepsItem.IsChecked = model.Steps == AgentChatSteps.Show;
        FoldStepsItem.IsChecked = model.Steps == AgentChatSteps.HideSuccessful;
        HideStepsItem.IsChecked = model.Steps == AgentChatSteps.Hide;
        List<object> next = [.. model.Turns];
        if (model.OpenChange is { } decision)
        {
            expanded.Add(decision.Entry.Turn.Id);
            var index = next.FindIndex(item => item is AgentChatTurnRow row && row.Turn.Id == decision.Entry.Turn.Id);
            if (index >= 0 && next[index] is AgentChatTurnRow { Collapsed: true } owner)
                next[index] = owner with { Collapsed = false };
        }
        if (next.Count == 0 && model.Notice is null && model.RestoreWarningLine is null && model.QuoteRows.Count == 0 && model.QueuedBubbles.Count == 0)
            next.Add(new Starter(model.Chips.Count > 0 ? "Start with a suggestion" : "No messages yet."));
        // Each open question sits under the turn that asked it, one card per question; the card carries its reason, so its row
        // renders again when that changes (#114 round 8, V2, V6; #112).
        for (var at = next.Count - 1; at >= 0; at--)
            if (next[at] is AgentChatTurnRow turnRow && model.QuestionCard(turnRow.Turn) is { } card) next.Insert(at + 1, card);
        // What wasn't sent has a row per request, apart from the transient notice, so neither hides the other (#112).
        foreach (var quoted in model.QuoteRows) next.Add(quoted);
        if (model.Notice is { } notice) next.Add(notice);
        // The restore warning has its own row, never the passing line (r23 C1).
        if (model.RestoreWarningLine is { } warning) next.Add(warning);
        var root = ThreadRows.XamlRoot;
        var focused = root is null ? null : FocusManager.GetFocusedElement(root) as Button;
        // A focused question card button keeps focus when its card renders again, and focus goes to the composer when the
        // card is gone (#114 XR5).
        var cardFocus = focused is null ? null : FocusedCard(focused);
        while (ThreadItems.Count > next.Count) ThreadItems.RemoveAt(ThreadItems.Count - 1);
        for (var index = 0; index < next.Count; index++)
        {
            if (index >= ThreadItems.Count) ThreadItems.Add(next[index]);
            else if (!Equals(ThreadItems[index], next[index]))
            {
                var actionId = focused is not null && ThreadRows.TryGetElement(index) is { } element && ContainsElement(element, focused)
                    ? AutomationProperties.GetAutomationId(focused) : null;
                var focusState = focused?.FocusState ?? FocusState.Unfocused;
                var matchingRow = next[index] is AgentChatTurnRow row && actionId is not null &&
                    (actionId.StartsWith($"Chat.{row.Turn.Id}.", StringComparison.Ordinal) ||
                     actionId.StartsWith($"AgentEffect-{row.Turn.Id}-", StringComparison.Ordinal)) ? row : null;
                if (matchingRow is { Collapsed: true }) expanded.Add(matchingRow.Turn.Id);
                ThreadItems[index] = next[index];
                if (matchingRow is not null) RestoreActionFocus(index, matchingRow, actionId!, focusState);
            }
        }
        if (cardFocus is { } held) RestoreCardFocus(held.Turn, held.ActionId, held.State);
        RevealDecision();
        if (stickToBottom && model.OpenChange is null && Visibility == Visibility.Visible)
            DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () => { if (model.OpenChange is null) ThreadScroll.ChangeView(null, ThreadScroll.ScrollableHeight, null, true); });
    }

    private void WorkingEffectsChanged(object? sender, EventArgs args) => RefreshWorkingActivity();

    private void RefreshWorkingActivity(bool timerTickOnly = false)
    {
        var header = model.WorkingHeader(DateTimeOffset.UtcNow, reduceMotion: !Ui.AnimationsEnabled);
        WorkingActivity.Visibility = header is null ? Visibility.Collapsed : Visibility.Visible;
        SetWorkingPulse(header?.Animates == true);
        if (header?.Title is null) workingClock.Stop();
        else if (!workingClock.IsRunning) workingClock.Start();
        if (header is null) return;

        if (timerTickOnly)
        {
            WorkingTitle.Text = header.Title ?? "";
            return;
        }
        SetLine(WorkingTitle, header.Title);
        AutomationProperties.SetName(WorkingTitle, header.SpokenLabel ?? "");
        var runningRows = model.WorkingRows;
        var queuedRows = model.QueuedBubbles;
        List<WorkingRowItem> items = new(model.ActivityList.Count);
        foreach (var activity in model.ActivityList)
        {
            if (activity.Kind == "running" && runningRows.FirstOrDefault(row => row.Id == activity.Id) is { } row)
                items.Add(new($"running:{row.Id}", Turn: row));
            else if (activity.Kind == "runOn" && model.QueueRunOn is { } runOn)
                items.Add(new($"runOn:{runOn.Action}:{runOn.Binding}", RunOn: runOn, ActionReason: model.SendReason));
            else if (activity.Kind == "waiting" && queuedRows.FirstOrDefault(row => row.Id == activity.Id) is { } queued)
                items.Add(new($"waiting:{queued.Id}", Queued: queued));
        }
        var root = WorkingTurns.XamlRoot;
        var focused = root is null ? null : FocusManager.GetFocusedElement(root) as Control;
        var focusWasInRows = focused is not null && ContainsElement(WorkingTurns, focused);
        ChatChipStrip.ReconcileByKey<UIElement, WorkingRowItem>(
            WorkingTurns.Children,
            items,
            control => ((WorkingRowHolder)((FrameworkElement)control).Tag).Key,
            item => item.Key,
            CreateWorkingListItem,
            UpdateWorkingListItem);
        WorkingTurns.Visibility = WorkingTurns.Children.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        SetLine(WorkingStep, runningRows.Count == 0 ? header.Step : null);
        SetLine(WorkingThought, header.Thought);
        SetLine(WorkingCount, header.AgentCount);
        RestoreActivityFocus(focusWasInRows);
        while (WorkingWorkers.Children.Count > header.Workers.Count) WorkingWorkers.Children.RemoveAt(WorkingWorkers.Children.Count - 1);
        foreach (var (index, worker) in header.Workers.Index())
        {
            if (index >= WorkingWorkers.Children.Count) WorkingWorkers.Children.Add(Line("", small: true));
            var line = (TextBlock)WorkingWorkers.Children[index];
            SetLine(line, $"{worker.Label} · {worker.State} · {worker.Elapsed}");
            AutomationProperties.SetName(line, worker.SpokenLabel);
        }
    }

    private void RestoreActivityFocus(bool focusWasInRows)
    {
        if (model.ActivityFocusComposer)
        {
            model.ClearActivityFocus();
            Composer.Focus(FocusState.Programmatic);
            return;
        }
        if (model.ActivityFocusId is { } id)
        {
            model.ClearActivityFocus();
            var button = FindButton(WorkingTurns, $"Chat.Working.{id}.stop") ?? FindButton(WorkingTurns, $"Chat.WorkingQueued.{id}.remove");
            if (button is not null) button.Focus(FocusState.Programmatic);
            else Composer.Focus(FocusState.Programmatic);
            return;
        }
        if (!focusWasInRows || WorkingTurns.XamlRoot is not { } root) return;
        if (FocusManager.GetFocusedElement(root) is DependencyObject current && ContainsElement(WorkingTurns, current)) return;
        Composer.Focus(FocusState.Programmatic);
    }

    private void SetWorkingPulse(bool animate)
    {
        if (animate == (workingPulse is not null)) return;
        if (!animate) { workingPulse?.Stop(); workingPulse = null; return; }
        workingPulse = new Storyboard();
        var pulse = new DoubleAnimation { From = 1, To = .45, Duration = new Duration(TimeSpan.FromSeconds(.8)),
            AutoReverse = true, RepeatBehavior = RepeatBehavior.Forever };
        Storyboard.SetTarget(pulse, WorkingIcon);
        Storyboard.SetTargetProperty(pulse, "Opacity");
        workingPulse.Children.Add(pulse);
        workingPulse.Begin();
    }

    private IReadOnlyList<AgentSuggestions.Chip> shownChips = [];

    private void RefreshSuggestions()
    {
        var chips = model.Chips.Select(chip =>
        {
            var reason = model.ChipReason(chip);
            return chip with { Label = model.ChipTitle(chip), Reason = reason, Enabled = reason is null };
        }).ToArray();
        if (shownChips.SequenceEqual(chips)) return;
        shownChips = chips;
        var children = SuggestionChips.Children;
        var button = XamlRoot is { } root ? FocusManager.GetFocusedElement(root) as Button : null;
        var focused = button is null ? null : children.OfType<StackPanel>().FirstOrDefault(row => ReferenceEquals(row.Children[0], button));
        var focusState = button is { FocusState: not FocusState.Unfocused } ? button.FocusState : FocusState.Programmatic;
        var target = ChatChipStrip.Reconcile<UIElement>(children, chips, row => ((AgentSuggestions.Chip)((StackPanel)row).Tag).Id,
            CreateChip, (row, chip) => UpdateChip((StackPanel)row, chip), focused);
        if (focused is not null && !ReferenceEquals(target, focused) &&
            (target is not StackPanel next || !((Button)next.Children[0]).Focus(focusState)))
            WorkspaceFocusTarget.Focus(focusState);
    }

    private StackPanel CreateChip(AgentSuggestions.Chip chip)
    {
        var row = Ui.Stack(2);
        row.MaxWidth = 180;
        row.Children.Add(ActionButton(chip.Label, chip.Reason,
            () => _ = model.UseChipAsync((AgentSuggestions.Chip)row.Tag, send), actionId: "Chat.Chip." + chip.Id));
        row.Children.Add(Line("", small: true));
        return row;
    }

    private static void UpdateChip(StackPanel row, AgentSuggestions.Chip chip)
    {
        if (Equals(row.Tag, chip)) return;
        var previous = row.Tag as AgentSuggestions.Chip;
        row.Tag = chip;
        var button = (Button)row.Children[0];
        if (previous?.Label != chip.Label)
        {
            ((TextBlock)button.Content).Text = chip.Label;
            AutomationProperties.SetName(button, chip.Label);
        }
        button.IsEnabled = chip.Enabled;
        var note = (TextBlock)row.Children[1];
        note.Text = chip.Reason ?? "";
        note.Visibility = chip.Reason is null ? Visibility.Collapsed : Visibility.Visible;
        AutomationProperties.SetHelpText(button, note.Text);
    }

    private async void StepsClicked(object sender, RoutedEventArgs args)
    {
        model.Steps = ReferenceEquals(sender, ShowStepsItem) ? AgentChatSteps.Show
            : ReferenceEquals(sender, HideStepsItem) ? AgentChatSteps.Hide : AgentChatSteps.HideSuccessful;
        try { await App.Services.SetAsync("ui.chat.steps", model.Steps.ToString(), lifetime); }
        catch (OperationCanceledException) when (lifetime.IsCancellationRequested) { }
    }

    private void ThreadItemChanged(FrameworkElement sender, DataContextChangedEventArgs args)
    {
        if (sender is not StackPanel panel) return;
        if (ReferenceEquals(panel, changeOwner)) DetachChangeCard();
        panel.Children.Clear();
        switch (args.NewValue)
        {
            case Starter starter:
                panel.Children.Add(Line(starter.Text, strong: true));
                break;
            case AgentChatTurnRow row:
                RenderTurn(panel, row);
                if (model.OpenChange?.Entry.Turn.Id == row.Turn.Id) AttachChangeCard(panel);
                break;
            case AgentQueuedBubble queued:
                RenderQueuedBubble(panel, queued);
                break;
            case AgentChatQuestionCard card:
                RenderReviewQuestion(panel, card, false);
                break;
            case AgentChatViewModel.AgentQuoteRow quoted:
                RenderQuoteRow(panel, quoted);
                break;
            case AgentChatRestoreWarning warning:
                var restoreBar = new InfoBar
                {
                    Message = warning.Text, Severity = InfoBarSeverity.Warning, IsOpen = true, IsClosable = true,
                };
                AutomationProperties.SetAutomationId(restoreBar, "Chat.RestoreWarning");
                restoreBar.CloseButtonClick += (_, _) => model.DismissRestoreWarning();
                panel.Children.Add(restoreBar);
                break;
            case AgentChatNotice notice:
                var noticeLine = Line(notice.Text);
                // A refused request's notice can quote its text; the creator can select and copy it.
                noticeLine.IsTextSelectionEnabled = true;
                panel.Children.Add(noticeLine);
                if (notice.Action is { } action) panel.Children.Add(ActionRow(action, notice.ActionReason, () => _ = act(action)));
                break;
        }
    }

    /// <summary>The question card holding the focused button, with the button's automation ID and focus state.</summary>
    private (AgentChatSession.TurnKey Turn, string ActionId, FocusState State)? FocusedCard(Button focused)
    {
        for (var index = 0; index < ThreadItems.Count; index++)
            if (ThreadItems[index] is AgentChatQuestionCard card && ThreadRows.TryGetElement(index) is { } element && ContainsElement(element, focused))
                return (card.Turn, AutomationProperties.GetAutomationId(focused), focused.FocusState);
        return null;
    }

    /// <summary>Puts focus back on the card's button once the card has rendered again, enabled or not, or on the composer
    /// when the card is gone, unless focus moved elsewhere meanwhile (#114 XR5).</summary>
    private void RestoreCardFocus(AgentChatSession.TurnKey turn, string actionId, FocusState state)
    {
        if (ThreadRows.XamlRoot is not { } root) return;
        var fallbackFocus = FocusManager.GetFocusedElement(root);
        DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
        {
            if (!ReferenceEquals(ThreadRows.XamlRoot, root) || !ReferenceEquals(FocusManager.GetFocusedElement(root), fallbackFocus)) return;
            var focus = state == FocusState.Unfocused ? FocusState.Programmatic : state;
            Button? button = null;
            for (var index = 0; index < ThreadItems.Count && button is null; index++)
                if (ThreadItems[index] is AgentChatQuestionCard card && card.Turn == turn && ThreadRows.TryGetElement(index) is { } panel)
                    button = FindButton(panel, actionId);
            if (button is not null) button.Focus(focus);
            else Composer.Focus(focus);
        });
    }

    private static Button? FindButton(DependencyObject element, string actionId)
    {
        if (element is Button button && AutomationProperties.GetAutomationId(button) == actionId) return button;
        for (var index = 0; index < VisualTreeHelper.GetChildrenCount(element); index++)
            if (FindButton(VisualTreeHelper.GetChild(element, index), actionId) is { } child) return child;
        return null;
    }

    private static bool ContainsElement(DependencyObject container, DependencyObject element)
    {
        for (DependencyObject? parent = element; parent is not null; parent = VisualTreeHelper.GetParent(parent))
            if (ReferenceEquals(parent, container)) return true;
        return false;
    }

    // After a quote row leaves (#112): the next row's Edit takes focus, its Dismiss while Edit waits for the composer, or the
    // composer when no row is left.
    private void FocusQuoteRow(string? key)
    {
        if (key is null)
        {
            FocusComposer();
            return;
        }
        DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
        {
            if ((FindAction(ThreadRows, $"Chat.Quote.{key}.edit") ?? FindAction(ThreadRows, $"Chat.Quote.{key}.dismiss")) is { } button)
                button.Focus(FocusState.Programmatic);
            else FocusComposer();
        });

        static Button? FindAction(DependencyObject element, string actionId)
        {
            if (element is Button { IsEnabled: true } button && AutomationProperties.GetAutomationId(button) == actionId) return button;
            for (var index = 0; index < VisualTreeHelper.GetChildrenCount(element); index++)
                if (FindAction(VisualTreeHelper.GetChild(element, index), actionId) is { } child) return child;
            return null;
        }
    }

    private void RestoreActionFocus(int index, AgentChatTurnRow row, string actionId, FocusState state)
    {
        if (ThreadRows.XamlRoot is not { } root) return;
        var fallbackFocus = FocusManager.GetFocusedElement(root);
        DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
        {
            if (!ReferenceEquals(ThreadRows.XamlRoot, root) || ThreadRows.TryGetElement(index) is not FrameworkElement panel ||
                !ReferenceEquals(panel.DataContext, row) ||
                !ReferenceEquals(FocusManager.GetFocusedElement(root), fallbackFocus)) return;
            Find(panel)?.Focus(state == FocusState.Unfocused ? FocusState.Programmatic : state);
        });

        Button? Find(DependencyObject element)
        {
            if (element is Button { IsEnabled: true } button && AutomationProperties.GetAutomationId(button) == actionId) return button;
            for (var index = 0; index < VisualTreeHelper.GetChildrenCount(element); index++)
                if (Find(VisualTreeHelper.GetChild(element, index)) is { } child) return child;
            return null;
        }
    }

    // One request the chat didn't send (#112): its text, which the creator can select and copy, its reason, and its own Edit
    // and Dismiss. Edit stays visible, disabled with its reason, while the composer holds a draft.
    private void RenderQuoteRow(StackPanel panel, AgentChatViewModel.AgentQuoteRow row)
    {
        var entry = row.Entry;
        var text = Line($"Not sent: “{entry.Request.Text}”");
        text.IsTextSelectionEnabled = true;
        panel.Children.Add(text);
        panel.Children.Add(DetailLine(entry.Reason));
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        buttons.Children.Add(ActionButton("Edit", row.EditReason, () => { if (model.EditQuoted(entry.Key)) FocusComposer(); },
            $"Edit: {entry.Request.Text}", $"Chat.Quote.{entry.Key}.edit"));
        buttons.Children.Add(ActionButton("Dismiss", null, () => { if (model.DismissQuoted(entry.Key)) FocusQuoteRow(model.QuoteFocusKey); },
            $"Dismiss: {entry.Request.Text}", $"Chat.Quote.{entry.Key}.dismiss"));
        panel.Children.Add(buttons);
        if (row.EditReason is { } reason) panel.Children.Add(Line(reason, small: true));
    }

    private void RenderQueuedBubble(StackPanel panel, AgentQueuedBubble item)
    {
        var box = Ui.Stack(4);
        var top = new Grid { ColumnSpacing = 6 };
        top.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        top.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var label = item.SkillName is { } skill ? $"/{skill} {item.Text}".Trim()
            : item.StyleKitName is { } kit ? $"@{kit} {item.Text}".Trim()
            : item.Text;
        top.Children.Add(Line(label));
        var remove = ActionButton("×", item.RemoveReason, () => model.RemoveQueued(item.Id), $"Remove queued request: {item.Text}", $"Chat.Queued.{item.Id}.remove");
        Grid.SetColumn(remove, 1);
        top.Children.Add(remove);
        box.Children.Add(top);
        box.Children.Add(DetailLine($"{item.StatusLabel} · {item.ScopeLabel}"));
        panel.Children.Add(new Border
        {
            Child = box,
            Background = Ui.ThemeBrush(this, "VcBgSurfaceBrush"),
            CornerRadius = new(8),
            Padding = new(10, 6, 10, 6),
        });
    }

    private void RenderTurn(StackPanel panel, AgentChatTurnRow row)
    {
        var turn = row.Turn;
        if (row.Collapsed)
        {
            panel.Children.Add(Fold($"{row.Title} · {row.State}", turn.Id, expanded, () => TurnBody(row)));
            return;
        }
        panel.Children.Add(TurnBody(row));
    }

    private StackPanel TurnBody(AgentChatTurnRow row)
    {
        var turn = row.Turn;
        var body = Ui.Stack(6);
        if (turn.Kind == AgentTurnKind.Run) body.Children.Add(Line(turn.Request.Text, strong: true));
        else if (turn.Request.Text.Length > 0)
        {
            var user = Ui.Stack(3);
            user.Children.Add(Line(turn.Request.Text));
            if (turn.Request.Aim is { } aim && model.AimLabel(aim) is { } aimLabel)
                user.Children.Add(Line($"about {aimLabel}", small: true));
            foreach (var item in turn.Request.Context) user.Children.Add(Line(model.AttachmentLabel(item), small: true));
            body.Children.Add(new Border { Child = user, Background = Ui.ThemeBrush(this, "VcBgSurfaceBrush"),
                CornerRadius = new(8), Padding = new(10, 6, 10, 6), Margin = new(24, 0, 0, 0), HorizontalAlignment = HorizontalAlignment.Right });
        }
        if (turn.Summary.Length > 0)
        {
            body.Children.Add(Line($"✦ {row.Agent}", strong: true));
            body.Children.Add(Line(turn.Summary));
        }
        if (row.Learning is { } learning) body.Children.Add(LearningLine(turn, learning));
        foreach (var link in turn.Links ?? [])
        {
            // A Mac's Open Context Demo link: the existing words say why, in place of a button that would do nothing here.
            if (ContextDemoChatLink.NeedsMac(link) is { } needsMac)
            {
                body.Children.Add(Line(needsMac, small: true));
                continue;
            }
            var button = new HyperlinkButton { Content = link.Label, Padding = new(0) };
            button.Click += (_, _) => follow(link);
            body.Children.Add(button);
        }
        if (row.FoldedStepsLabel is { } stepsLabel)
        {
            var disclosure = Fold(stepsLabel, turn.Id, expandedSteps, () => StepLines(row.FoldedSteps));
            AutomationProperties.SetName(disclosure, row.FoldedStepsSpokenLabel ?? stepsLabel);
            body.Children.Add(disclosure);
        }
        if (row.VisibleSteps.Count > 0) body.Children.Add(StepLines(row.VisibleSteps));
        foreach (var clip in row.ClipCards) body.Children.Add(ClipCard(clip, turn.Id));
        foreach (var (effectIndex, effect) in row.EffectCards.Index()) body.Children.Add(EffectCard(effect, effectIndex, row));
        if (row.EffectCards.Count > 1)
        {
            var active = row.EffectCards.Where(card => card.ActionReason is null).ToArray();
            var summary = active.Length == 0
                ? "No effects from this turn remain in chat"
                : $"{active.Count(card => card.State == AgentEffectCardState.Kept)} kept · {active.Count(card => card.State == AgentEffectCardState.Preview)} in preview";
            var batch = new Grid { ColumnSpacing = 8 };
            batch.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
            batch.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            var counts = DetailLine(summary);
            counts.VerticalAlignment = VerticalAlignment.Center;
            batch.Children.Add(counts);
            var undoAll = ActionButton("Undo all", row.UndoAllEffectsReason, () => model.UndoAllEffects(turn.Id), "Undo all effects", $"Chat.{turn.Id}.effects-undo-all");
            Grid.SetColumn(undoAll, 1);
            batch.Children.Add(undoAll);
            body.Children.Add(batch);
            if (row.UndoAllEffectsReason is { } undoAllReason) body.Children.Add(DetailLine(undoAllReason));
        }
        if (row.EffectCards.Count > 0)
        {
            var footer = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            if (row.CanRedoEffectUndo && row.EffectCards.Any(card => card.State == AgentEffectCardState.Undone))
                footer.Children.Add(ActionButton("Edit › Redo", null, model.RedoEffectUndo, "Redo undone effects", $"Chat.{turn.Id}.effects-redo"));
            footer.Children.Add(ActionButton("Ask again", null, () => model.AskAgainForTurn(turn.Id), "Ask again", $"Chat.{turn.Id}.effects-again"));
            if (row.AdjustingEffectPath is not null)
                footer.Children.Add(ActionButton("Done", null, model.EndEffectAdjustment, "Done adjusting effect", $"Chat.{turn.Id}.effects-done"));
            body.Children.Add(footer);
        }
        if (turn.Changes.Count > 0 || turn.IsPending || turn.Check is not null || row.Offers.Count > 0) body.Children.Add(TurnCard(row));
        if (row.SkillDraft is { } skill) body.Children.Add(SkillDraftActions(turn, skill));
        foreach (var (index, item) in turn.Events.Index())
        {
            var label = item.Kind switch
            {
                AgentEventKind.Hand => $"You edited {item.Target} · {item.UndoName}",
                AgentEventKind.Keep => $"You kept {(string.IsNullOrEmpty(item.Target) ? item.UndoName : item.Target)}",
                AgentEventKind.Undo => $"You undid {(string.IsNullOrEmpty(item.Target) ? item.UndoName : item.Target)}",
                AgentEventKind.Redo => $"You redid {(string.IsNullOrEmpty(item.Target) ? item.UndoName : item.Target)}",
                _ => item.UndoName,
            };
            var line = Line(label, small: true);
            UIElement content = line;
            if (item.Kind == AgentEventKind.Hand)
            {
                var reason = row.HandUndoReasons[index];
                var eventRow = new Grid { ColumnSpacing = 6 };
                eventRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                eventRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                line.VerticalAlignment = VerticalAlignment.Center;
                var undo = ActionButton("Undo", reason, () => model.UndoHandEdit(turn.Id, index, item), $"Undo {item.UndoName}", $"Chat.{turn.Id}.hand-undo.{index}");
                Grid.SetColumn(undo, 1);
                eventRow.Children.Add(line);
                eventRow.Children.Add(undo);
                var eventContent = Ui.Stack(2);
                eventContent.Children.Add(eventRow);
                if (reason is not null) eventContent.Children.Add(Line(reason, small: true));
                content = eventContent;
            }
            body.Children.Add(new Border { Child = content, BorderBrush = Ui.ThemeBrush(this, "VcBgSurfaceBrush"),
                BorderThickness = new(2, 0, 0, 0), Padding = new(8, 2, 0, 2) });
        }
        return body;
    }

    private Border TurnCard(AgentChatTurnRow row)
    {
        var turn = row.Turn;
        string IdFor(string action, string? target = null) => $"Chat.{turn.Id}.{action}.{target}";
        var card = Ui.Stack(6);
        card.Children.Add(Line($"{row.Title} · {row.State}", strong: true));
        var effectPaths = row.EffectCards.Select(effectCard => effectCard.Path).ToHashSet(StringComparer.Ordinal);
        foreach (var (index, change) in turn.Changes.Index())
        {
            if (change.Patch.Count > 0 && change.Patch.All(patch => effectPaths.Contains(patch.Path))) continue;
            var undone = change.State == AgentChangeState.Undone;
            var changeText = Line(undone ? $"– {change.Label}" : $"✓ {change.Label}", small: true);
            if (undone) changeText.TextDecorations = Windows.UI.Text.TextDecorations.Strikethrough;
            var label = ActionButton(change.Label, null, () => model.OpenChangeCard(new(turn, change), AgentChatViewModel.ChangeCardSource.Turn),
                $"Review {change.Label}", IdFor("change-review", change.Id));
            label.Content = changeText;
            var action = row.UndoActions[index + 1];
            var button = undone ? ActionButton("Redo", action.Reason, () => model.Redo(turn.Id, change.Id), $"Redo {change.Label}", IdFor("change-edit", change.Id))
                : ActionButton(action.Label, action.Reason, () => { if (action.Plan is { } plan) model.UndoReviewed(plan); }, $"{(action.Confirmed ? "Undo Both" : "Undo")} {change.Label}", IdFor("change-edit", change.Id));
            var changeRow = new Grid { ColumnSpacing = 6 };
            changeRow.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
            changeRow.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            changeRow.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            changeRow.Children.Add(label);
            var play = ActionButton("▶", row.PlaybackReason, () => model.Review(new(turn, change), true), $"Play {change.Label}", IdFor("change-play", change.Id));
            Grid.SetColumn(play, 1); changeRow.Children.Add(play);
            Grid.SetColumn(button, 2);
            changeRow.Children.Add(button);
            card.Children.Add(changeRow);
            if ((action.Reason ?? action.Explanation) is { } reason)
                card.Children.Add(Line(reason, small: true));
        }
        if (turn.Check is { } check)
            foreach (var line in check.Lines) card.Children.Add(DetailLine($"{(check.Ok ? "✓ Checked" : "Check")} · {line}", warning: !check.Ok));
        foreach (var offer in row.Offers)
        {
            card.Children.Add(ActionRow(offer.Label, offer.Reason, () => _ = model.BuyAsync(offer.Offer, lifetime), actionId: IdFor("offer", offer.Offer.Id)));
            if (offer.TopUpUSD is { } amount && offer.TopUpLabel is { } topUp)
                card.Children.Add(ActionRow(topUp, null, () => _ = model.ContinueOfferAsync(offer.Offer, amount, lifetime), actionId: IdFor("offer-top-up", offer.Offer.Id)));
        }
        if (row.Offers.Count > 0)
            card.Children.Add(DetailLine($"{row.Agent} offered this. It runs only if you click it."));
        var actions = Ui.Stack(4);
        if (turn.Changes.Count > 0) actions.Children.Add(ActionRow("▶ Play", row.TurnPlaybackReason, () => model.PlayTurn(turn), actionId: IdFor("play")));
        actions.Children.Add(ActionRow("Keep turn", row.EditReason ?? (turn.IsPending ? null : "This turn isn't pending."),
            () => model.Keep(turn.Id), actionId: IdFor("keep")));
        var undo = row.UndoActions[0];
        actions.Children.Add(ActionRow(undo.Label == "Undo" ? "Undo turn" : undo.Label, undo.Reason, () => { if (undo.Plan is { } plan) model.UndoReviewed(plan); }, undo.Explanation, IdFor("undo")));
        card.Children.Add(actions);
        if (row.ShowBulkActions)
        {
            card.Children.Add(ActionRow("Keep all turns", row.EditReason, model.KeepAll, actionId: IdFor("keep-all")));
            card.Children.Add(ActionRow("Undo all turns", row.EditReason, model.UndoAll, actionId: IdFor("undo-all")));
        }
        return new Border { Child = card, Padding = new(10), CornerRadius = new(8), Background = Ui.ThemeBrush(this, "VcBgSurfaceBrush") };
    }

    private static FrameworkElement Fold(string label, string id, HashSet<string> state, Func<UIElement> content)
    {
        var expander = new Expander { Header = label, IsExpanded = state.Contains(id), HorizontalAlignment = HorizontalAlignment.Stretch };
        if (expander.IsExpanded) expander.Content = content();
        expander.Expanding += (_, _) => { state.Add(id); expander.Content ??= content(); };
        expander.Collapsed += (_, _) => state.Remove(id);
        return expander;
    }

    private StackPanel StepLines(IEnumerable<AgentStep> steps)
    {
        var lines = Ui.Stack(3);
        foreach (var step in steps) lines.Children.Add(DetailLine($"{(step.Ok ? "✓" : "✗")} {step.Tool} · {step.Digest}", warning: !step.Ok));
        return lines;
    }

    private TextBlock DetailLine(string text, bool warning = false)
    {
        var line = Line(text, small: true);
        line.Foreground = Ui.ThemeBrush(this, warning ? "VcStatusWarningBrush" : "VcTextSecondaryBrush");
        return line;
    }

    private static Button ActionButton(string label, string? reason, Action action, string? accessibleName = null, string? actionId = null)
    {
        var button = Ui.Button(label, action);
        button.Content = Line(label);
        button.IsEnabled = reason is null;
        if (accessibleName is not null) AutomationProperties.SetName(button, accessibleName);
        if (actionId is not null) AutomationProperties.SetAutomationId(button, actionId);
        if (reason is not null) AutomationProperties.SetHelpText(button, reason);
        return button;
    }

    private Border EffectCard(AgentEffectCard card, int effectIndex, AgentChatTurnRow row)
    {
        var panel = Ui.Stack(5);
        var isAdjusting = row.AdjustingEffectPath == card.Path && card.ActionReason is null;
        var range = $"{EffectTime(card.Start)}–{EffectTime(card.End)}";
        panel.Children.Add(Line($"{card.Title} · {card.State}", strong: true));
        panel.Children.Add(Line(range, small: true));
        panel.Children.Add(Line(EffectDetail(card, range), small: true));
        if (StyleKit.EffectPart(card) is not null)
        {
            var saveReason = model.StyleKitSaveReason(card);
            var feedback = Line(saveReason ?? "", small: true);
            var saveButton = ActionButton("Save this to my style", saveReason,
                () => feedback.Text = model.SaveToStyleKit(card), "Save this to my style");
            void RefreshSaveReason(string? kitId)
            {
                if (kitId is not null && kitId != model.CurrentStyleKitId) return;
                var reason = model.StyleKitSaveReason(card);
                if (reason == saveReason) return;
                saveReason = reason;
                saveButton.IsEnabled = reason is null;
                AutomationProperties.SetHelpText(saveButton, reason ?? "");
                feedback.Text = reason ?? "";
            }
            saveButton.Loaded += (_, _) =>
            {
                StyleKitSettingsModel.KitDeleted += RefreshSaveReason;
                RefreshSaveReason(null);
            };
            saveButton.Unloaded += (_, _) => StyleKitSettingsModel.KitDeleted -= RefreshSaveReason;
            panel.Children.Add(saveButton);
            panel.Children.Add(feedback);
        }
        var retargeted = row.RetargetedEffectPaths.Contains(card.Path);
        if (card.Effect is { Kind: "blur" or "pixelate" } tracked)
        {
            var chosen = isAdjusting && tracked.Rect is { } rect && (tracked.Tracking == "face" || !retargeted)
                ? row.AdjustingEffectFaces.FirstOrDefault(face => SameFaceRect(face.Rect, rect)) : null;
            var targetLabel = chosen is not null
                ? "the " + FaceName(row.AdjustingEffectFaces, chosen).ToLowerInvariant()
                : tracked.Tracking == "face" ? "a face" : "a box";
            var prefix = retargeted ? $"Target: {targetLabel} ·" : $"Claude chose {targetLabel} ·";
            var choiceRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            choiceRow.Children.Add(Line(prefix, small: true));
            var changeReason = model.EffectAdjustmentReason(card);
            var change = new HyperlinkButton { Content = "Change Claude’s choice", Padding = new(0), FontSize = 12, IsEnabled = changeReason is null };
            change.Click += (_, _) => model.BeginEffectAdjustment(card);
            AutomationProperties.SetHelpText(change, changeReason ?? "Choose a detected face or a free box.");
            choiceRow.Children.Add(change);
            panel.Children.Add(choiceRow);
        }
        var reason = model.EffectEditReason(card);
        var adjustReason = model.EffectAdjustmentReason(card);
        var playReason = model.EffectPlayReason(card);
        var keepReason = reason ?? (card.State == AgentEffectCardState.Kept ? "This effect is already kept." : null);
        var undoReason = row.EffectUndoReasons[effectIndex];
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        string IdFor(string action) => $"AgentEffect-{card.TurnId}-{card.Path}-{action}";
        actions.Children.Add(ActionButton("▶ Play", playReason, () => model.PlayEffect(card), $"Play {card.Title}", IdFor("play")));
        actions.Children.Add(ActionButton("Keep", keepReason, () => model.KeepEffect(card), actionId: IdFor("keep")));
        actions.Children.Add(ActionButton("Undo", undoReason, () => model.UndoEffect(card), actionId: IdFor("undo")));
        actions.Children.Add(ActionButton(isAdjusting ? "Done" : "Adjust", isAdjusting ? null : adjustReason, () =>
        {
            if (isAdjusting) model.EndEffectAdjustment();
            else model.BeginEffectAdjustment(card);
        }, isAdjusting ? $"Done adjusting {card.Title}" : $"Adjust {card.Title}", IdFor("adjust")));
        panel.Children.Add(actions);
        foreach (var blocked in new[] { playReason, keepReason, undoReason, isAdjusting ? null : adjustReason }
            .OfType<string>().Where(line => line != card.ActionReason).Distinct())
            panel.Children.Add(DetailLine(blocked));
        if (isAdjusting && row.EditReason is null) panel.Children.Add(EffectAdjuster(card, row.AdjustingEffectFaces, retargeted, row.EffectTrackingProgress));
        else if (card.Motion is not null) panel.Children.Add(MotionHandoffLink(card));
        return new Border { Child = panel, Padding = new(10), CornerRadius = new(8), Background = Ui.ThemeBrush(this, "VcBgSurfaceBrush") };
    }

    private FrameworkElement EffectAdjuster(AgentEffectCard card, IReadOnlyList<AskClaudeDetection> faces, bool retargeted, string? trackingProgress)
    {
        var box = Ui.Stack(6);
        string IdFor(string control) => $"AgentEffect-{card.TurnId}-{card.Path}-{control}";
        if (card.Motion is not null)
        {
            box.Children.Add(Line("Zoom timing is edited on the timeline.", small: true));
            box.Children.Add(MotionHandoffLink(card));
            return new Border { Child = box, Padding = new(8), CornerRadius = new(6), Background = Ui.ThemeBrush(this, "VcBgElevatedBrush") };
        }
        if (card.Effect is not { } effect) return box;
        if (effect.Kind is "blur" or "pixelate")
        {
            var labels = new List<string> { "Free box" };
            var ids = new List<string?> { null };
            foreach (var face in faces) { labels.Add(FaceName(faces, face)); ids.Add(face.Label); }
            var selected = effect.Rect is { } rect && (effect.Tracking == "face" || !retargeted)
                ? faces.Index().FirstOrDefault(item => SameFaceRect(item.Item.Rect, rect)).Index + (faces.Any(face => SameFaceRect(face.Rect, rect)) ? 1 : 0) : 0;
            var target = Ui.Choice("Target", labels, selected);
            target.SelectionChanged += (_, _) =>
            {
                if (target.SelectedIndex >= 0 && target.SelectedIndex < ids.Count && target.SelectedIndex != selected)
                    _ = model.ChooseEffectTargetAsync(ids[target.SelectedIndex], lifetime);
            };
            box.Children.Add(target);
        }
        box.Children.Add(EffectNudge("Start", effect.Start, steps => model.NudgeEffectBoundary(true, steps), IdFor("start")));
        if (effect.Kind != "sound")
            box.Children.Add(EffectNudge("End", effect.End, steps => model.NudgeEffectBoundary(false, steps), IdFor("end")));
        if (effect.Kind is "title" or "lowerThird")
        {
            var current = effect.Text ?? "";
            var textRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            var input = new TextBox { Text = current, MaxLength = ClipHookTitle.MaximumTitleScalars, MinWidth = 140 };
            AutomationProperties.SetName(input, "Overlay text");
            var apply = Ui.Button("Apply", () => model.ApplyEffectText(input.Text));
            AutomationProperties.SetAutomationId(apply, IdFor("text-apply"));
            void RefreshApply()
            {
                var trimmed = AskClaudeValidator.Scalars(input.Text.Trim(), ClipHookTitle.MaximumTitleScalars);
                apply.IsEnabled = trimmed.Length > 0 && trimmed != current;
                AutomationProperties.SetHelpText(apply, apply.IsEnabled ? "" : "Enter new overlay text to apply.");
            }
            RefreshApply();
            input.TextChanged += (_, _) => RefreshApply();
            input.KeyDown += (_, args) =>
            {
                if (args.Key != Windows.System.VirtualKey.Enter) return;
                args.Handled = true;
                model.ApplyEffectText(input.Text);
            };
            textRow.Children.Add(input);
            textRow.Children.Add(apply);
            box.Children.Add(textRow);
        }
        if (effect.UsesPosition)
        {
            var options = AgentChatViewModel.EffectPositions(effect.Kind);
            var current = Math.Max(0, Array.IndexOf(options, effect.Position));
            var choice = Ui.Choice("Position", options.Select(AgentChatViewModel.EffectPositionName), current);
            choice.SelectionChanged += (_, _) =>
            {
                if (choice.SelectedIndex >= 0 && options[choice.SelectedIndex] != effect.Position)
                    model.SetEffectPlacement(options[choice.SelectedIndex]);
            };
            box.Children.Add(choice);
        }
        if (effect.Kind == "sticker")
        {
            var scale = effect.Scale ?? 1;
            var size = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            size.Children.Add(Line($"Size {Math.Round(scale * 100)}%", small: true));
            size.Children.Add(ActionButton("−", scale <= 0.5 ? "Minimum emoji size (50%)." : null, () => model.SetEffectEmojiSize(scale - 0.25), "Smaller emoji", IdFor("size-down")));
            size.Children.Add(ActionButton("+", scale >= 3.0 ? "Maximum emoji size (300%)." : null, () => model.SetEffectEmojiSize(scale + 0.25), "Bigger emoji", IdFor("size-up")));
            box.Children.Add(size);
        }
        if (effect.UsesRect)
        {
            var nudges = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2 };
            nudges.Children.Add(Line("Box", small: true));
            nudges.Children.Add(ActionButton("←", null, () => model.MoveEffectBox(-0.02, 0), "Move the box left", IdFor("box-left")));
            nudges.Children.Add(ActionButton("→", null, () => model.MoveEffectBox(0.02, 0), "Move the box right", IdFor("box-right")));
            nudges.Children.Add(ActionButton("↑", null, () => model.MoveEffectBox(0, -0.02), "Move the box up", IdFor("box-up")));
            nudges.Children.Add(ActionButton("↓", null, () => model.MoveEffectBox(0, 0.02), "Move the box down", IdFor("box-down")));
            nudges.Children.Add(ActionButton("−", null, () => model.MoveEffectBox(0, 0, 0.9), "Make the box smaller", IdFor("box-smaller")));
            nudges.Children.Add(ActionButton("+", null, () => model.MoveEffectBox(0, 0, 1.1), "Make the box bigger", IdFor("box-bigger")));
            box.Children.Add(nudges);
            box.Children.Add(Line("Drag the box to move it, or drag a corner to resize.", small: true));
        }
        if (effect.Kind is "blur" or "pixelate")
        {
            string[] modes = ["none", "face", "saliency"];
            var follow = Ui.Choice("Follow", ["Hold still", "A face", "The moving subject"], Math.Max(0, Array.IndexOf(modes, effect.Tracking)));
            follow.SelectionChanged += (_, _) =>
            {
                if (follow.SelectedIndex >= 0 && modes[follow.SelectedIndex] != effect.Tracking)
                    _ = model.SetEffectTrackingAsync(modes[follow.SelectedIndex], lifetime);
            };
            box.Children.Add(follow);
            if (trackingProgress is { Length: > 0 })
            {
                var progress = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                progress.Children.Add(new ProgressRing { IsActive = true, Width = 14, Height = 14 });
                progress.Children.Add(DetailLine(trackingProgress));
                box.Children.Add(progress);
            }
            if (EditorViewModel.AskClaudeFollowNote(effect) is { } note) box.Children.Add(Line(note, small: true));
        }
        if (effect.Kind == "sound" && effect.Sound is { } sound)
        {
            var ids = new List<string>();
            var names = new List<string>();
            if (string.IsNullOrEmpty(sound.Id)) { ids.Add(""); names.Add(sound.Title ?? "Sound"); }
            foreach (var id in new[] { "whoosh", "pop", "ding" }) { ids.Add(id); names.Add(char.ToUpperInvariant(id[0]) + id[1..]); }
            var current = Math.Max(0, ids.IndexOf(sound.Id ?? ""));
            var picker = Ui.Choice("Sound", names, current);
            picker.SelectionChanged += (_, _) =>
            {
                if (picker.SelectedIndex >= 0 && ids[picker.SelectedIndex] is { Length: > 0 } picked && picked != sound.Id)
                    model.ChooseBundledEffectSound(picked);
            };
            box.Children.Add(picker);
            box.Children.Add(Line("The end follows the sound’s duration.", small: true));
        }
        AutomationProperties.SetName(box, "Adjust " + card.Title);
        return new Border { Child = box, Padding = new(8), CornerRadius = new(6), Background = Ui.ThemeBrush(this, "VcBgElevatedBrush") };
    }

    private HyperlinkButton MotionHandoffLink(AgentEffectCard card)
    {
        var reason = model.EffectAdjustmentReason(card);
        var link = new HyperlinkButton { Content = "Edit the zoom in Motion ↗", Padding = new(0), FontSize = 12, IsEnabled = reason is null };
        link.Click += (_, _) => model.EditEffectZoom(card);
        AutomationProperties.SetHelpText(link, reason ?? "Select this zoom cue on the timeline.");
        return link;
    }

    private static StackPanel EffectNudge(string title, double value, Action<int> step, string idPrefix)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        row.Children.Add(new TextBlock { Text = title, Width = 44, VerticalAlignment = VerticalAlignment.Center });
        row.Children.Add(new TextBlock { Text = value.ToString("0.00", CultureInfo.InvariantCulture) + " s", Width = 60, VerticalAlignment = VerticalAlignment.Center });
        row.Children.Add(ActionButton("−", null, () => step(-1), $"{title} earlier by a tenth of a second", idPrefix + "-earlier"));
        row.Children.Add(ActionButton("+", null, () => step(1), $"{title} later by a tenth of a second", idPrefix + "-later"));
        return row;
    }

    private static string FaceName(IReadOnlyList<AskClaudeDetection> faces, AskClaudeDetection face)
    {
        var index = faces.Index().FirstOrDefault(item => item.Item == face).Index;
        return faces.Count switch
        {
            1 => "Face",
            2 => index == 0 ? "Left face" : "Right face",
            _ => $"Face {index + 1}"
        };
    }

    private static bool SameFaceRect(ClipEffectRect a, ClipEffectRect b) =>
        Math.Abs(a.X - b.X) < 0.02 && Math.Abs(a.Y - b.Y) < 0.02 &&
        Math.Abs(a.Width - b.Width) < 0.02 && Math.Abs(a.Height - b.Height) < 0.02;

    private static string EffectTime(double seconds)
    {
        var tenths = (int)Math.Round(Math.Max(0, double.IsFinite(seconds) ? seconds : 0) * 10, MidpointRounding.AwayFromZero);
        return FormattableString.Invariant($"{tenths / 600}:{(tenths / 10) % 60:00}.{tenths % 10}");
    }

    private static string EffectDetail(AgentEffectCard card, string range)
    {
        if (card.State == AgentEffectCardState.Undone) return "Removed from this turn. Use Edit › Redo to bring it back.";
        if (card.ActionReason is null && card.CatalogueLook is { } look) return $"{look.Id} · {look.Amount}%";
        if (card.ActionReason is { } reason) return reason;
        if (card.Effect is { } effect)
        {
            if (effect.Kind is "blur" or "pixelate")
                return effect.Tracking switch
                {
                    "face" => $"Tracks the face across {range}",
                    "saliency" => $"Tracks the moving subject across {range}",
                    _ => $"Holds the box still across {range}"
                };
            if (effect.Text is { } text && effect.Position is { } pos)
                return $"{text} · {AgentChatViewModel.EffectPositionName(pos)}";
            if (effect.Sound is { } sound)
                return $"{sound.Title ?? "Sound"} · {(sound.Source == "bundled" ? "Bundled sound" : "Sound")}";
        }
        return card.Motion is null ? "Overlays the selected range" : "Pushes in on the selected range";
    }

    private Border ClipCard(AgentChatClipCard clip, string turnId)
    {
        var card = Ui.Stack(6);
        var title = Line(clip.Title, strong: true);
        AutomationProperties.SetName(title, clip.SpokenLabel);
        card.Children.Add(title);
        card.Children.Add(Line(clip.Meta, small: true));
        if (clip.Verdict is { } verdict) card.Children.Add(Line(verdict, small: true));
        string IdFor(string action) => $"{turnId}-clip-{clip.Id}-{action}";
        if (clip.Outline.Count > 0)
        {
            card.Children.Add(Fold("Story outline", IdFor("outline"), expandedClipOutlines, () =>
            {
                var outline = Ui.Stack(3);
                foreach (var line in clip.Outline) outline.Children.Add(Line(line, small: true));
                return outline;
            }));
        }
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        actions.Children.Add(ActionButton("Keep", clip.KeepReason, () => model.KeepClip(clip.Id), actionId: IdFor("keep")));
        actions.Children.Add(ActionButton("Undo", clip.UndoReason, () => model.UndoClip(clip.Id), actionId: IdFor("undo")));
        actions.Children.Add(ActionButton("▶ Play", clip.PlayReason, () => model.PlayClip(clip.Id), actionId: IdFor("play")));
        card.Children.Add(actions);
        card.Children.Add(ActionButton("✦ Ask about this clip", clip.ActionReason, () => model.AskAboutClip(clip.Id), actionId: IdFor("ask")));
        foreach (var reason in new[] { clip.KeepReason, clip.UndoReason, clip.PlayReason, clip.ActionReason }.OfType<string>().Distinct())
            card.Children.Add(Line(reason, small: true));
        return new Border { Child = card, Padding = new(10), CornerRadius = new(8), Background = Ui.ThemeBrush(this, "VcBgSurfaceBrush") };
    }

    /// <summary>One quiet line under the turn (#113). It never blocks or asks; Review opens Settings → Learnings at the rule.</summary>
    /// <remarks>
    /// The text takes what the actions leave: it wraps to two lines and then trims, with the whole rule in its tooltip and name,
    /// so Review and Decline stay visible at the 420 px chat minimum.
    /// </remarks>
    private Grid LearningLine(AgentTurn turn, AgentLearningLine line)
    {
        var grid = new Grid { ColumnSpacing = 8 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8, VerticalAlignment = VerticalAlignment.Top };
        Grid.SetColumn(actions, 1);
        var prefix = $"Chat.{turn.Id}.learning";
        if (line.ShowsDeclined)
        {
            grid.Children.Add(Line("Declined.", small: true));
            actions.Children.Add(ActionButton("Undo", line.Checking, () => model.UndoDeclineLearning(line.Id), $"Undo decline for {line.Skill}", $"{prefix}-undo"));
            grid.Children.Add(actions);
            return grid;
        }
        var text = Line(line.Text, small: true);
        text.TextWrapping = TextWrapping.Wrap;
        text.MaxLines = 2;
        text.TextTrimming = TextTrimming.CharacterEllipsis;
        ToolTipService.SetToolTip(text, line.ToolTip);
        AutomationProperties.SetName(text, line.AccessibleName);
        grid.Children.Add(text);
        actions.Children.Add(ActionButton("Review", null, () => model.OpenLearning(line.Id), $"Review the rule for {line.Skill}", $"{prefix}-review"));
        if (line.State != LearningState.Approved)
            actions.Children.Add(ActionButton("Decline", line.Checking, () => model.DeclineLearning(line.Id), $"Decline the rule for {line.Skill}", $"{prefix}-decline"));
        grid.Children.Add(actions);
        return grid;
    }

    private StackPanel SkillDraftActions(AgentTurn turn, AgentSkillDraftRow skill)
    {
        var panel = new StackPanel { Spacing = 5 };
        var prefix = $"Chat.{turn.Id}.skill";
        if (skill is { Allow: { } allow, Offer: { } offer })
            panel.Children.Add(ActionButton($"Allow {allow} for This Thread", null, () => model.AllowPriced(offer, turn.Id),
                actionId: $"{prefix}-allow"));
        if (skill.AllowReason is { } refusedWhy) panel.Children.Add(Line(refusedWhy, small: true));
        panel.Children.Add(ActionRow("Save as skill", skill.Reason, () => _ = model.PrepareSkillAsync(turn, lifetime), actionId: prefix));
        if (skill.Busy) panel.Children.Add(Line("Drafting skill…", small: true));
        if (skill.Price is { } price)
        {
            panel.Children.Add(Line("Billed to your key. Review the draft before saving it.", small: true));
            var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            var amount = price.ToString("0.00", System.Globalization.CultureInfo.InvariantCulture);
            buttons.Children.Add(ActionRow($"Draft skill · up to ${amount}", skill.PriceReason, () => _ = model.ConfirmSkillAsync(lifetime), actionId: $"{prefix}-confirm"));
            buttons.Children.Add(ActionButton("Not now", null, model.CancelSkillQuote, actionId: $"{prefix}-cancel"));
            panel.Children.Add(buttons);
        }
        if (skill.Error is { } error) panel.Children.Add(Line(error, small: true));
        return panel;
    }

    private static StackPanel ActionRow(string label, string? reason, Action action, string? explanation = null, string? actionId = null, string? accessibleName = null)
    {
        var row = Ui.Stack(2);
        row.Children.Add(ActionButton(label, reason, action, accessibleName: accessibleName, actionId: actionId));
        if ((reason ?? explanation) is { } line) row.Children.Add(Line(line, small: true));
        return row;
    }

    private static TextBlock Line(string text, bool strong = false, bool small = false)
    {
        var line = strong ? Ui.Text(text, "BodyStrongTextBlockStyle") : Ui.Text(text);
        line.TextWrapping = TextWrapping.Wrap;
        if (small) line.FontSize = 12;
        return line;
    }
}
