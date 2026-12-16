using System.Globalization;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using VoxClip.App.Controls;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using Windows.Foundation;
using Windows.System;

namespace VoxClip.App.Pages;

public sealed partial class EditorPage
{
    private ChangeCardView? changeCardView;

    private sealed class CardActionsPanel : Panel
    {
        internal double Spacing { get; init; } = 6;
        internal int TrailingStart { get; set; } = -1;

        protected override Size MeasureOverride(Size availableSize)
        {
            var items = new (double Width, double Height)[Children.Count];
            for (var i = 0; i < Children.Count; i++)
            {
                Children[i].Measure(new(availableSize.Width, double.PositiveInfinity));
                items[i] = (Children[i].DesiredSize.Width, Children[i].DesiredSize.Height);
            }
            var layout = ChangeCardPresentation.WrapControls(items, availableSize.Width, Spacing, TrailingStart);
            return new(layout.Width, layout.Height);
        }

        protected override Size ArrangeOverride(Size finalSize)
        {
            var items = new (double Width, double Height)[Children.Count];
            for (var i = 0; i < Children.Count; i++)
                items[i] = (Children[i].DesiredSize.Width, Children[i].DesiredSize.Height);
            var layout = ChangeCardPresentation.WrapControls(items, finalSize.Width, Spacing, TrailingStart);
            for (var i = 0; i < Children.Count; i++)
            {
                var rect = layout.Rects[i];
                Children[i].Arrange(new(rect.X, rect.Y, rect.Width, rect.Height));
            }
            return finalSize;
        }
    }

    private sealed class ChangeCardView
    {
        internal StackPanel Root { get; } = new() { Spacing = 3 };
        internal Dictionary<string, UIElement> Sections { get; } = new(StringComparer.Ordinal);
        internal Grid Header { get; }
        internal TextBlock Heading { get; }
        internal Button Close { get; } = new() { Content = "Close", MinHeight = 32 };
        internal VersionSelectionPanel VersionsPanel { get; } = new() { Spacing = 3 };
        internal Dictionary<string, UIElement> VersionRowParts { get; } = new(StringComparer.Ordinal);
        internal FlowPanel OfferActionsPanel { get; } = new() { Spacing = 6 };
        internal Dictionary<string, UIElement> OfferActionParts { get; } = new(StringComparer.Ordinal);
        internal TextBlock OfferNotice { get; } = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap };
        internal TextBlock BeforeText { get; } = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap };
        internal TextBlock AfterText { get; } = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap };
        internal TextBlock CheckText { get; } = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap };
        internal CardActionsPanel ControlsPanel { get; } = new() { Spacing = 6 };
        internal Dictionary<string, UIElement> ControlParts { get; } = new(StringComparer.Ordinal);
        internal TextBlock DisabledText { get; } = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap };
        internal TextBlock UndoExplanationText { get; } = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap };
        internal FlowPanel UndoButtonsPanel { get; } = new() { Spacing = 6 };
        internal Dictionary<string, UIElement> UndoButtonParts { get; } = new(StringComparer.Ordinal);
        internal Dictionary<string, Action> Actions { get; } = new(StringComparer.Ordinal);
        internal Dictionary<string, Button> ButtonsById { get; } = new(StringComparer.Ordinal);
        internal Dictionary<string, (TextBlock Letter, TextBlock Label)> VersionRowTexts { get; } = new(StringComparer.Ordinal);
        internal Run CompareBeforeRun { get; } = new() { Text = "Before" };
        internal Run CompareAfterRun { get; } = new() { Text = "After" };

        internal ChangeCardView()
        {
            Header = new Grid { ColumnSpacing = 8 };
            Header.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
            Header.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
            Heading = new TextBlock { FontSize = 13, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextWrapping = TextWrapping.Wrap };
            AutomationProperties.SetHeadingLevel(Heading, AutomationHeadingLevel.Level2);
            Header.Children.Add(Heading);
            Grid.SetColumn(Close, 1);
            Header.Children.Add(Close);
            Close.Click += (_, _) => Invoke("Close");
            AutomationProperties.SetName(VersionsPanel, "Versions");
            AutomationProperties.SetName(OfferActionsPanel, "Generate version");
        }

        internal void Invoke(string automationId)
        {
            if (Actions.TryGetValue(automationId, out var action)) action();
        }
    }

    private void RefreshChangeCard(AgentChatViewModel chat)
    {
        if (chatView?.ChangeCardHost is not { } ChangeCardHost) return;
        if (chat.OpenChange is not { } row)
        {
            if (ChangeCardHost.Child is not null) Timeline.FocusProposal(null);
            ChangeCardHost.Visibility = Visibility.Collapsed;
            ChangeCardHost.Child = null;
            changeCardView = null;
            return;
        }
        var card = changeCardView ??= new ChangeCardView();
        ChangeCardHost.Style = (Style)Application.Current.Resources["VcMarginCardStyle"];
        if (!ReferenceEquals(ChangeCardHost.Child, card.Root)) ChangeCardHost.Child = card.Root;
        ChangeCardHost.Visibility = Visibility.Visible;

        var focused = XamlRoot is null ? null : FocusManager.GetFocusedElement(XamlRoot) as DependencyObject;
        var focusedRaw = focused is not null && InputState.DescendsFrom(focused, ChangeCardHost)
            ? AutomationProperties.GetAutomationId(focused) : null;
        var focusedId = string.IsNullOrEmpty(focusedRaw) ? null : focusedRaw;

        var alternates = row.Change.Alternates;
        var altList = alternates ?? [];
        var hasAlternates = altList.Count > 1;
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

        title += $" · {AgentChatViewModel.StoredLabel(row)}";
        if (activeId is not null) title += $" · Selected {activeId}";
        var offer = chat.CardOffer(row);
        var context = chat.SelectedContext(row);
        var check = chat.CardCheckReason(row);
        var before = chat.ChangeShowingBefore;
        var compareReason = chat.ChangeCompareReason(row);
        var reviseReason = chat.ReviseCardReason(row);
        var undo = chat.UndoAction(row.Entry.Turn.Id, row.Change.Id);
        var keepReason = chat.KeepCardReason(row);
        var disabled = new[] { compareReason, reviseReason, undo.Reason, keepReason }
            .OfType<string>().Distinct().ToArray();
        var confirmation = chat.ChangeUndoConfirmation;

        card.ButtonsById.Clear();
        card.Actions.Clear();
        card.Actions["Close"] = chat.CloseChangeCard;
        var enabledById = new Dictionary<string, bool>(StringComparer.Ordinal);
        var pendingEnabled = new List<(Button Control, bool Enabled)>();

        card.Heading.Text = title;
        var secondaryBrush = Ui.ThemeBrush(this, "VcMarginMetaBrush");
        var aimBrush = Ui.ThemeBrush(this, "VcMarginAimBrush");
        var aimSurfaceBrush = Ui.ThemeBrush(this, "VcMarginAimSurfaceBrush");
        var edgeBrush = Ui.ThemeBrush(this, "VcMarginEdgeBrush");

        var sectionKeys = ChangeCardPresentation.SectionKeys(hasAlternates, check is not null,
            disabled.Length > 0, confirmation is not null, offer is not null);
        KeyedParts.Reconcile(card.Root.Children, card.Sections, sectionKeys, key => key switch
        {
            "header" => card.Header,
            "versions" => card.VersionsPanel,
            "offerActions" => card.OfferActionsPanel,
            "before" => card.BeforeText,
            "after" => card.AfterText,
            "check" => card.CheckText,
            "controls" => card.ControlsPanel,
            "disabled" => card.DisabledText,
            "undoExplanation" => card.UndoExplanationText,
            "undoButtons" => card.UndoButtonsPanel,
            _ => throw new InvalidOperationException($"Unknown change card section {key}"),
        }, (key, section) =>
        {
            switch (key)
            {
                case "versions":
                    var versionKeys = altList.Select(alt => alt.Id).ToArray();
                    KeyedParts.Reconcile(card.VersionsPanel.Children, card.VersionRowParts, versionKeys,
                        altId => CreateVersionRowButton(card, altId),
                        (altId, element) =>
                        {
                            var alt = altList.First(item => item.Id == altId);
                            var versionRow = (VersionOptionButton)element;
                            var selected = alt.Id == activeId;
                            var spoken = AgentChatViewModel.VersionSpoken(alt, altList.Count);
                            var automationId = ChangeCardPresentation.VersionRowAutomationId(alt.Id);
                            var (letter, label) = card.VersionRowTexts[alt.Id];
                            letter.Text = selected ? $"✓ {alt.Id}" : alt.Id;
                            label.Text = chat.VersionRowText(row, alt);
                            if (selected)
                            {
                                letter.Foreground = aimBrush;
                                label.Foreground = aimBrush;
                                versionRow.Background = aimSurfaceBrush;
                                versionRow.BorderBrush = edgeBrush;
                                versionRow.BorderThickness = new(1);
                            }
                            else
                            {
                                letter.Foreground = secondaryBrush;
                                label.Foreground = secondaryBrush;
                                versionRow.ClearValue(Control.BackgroundProperty);
                                versionRow.ClearValue(Control.BorderBrushProperty);
                                versionRow.BorderThickness = new(0);
                            }
                            RegisterButton(card, versionRow, automationId, spoken, null, spoken,
                                () => chat.SelectChangeAlternate(row, alt.Id), enabledById, pendingEnabled);
                        });
                    card.VersionsPanel.SelectOption(activeId);
                    break;
                case "offerActions":
                    var offerKeys = new List<string>();
                    if (offer!.Notice is { Length: > 0 }) offerKeys.Add("notice");
                    offerKeys.Add("generate");
                    if (offer.TopUpTitle is not null) offerKeys.Add("topUp");
                    KeyedParts.Reconcile(card.OfferActionsPanel.Children, card.OfferActionParts, offerKeys,
                        key => key == "notice" ? card.OfferNotice : CreateCardButton(card, key == "topUp"
                            ? ChangeCardPresentation.RaiseCapAutomationId : offer.Recovery
                            ? ChangeCardPresentation.PlacePaidAutomationId : ChangeCardPresentation.GenerateAutomationId),
                        (key, element) =>
                        {
                            if (key == "notice")
                            {
                                card.OfferNotice.Text = offer.Notice;
                                card.OfferNotice.Foreground = secondaryBrush;
                                return;
                            }
                            var button = (Button)element;
                            if (key == "topUp")
                            {
                                UpdateCardButton(card, button, ChangeCardPresentation.RaiseCapAutomationId, offer.TopUpTitle!,
                                    offer.TopUpTitle!, null, offer.TopUpTitle!,
                                    () => _ = chat.PaidVersions.RaiseCapAndGenerateAsync(chat.ActiveAlternate(row)!.OfferId!, TopUpAmount(offer.TopUpTitle!), CancellationToken.None),
                                    enabledById, pendingEnabled);
                                return;
                            }
                            var id = offer.Recovery ? ChangeCardPresentation.PlacePaidAutomationId : ChangeCardPresentation.GenerateAutomationId;
                            UpdateCardButton(card, button, id, offer.Title, offer.Title, offer.Reason, offer.Reason ?? offer.Title,
                                () => _ = offer.Recovery
                                    ? chat.PaidVersions.PlacePaidAsync(chat.ActiveAlternate(row)!.OfferId!, CancellationToken.None)
                                    : chat.PaidVersions.GenerateVersionAsync(chat.ActiveAlternate(row)!.OfferId!, CancellationToken.None),
                                enabledById, pendingEnabled);
                        });
                    break;
                case "before":
                    UpdateContextLine(card.BeforeText, "Before", context.Before);
                    break;
                case "after":
                    UpdateContextLine(card.AfterText, activeId is null ? "After" : $"After {activeId}", context.After);
                    break;
                case "check":
                    card.CheckText.Text = $"Review: {check}";
                    card.CheckText.Foreground = Ui.ThemeBrush(this, "VcMarginDecisionBrush");
                    break;
                case "controls":
                    card.ControlsPanel.TrailingStart = ChangeCardPresentation.ControlTrailingStart(hasAlternates);
                    KeyedParts.Reconcile(card.ControlsPanel.Children, card.ControlParts,
                        ChangeCardPresentation.ControlKeys(hasAlternates),
                        buttonKey => buttonKey == "Compare"
                            ? CreateCompareButton(card)
                            : CreateCardButton(card, ChangeCardPresentation.ControlAutomationId(buttonKey)),
                        (buttonKey, element) =>
                        {
                            var button = (Button)element;
                            switch (buttonKey)
                            {
                                case "Replay":
                                    UpdateCardButton(card, button, ChangeCardPresentation.ControlAutomationId("Replay"),
                                        $"Replay {activeId}", $"Replay {activeId}", compareReason, compareReason ?? $"Replay {activeId}",
                                        () => chat.SelectChangeAlternate(row, activeId!), enabledById, pendingEnabled);
                                    break;
                                case "Compare":
                                    card.CompareBeforeRun.FontWeight = before ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal;
                                    card.CompareAfterRun.FontWeight = before ? Microsoft.UI.Text.FontWeights.Normal : Microsoft.UI.Text.FontWeights.SemiBold;
                                    var spoken = $"Before and After, {(before ? "Before" : "After")} selected, backslash";
                                    RegisterButton(card, button, ChangeCardPresentation.ControlAutomationId("Compare"),
                                        spoken, compareReason, compareReason ?? spoken,
                                        () => chat.CompareChangeCard(row), enabledById, pendingEnabled);
                                    break;
                                case "NextVersion":
                                    var cycleReason = chat.ChangeCycleReason(row);
                                    UpdateCardButton(card, button, ChangeCardPresentation.NextVersionAutomationId,
                                        "Tab  next version", "Next version, Tab", cycleReason, "Switch to the next version (Tab)",
                                        () => chat.CycleChangeAlternate(row), enabledById, pendingEnabled);
                                    break;
                                case "Revise":
                                    UpdateCardButton(card, button, ChangeCardPresentation.ControlAutomationId("Revise"),
                                        "Revise  R", "Revise, R", reviseReason, reviseReason ?? "Revise, R",
                                        () => chat.ReviseChangeCard(row), enabledById, pendingEnabled);
                                    break;
                                case "Undo":
                                    UpdateCardButton(card, button, ChangeCardPresentation.ControlAutomationId("Undo"),
                                        "Undo  X", "Undo, X", undo.Reason, undo.Reason ?? "Undo, X",
                                        () => chat.UndoChangeCard(row), enabledById, pendingEnabled);
                                    break;
                                case "Keep":
                                    var keepSpoken = chat.KeepCardSpoken(row);
                                    UpdateCardButton(card, button, ChangeCardPresentation.ControlAutomationId("Keep"),
                                        chat.KeepCardTitle(row), keepSpoken, keepReason, keepReason ?? keepSpoken,
                                        () => chat.KeepChangeCard(row), enabledById, pendingEnabled);
                                    var keepEnabled = keepReason is null;
                                    button.Background = Ui.ThemeBrush(this, keepEnabled ? "VcMarginActionBrush" : "VcMarginCardBrush");
                                    button.Foreground = Ui.ThemeBrush(this, keepEnabled ? "VcMarginOnActionBrush" : "VcMarginMetaBrush");
                                    button.BorderBrush = edgeBrush;
                                    button.BorderThickness = new(keepEnabled ? 0 : 1);
                                    break;
                            }
                        });
                    card.ControlsPanel.InvalidateMeasure();
                    break;
                case "disabled":
                    card.DisabledText.Text = string.Join(" · ", disabled);
                    card.DisabledText.Foreground = secondaryBrush;
                    break;
                case "undoExplanation":
                    var displayed = new AgentChatViewModel.ReviewUndo("Undo Both", null, confirmation!);
                    card.UndoExplanationText.Text = displayed.Explanation ?? "Undo also restores later edits.";
                    break;
                case "undoButtons":
                    KeyedParts.Reconcile(card.UndoButtonsPanel.Children, card.UndoButtonParts,
                        ChangeCardPresentation.UndoConfirmationKeys(),
                        buttonKey => CreateCardButton(card, ChangeCardPresentation.ControlAutomationId(buttonKey)),
                        (buttonKey, element) =>
                        {
                            var button = (Button)element;
                            if (buttonKey == "UndoBoth")
                            {
                                UpdateCardButton(card, button, ChangeCardPresentation.ControlAutomationId("UndoBoth"),
                                    "Undo Both", "Undo Both", chat.EditReason, chat.EditReason ?? "Undo Both",
                                    () => chat.ResolveChangeUndo(true), enabledById, pendingEnabled);
                            }
                            else
                            {
                                UpdateCardButton(card, button, ChangeCardPresentation.ControlAutomationId("Cancel"),
                                    "Cancel", "Cancel undo", null, "Cancel undo",
                                    () => chat.ResolveChangeUndo(false), enabledById, pendingEnabled);
                            }
                        });
                    break;
            }
        });

        // Enable targets first, move focus before disabling the previously focused button so focus never jumps out of the card.
        foreach (var (control, isEnabled) in pendingEnabled)
            if (isEnabled) control.IsEnabled = true;

        var targetId = ChangeCardPresentation.ResolveFocusTarget(focusedId, enabledById, activeId);
        if (focusedId is not null && targetId is not null && targetId != focusedId && card.ButtonsById.TryGetValue(targetId, out var nextFocus))
            nextFocus.Focus(FocusState.Programmatic);

        foreach (var (control, isEnabled) in pendingEnabled)
            if (!isEnabled) control.IsEnabled = false;

        if (focusedId is not null && targetId is not null && card.ButtonsById.TryGetValue(targetId, out var finalFocus) &&
            !ReferenceEquals(XamlRoot is null ? null : FocusManager.GetFocusedElement(XamlRoot), finalFocus))
            finalFocus.Focus(FocusState.Programmatic);
    }

    private static Button CreateCardButton(ChangeCardView card, string automationId, double cornerRadius = 4, Thickness? padding = null)
    {
        var button = new Button { MinHeight = 32, FontSize = 12, Padding = padding ?? new(8, 3, 8, 3), CornerRadius = new(cornerRadius) };
        AutomationProperties.SetAutomationId(button, automationId);
        button.Click += (_, _) =>
        {
            var id = AutomationProperties.GetAutomationId(button);
            if (!string.IsNullOrEmpty(id)) card.Invoke(id);
        };
        return button;
    }

    private static Button CreateCompareButton(ChangeCardView card)
    {
        var automationId = ChangeCardPresentation.ControlAutomationId("Compare");
        var button = CreateCardButton(card, automationId, cornerRadius: 12);
        var sides = new TextBlock();
        sides.Inlines.Add(card.CompareBeforeRun);
        sides.Inlines.Add(new Run { Text = " · " });
        sides.Inlines.Add(card.CompareAfterRun);
        sides.Inlines.Add(new Run { Text = "   \\" });
        button.Content = sides;
        button.HorizontalAlignment = HorizontalAlignment.Left;
        return button;
    }

    private static VersionOptionButton CreateVersionRowButton(ChangeCardView card, string altId)
    {
        var automationId = ChangeCardPresentation.VersionRowAutomationId(altId);
        var lineGrid = new Grid { ColumnSpacing = 6 };
        lineGrid.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        lineGrid.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        var letter = new TextBlock { FontSize = 12, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
        var label = new TextBlock { FontSize = 12, TextWrapping = TextWrapping.Wrap };
        Grid.SetColumn(label, 1);
        lineGrid.Children.Add(letter);
        lineGrid.Children.Add(label);
        card.VersionRowTexts[altId] = (letter, label);
        var versionRow = new VersionOptionButton
        {
            MinHeight = 32, Content = lineGrid,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Padding = new(4, 2, 4, 2),
            OptionId = altId,
            Container = card.VersionsPanel,
            SelectAction = () => card.Invoke(automationId),
        };
        AutomationProperties.SetAutomationId(versionRow, automationId);
        versionRow.Click += (_, _) => card.Invoke(automationId);
        return versionRow;
    }

    private static void UpdateCardButton(ChangeCardView card, Button button, string automationId, string label, string spoken,
        string? reason, string tooltip, Action action, Dictionary<string, bool> enabledById, List<(Button Control, bool Enabled)> pendingEnabled)
    {
        button.Content = label;
        RegisterButton(card, button, automationId, spoken, reason, tooltip, action, enabledById, pendingEnabled);
    }

    private static void RegisterButton(ChangeCardView card, Button button, string automationId, string spoken, string? reason,
        string tooltip, Action action, Dictionary<string, bool> enabledById, List<(Button Control, bool Enabled)> pendingEnabled)
    {
        var isEnabled = reason is null;
        AutomationProperties.SetAutomationId(button, automationId);
        AutomationProperties.SetName(button, spoken);
        AutomationProperties.SetHelpText(button, reason ?? spoken);
        ToolTipService.SetToolTip(button, tooltip);
        card.Actions[automationId] = action;
        card.ButtonsById[automationId] = button;
        enabledById[automationId] = isEnabled;
        pendingEnabled.Add((button, isEnabled));
    }

    private static decimal TopUpAmount(string title)
    {
        var start = title.IndexOf('$');
        var end = title.IndexOf(' ', start + 1);
        return decimal.Parse(title[(start + 1)..(end < 0 ? title.Length : end)], CultureInfo.InvariantCulture);
    }

    private void UpdateContextLine(TextBlock line, string label, IReadOnlyList<AgentChangeContext.Segment> segments)
    {
        line.Inlines.Clear();
        line.Inlines.Add(new Run { Text = $"{label}:", FontWeight = Microsoft.UI.Text.FontWeights.SemiBold });
        if (segments.Count == 0) line.Inlines.Add(new Run { Text = " —" });
        foreach (var segment in segments)
        {
            var run = new Run { Text = $" {segment.Text}" };
            if (segment.Mark == AgentChangeContext.Mark.Removed)
            {
                run.Foreground = Ui.ThemeBrush(this, "VcMarginRemovalBrush");
                run.TextDecorations = Windows.UI.Text.TextDecorations.Strikethrough;
            }
            line.Inlines.Add(run);
        }
        AutomationProperties.SetName(line, $"{label}: " + string.Join(" ", segments.Select(segment => segment.Mark switch
        {
            AgentChangeContext.Mark.Removed => $"removed {segment.Text}", AgentChangeContext.Mark.Added => $"added {segment.Text}", _ => segment.Text,
        })));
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
        var focusInCard = focused is DependencyObject element && chatView?.ChangeCardHost is { } ChangeCardHost && InputState.DescendsFrom(element, ChangeCardHost);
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
