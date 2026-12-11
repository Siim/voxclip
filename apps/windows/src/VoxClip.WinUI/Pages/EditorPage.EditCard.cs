using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using VoxClip.App.Controls;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using Windows.System;

namespace VoxClip.App.Pages;

public sealed partial class EditorPage
{
    private void RefreshChangeCard(AgentChatViewModel chat)
    {
        if (chat.OpenChange is not { } row)
        {
            if (ChangeCardHost.Child is not null) Timeline.FocusProposal(null);
            ChangeCardHost.Visibility = Visibility.Collapsed;
            ChangeCardHost.Child = null;
            return;
        }
        var alternates = row.Change.Alternates;
        var hasAlternates = alternates is { Count: > 1 };
        var activeAlt = chat.ActiveAlternate(row);
        var activeId = activeAlt?.Id;
        var (time, marker) = chat.ReviewRowDetails(row);
        string title;
        if (hasAlternates)
        {
            title = $"{time} {row.Change.Label} · {alternates!.Count} versions";
        }
        else
        {
            var isCut = row.Change.Patch.Any(patch => patch.Path == "/edits/cutWordIds");
            title = $"{time} {(isCut ? "Cut" : row.Change.Label)}";
            if (marker.EndsWith(" s", StringComparison.Ordinal)) title += $" · {marker}";
            var clips = ViewModel.Project.Edits.Clips;
            var ordinal = clips.ToList().FindIndex(clip => clip.Id == ViewModel.Project.Edits.ActiveClipId);
            if (ordinal >= 0) title += $" · Clip {ordinal + 1}";
        }
        if (row.DisplayState == AgentReviewState.Revising) title += " · Revising…";
        if (row.Change.ReviewVersion > 1) title += $" · v{row.Change.ReviewVersion}";
        var layout = new StackPanel { Spacing = 3 };
        var focused = FocusManager.GetFocusedElement(XamlRoot) as Button;
        var focusedName = focused is not null && InputState.DescendsFrom(focused, ChangeCardHost) ? AutomationProperties.GetAutomationId(focused) : null;
        var buttons = new List<Button>();
        var header = new Grid { ColumnSpacing = 8 };
        header.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var heading = new TextBlock { Text = title, FontSize = 13, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis };
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
        header.Children.Add(heading);
        var versionWait = chat.VersionWaitReason(row);
        if (hasAlternates)
        {
            var pills = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            foreach (var alt in alternates!)
            {
                var selected = alt.Id == activeId;
                var spoken = AgentChatViewModel.VersionSpoken(alt, alternates.Count);
                var pill = CardButton($"Version.{alt.Id}", alt.Id, spoken, versionWait, () => chat.SelectChangeAlternate(row, alt.Id));
                pill.CornerRadius = new(12);
                pill.Padding = new(8, 2, 8, 2);
                pill.FontWeight = selected ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal;
                if (selected) pill.Background = Ui.ThemeBrush(this, "VcBgElevatedBrush");
                ToolTipService.SetToolTip(pill, versionWait ?? $"Version {alt.Id} of {alternates.Count}");
                pills.Children.Add(pill);
            }
            Grid.SetColumn(pills, 1);
            header.Children.Add(pills);
        }
        else
        {
            var hint = new TextBlock { Text = "↑ ↓ step · Esc closes", FontSize = 12, Foreground = Ui.ThemeBrush(this, "VcTextSecondaryBrush") };
            Grid.SetColumn(hint, 1);
            header.Children.Add(hint);
        }
        layout.Children.Add(header);
        if (hasAlternates)
        {
            foreach (var alt in alternates!)
            {
                var selected = alt.Id == activeId;
                var spoken = AgentChatViewModel.VersionSpoken(alt, alternates.Count);
                var linePanel = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                var letter = new TextBlock { Text = alt.Id, FontSize = 12, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, Width = 14 };
                var label = new TextBlock { Text = alt.Label, FontSize = 12, TextWrapping = TextWrapping.Wrap, MaxLines = 2, TextTrimming = TextTrimming.CharacterEllipsis };
                if (!selected)
                {
                    var secondary = Ui.ThemeBrush(this, "VcTextSecondaryBrush");
                    letter.Foreground = secondary;
                    label.Foreground = secondary;
                }
                linePanel.Children.Add(letter);
                linePanel.Children.Add(label);
                var versionRow = new Button
                {
                    Content = linePanel,
                    HorizontalAlignment = HorizontalAlignment.Stretch,
                    HorizontalContentAlignment = HorizontalAlignment.Left,
                    Padding = new(4, 2, 4, 2),
                    IsEnabled = versionWait is null,
                };
                if (selected) versionRow.Background = Ui.ThemeBrush(this, "VcBgElevatedBrush");
                AutomationProperties.SetAutomationId(versionRow, $"Chat.ChangeCard.VersionRow.{alt.Id}");
                AutomationProperties.SetName(versionRow, spoken);
                versionRow.Click += (_, _) => chat.SelectChangeAlternate(row, alt.Id);
                buttons.Add(versionRow);
                layout.Children.Add(versionRow);
            }
            if (versionWait is not null)
            {
                var wait = new TextBlock { Text = versionWait, FontSize = 12, TextWrapping = TextWrapping.Wrap, Foreground = Ui.ThemeBrush(this, "VcTextSecondaryBrush") };
                AutomationProperties.SetAutomationId(wait, "Chat.ChangeCard.VersionWait");
                layout.Children.Add(wait);
            }
            if (chat.ShowingAlternateOfferRow(row) is { } offerRow)
            {
                var offerActions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                offerActions.Children.Add(CardButton("GenerateToHear", offerRow.Label, offerRow.Label, offerRow.Reason,
                    () => _ = chat.BuyAsync(offerRow.Offer, lifetime.Token)));
                if (offerRow.TopUpLabel is { } topUp && offerRow.TopUpUSD is { } amount)
                    offerActions.Children.Add(CardButton("GenerateToHearTopUp", topUp, topUp, null,
                        () => _ = chat.ContinueOfferAsync(offerRow.Offer, amount, lifetime.Token)));
                layout.Children.Add(offerActions);
                if (offerRow.Reason is not null)
                    layout.Children.Add(new TextBlock { Text = offerRow.Reason, FontSize = 12, TextWrapping = TextWrapping.Wrap, Foreground = Ui.ThemeBrush(this, "VcTextSecondaryBrush") });
            }
        }
        else
        {
            var context = AgentChangeContext.Build(row.Change, ViewModel.Project);
            layout.Children.Add(ContextLine("Before", context.Before));
            layout.Children.Add(ContextLine("After", context.After));
        }
        var check = hasAlternates ? (activeAlt?.Check ?? row.Change.Check) : row.Change.Check;
        if (check is not null)
            layout.Children.Add(new TextBlock { Text = $"Review: {check}", FontSize = 12, TextWrapping = TextWrapping.Wrap, Foreground = Ui.ThemeBrush(this, "VcStatusWarningBrush") });

        var controls = new Grid { ColumnSpacing = 6 };
        controls.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        controls.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var before = chat.ChangeShowingBefore;
        var compareReason = chat.ChangeCompareReason(row);
        var compare = CardButton("Compare", "Before · After  \\",
            $"Before and After, {(before ? "Before" : "After")} selected, backslash", compareReason, () => chat.CompareChangeCard(row));
        var sides = new TextBlock();
        sides.Inlines.Add(new Run { Text = "Before", FontWeight = before ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal });
        sides.Inlines.Add(new Run { Text = " · " });
        sides.Inlines.Add(new Run { Text = "After", FontWeight = before ? Microsoft.UI.Text.FontWeights.Normal : Microsoft.UI.Text.FontWeights.SemiBold });
        sides.Inlines.Add(new Run { Text = "   \\" });
        compare.Content = sides;
        compare.CornerRadius = new(12);
        compare.HorizontalAlignment = HorizontalAlignment.Left;
        var leftControls = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        leftControls.Children.Add(compare);
        if (hasAlternates)
        {
            var nextVersion = CardButton("NextVersion", "Tab  next version", "Next version, Tab", null, () => chat.CycleChangeAlternate(row));
            ToolTipService.SetToolTip(nextVersion, "Switch to the next version (Tab)");
            leftControls.Children.Add(nextVersion);
        }
        controls.Children.Add(leftControls);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var undo = chat.UndoAction(row.Entry.Turn.Id, row.Change.Id);
        actions.Children.Add(CardButton("Revise", "Revise  R", "Revise, R", chat.ReviseCardReason(row), () => chat.ReviseChangeCard(row)));
        actions.Children.Add(CardButton("Undo", "Undo  X", "Undo, X", undo.Reason, () => chat.UndoChangeCard(row)));
        actions.Children.Add(CardButton("Keep", chat.KeepCardTitle(row), chat.KeepCardSpoken(row), chat.KeepCardReason(row), () => chat.KeepChangeCard(row)));
        Grid.SetColumn(actions, 1);
        controls.Children.Add(actions);
        layout.Children.Add(controls);
        var disabled = new[] { compareReason, chat.ReviseCardReason(row), undo.Reason, chat.KeepCardReason(row) }
            .OfType<string>().Distinct().ToArray();
        if (disabled.Length > 0) layout.Children.Add(new TextBlock { Text = string.Join(" · ", disabled), FontSize = 12,
            TextWrapping = TextWrapping.Wrap, Foreground = Ui.ThemeBrush(this, "VcTextSecondaryBrush") });
        if (chat.ChangeUndoConfirmation is { } plan)
        {
            var displayed = new AgentChatViewModel.ReviewUndo("Undo Both", null, plan);
            layout.Children.Add(new TextBlock { Text = displayed.Explanation ?? "Undo also restores later edits.", FontSize = 12, TextWrapping = TextWrapping.Wrap });
            var confirmation = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            confirmation.Children.Add(CardButton("UndoBoth", "Undo Both", "Undo Both", chat.EditReason, () => chat.ResolveChangeUndo(true)));
            confirmation.Children.Add(CardButton("Cancel", "Cancel", "Cancel undo", null, () => chat.ResolveChangeUndo(false)));
            layout.Children.Add(confirmation);
        }
        ChangeCardHost.Child = layout;
        ChangeCardHost.Visibility = Visibility.Visible;
        if (buttons.FirstOrDefault(button => AutomationProperties.GetAutomationId(button) == focusedName) is { IsEnabled: true } next)
            next.Focus(FocusState.Programmatic);

        Button CardButton(string id, string label, string spoken, string? reason, Action action)
        {
            var button = new Button { Content = label, IsEnabled = reason is null, FontSize = 12, Padding = new(8, 3, 8, 3) };
            AutomationProperties.SetAutomationId(button, $"Chat.ChangeCard.{id}");
            AutomationProperties.SetName(button, spoken);
            AutomationProperties.SetHelpText(button, reason ?? spoken);
            ToolTipService.SetToolTip(button, reason ?? spoken);
            button.Click += (_, _) => action();
            buttons.Add(button);
            return button;
        }
    }

    private TextBlock ContextLine(string label, IReadOnlyList<AgentChangeContext.Segment> segments)
    {
        var line = new TextBlock { FontSize = 12, TextWrapping = TextWrapping.Wrap, MaxLines = 2, TextTrimming = TextTrimming.CharacterEllipsis };
        line.Inlines.Add(new Run { Text = $"{label}:", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        if (segments.Count == 0) line.Inlines.Add(new Run { Text = " —" });
        foreach (var segment in segments)
        {
            var run = new Run { Text = $" {segment.Text}" };
            if (segment.Mark == AgentChangeContext.Mark.Removed) run.Foreground = Ui.ThemeBrush(this, "VcStatusDangerForegroundBrush");
            line.Inlines.Add(run);
        }
        AutomationProperties.SetName(line, $"{label}: " + string.Join(" ", segments.Select(segment => segment.Mark switch
        {
            AgentChangeContext.Mark.Removed => $"removed {segment.Text}", AgentChangeContext.Mark.Added => $"added {segment.Text}", _ => segment.Text,
        })));
        return line;
    }

    private void ChangeCardPreviewKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (!ready || args.Handled || args.Key != VirtualKey.Tab || ViewModel.NotesMode is not null || Timeline.ItemBarHasFocus()) return;
        if (ChangeCardKey(args)) args.Handled = true;
    }

    private bool ChangeCardKey(KeyRoutedEventArgs args)
    {
        if (agentChat is not { OpenChange: not null } chat || InputState.Down(VirtualKey.Control) || InputState.Down(VirtualKey.Shift) ||
            InputState.Down(VirtualKey.Menu) || InputState.Down(VirtualKey.LeftWindows) || InputState.Down(VirtualKey.RightWindows)) return false;
        var key = args.Key switch { VirtualKey.K => "k", VirtualKey.R => "r", VirtualKey.X => "x", Backslash => "\\",
            VirtualKey.Tab => "tab", VirtualKey.Up => "up", VirtualKey.Down => "down", VirtualKey.Escape => "escape", _ => null };
        var focused = XamlRoot is null ? null : FocusManager.GetFocusedElement(XamlRoot);
        var focusInCard = focused is DependencyObject element && InputState.DescendsFrom(element, ChangeCardHost);
        return key is not null && chat.HandleChangeKey(key, focused, args.KeyStatus.WasKeyDown, focusInCard);
    }

    private async Task PlayChangePreviewAsync(AgentProposalChange entry)
    {
        var request = ++reviewRequest;
        previewStop = null;
        if (media is null || RecordingPlaybackHold is not null) return;
        HidePicturePreview();
        await SourceTransportAsync(token => preview?.PauseAsync(token) ?? Task.CompletedTask);
        if (!ReviewPreviewIsLoaded()) await UpdatePreviewAsync();
        await SourceTransportAsync(async token =>
        {
            if (request != reviewRequest || preview is null || loadedSnapshot is null || !ReviewPreviewIsLoaded()) return;
            var timeline = loadedSnapshot.Timeline;
            var (start, end) = agentChat?.ChangePreviewSpan(entry, timeline, ViewModel.State?.ActiveClipId)
                ?? AgentChangeContext.PreviewSpan(entry.Change, ViewModel.Project, timeline, ViewModel.State?.ActiveClipId);
            if (end <= start) return;
            await preview.SeekAsync(start, true, token);
            if (request != reviewRequest) return;
            previewStop = (end, true);
            await preview.PlayAsync(token);
        });
    }
}
