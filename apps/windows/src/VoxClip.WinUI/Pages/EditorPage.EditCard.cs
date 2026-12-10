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
        var context = AgentChangeContext.Build(row.Change, ViewModel.Project);
        var (time, marker) = chat.ReviewRowDetails(row);
        var isCut = row.Change.Patch.Any(patch => patch.Path == "/edits/cutWordIds");
        var title = $"{time} {(isCut ? "Cut" : row.Change.Label)}";
        if (marker.EndsWith(" s", StringComparison.Ordinal)) title += $" · {marker}";
        var clips = ViewModel.Project.Edits.Clips;
        var ordinal = clips.ToList().FindIndex(clip => clip.Id == ViewModel.Project.Edits.ActiveClipId);
        if (ordinal >= 0) title += $" · Clip {ordinal + 1}";
        if (row.DisplayState == AgentReviewState.Revising) title += " · Revising…";
        if (row.Change.ReviewVersion > 1) title += $" · v{row.Change.ReviewVersion}";
        var layout = new StackPanel { Spacing = 3 };
        var header = new Grid { ColumnSpacing = 8 };
        header.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var heading = new TextBlock { Text = title, FontSize = 13, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis };
        AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level2);
        var hint = new TextBlock { Text = "↑ ↓ step · Esc closes", FontSize = 12, Foreground = Ui.ThemeBrush(this, "VcTextSecondaryBrush") };
        Grid.SetColumn(hint, 1);
        header.Children.Add(heading);
        header.Children.Add(hint);
        layout.Children.Add(header);
        layout.Children.Add(ContextLine("Before", context.Before));
        layout.Children.Add(ContextLine("After", context.After));
        if (row.Change.Check is { } check)
            layout.Children.Add(new TextBlock { Text = $"Review: {check}", FontSize = 12, TextWrapping = TextWrapping.Wrap, Foreground = Ui.ThemeBrush(this, "VcStatusWarningBrush") });

        var focused = FocusManager.GetFocusedElement(XamlRoot) as Button;
        var focusedName = focused is not null && InputState.DescendsFrom(focused, ChangeCardHost) ? AutomationProperties.GetAutomationId(focused) : null;
        var buttons = new List<Button>();
        var controls = new Grid { ColumnSpacing = 6 };
        controls.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        controls.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        var before = chat.ChangeShowingBefore;
        var compare = CardButton("Compare", "Before · After  \\",
            $"Before and After, {(before ? "Before" : "After")} selected, backslash", chat.ChangeCompareReason(row), () => chat.CompareChangeCard(row));
        var sides = new TextBlock();
        sides.Inlines.Add(new Run { Text = "Before", FontWeight = before ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal });
        sides.Inlines.Add(new Run { Text = " · " });
        sides.Inlines.Add(new Run { Text = "After", FontWeight = before ? Microsoft.UI.Text.FontWeights.Normal : Microsoft.UI.Text.FontWeights.SemiBold });
        sides.Inlines.Add(new Run { Text = "   \\" });
        compare.Content = sides;
        compare.CornerRadius = new(12);
        compare.HorizontalAlignment = HorizontalAlignment.Left;
        controls.Children.Add(compare);
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        var undo = chat.UndoAction(row.Entry.Turn.Id, row.Change.Id);
        actions.Children.Add(CardButton("Revise", "Revise  R", "Revise, R", chat.ReviseCardReason(row), () => chat.ReviseChangeCard(row)));
        actions.Children.Add(CardButton("Undo", "Undo  X", "Undo, X", undo.Reason, () => chat.UndoChangeCard(row)));
        actions.Children.Add(CardButton("Keep", "Keep  K", "Keep, K", chat.KeepCardReason(row), () => chat.KeepChangeCard(row)));
        Grid.SetColumn(actions, 1);
        controls.Children.Add(actions);
        layout.Children.Add(controls);
        var disabled = new[] { chat.ChangeCompareReason(row), chat.ReviseCardReason(row), undo.Reason, chat.KeepCardReason(row) }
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

    private bool ChangeCardKey(KeyRoutedEventArgs args)
    {
        if (agentChat is not { OpenChange: not null } chat || InputState.Down(VirtualKey.Control) || InputState.Down(VirtualKey.Shift) ||
            InputState.Down(VirtualKey.Menu) || InputState.Down(VirtualKey.LeftWindows) || InputState.Down(VirtualKey.RightWindows)) return false;
        var key = args.Key switch { VirtualKey.K => "k", VirtualKey.R => "r", VirtualKey.X => "x", Backslash => "\\",
            VirtualKey.Up => "up", VirtualKey.Down => "down", VirtualKey.Escape => "escape", _ => null };
        if (key is null || InputState.IsTextFocus(FocusManager.GetFocusedElement(XamlRoot))) return false;
        return args.KeyStatus.WasKeyDown && key is not ("up" or "down") || chat.HandleChangeKey(key);
    }

    private async Task PlayChangePreviewAsync(AgentProposalChange entry, AgentChangeContext context)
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
            var anchor = entry.Focus(ViewModel.Project).Ghost?.Source ?? entry.FirstSpeechSource(ViewModel.State) ?? ViewModel.SourceTime;
            var span = context.SourceSpan ?? (anchor, anchor);
            var start = Math.Max(0, timeline.MapTime(span.Item1) - AgentChangeContext.PreviewPadding);
            var end = Math.Min(timeline.Duration, timeline.MapTime(span.Item2) + AgentChangeContext.PreviewPadding);
            if (end <= start) return;
            await preview.SeekAsync(start, true, token);
            if (request != reviewRequest) return;
            previewStop = (end, true);
            await preview.PlayAsync(token);
        });
    }
}
