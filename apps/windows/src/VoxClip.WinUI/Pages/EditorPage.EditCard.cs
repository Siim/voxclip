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
        internal Grid HeaderTrailing { get; } = new();
        internal Dictionary<string, UIElement> HeaderTrailingParts { get; } = new(StringComparer.Ordinal);
        internal VersionSelectionPanel PillsPanel { get; } = new() { Orientation = Orientation.Horizontal, Spacing = 4 };
        internal Dictionary<string, UIElement> PillParts { get; } = new(StringComparer.Ordinal);
        internal TextBlock HintText { get; } = new() { Text = "↑ ↓ step · Esc closes", FontSize = 12 };
        internal VersionSelectionPanel VersionsPanel { get; } = new() { Spacing = 3 };
        internal Dictionary<string, UIElement> VersionRowParts { get; } = new(StringComparer.Ordinal);
        internal TextBlock VersionWaitText { get; } = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap };
        internal FlowPanel OfferActionsPanel { get; } = new() { Spacing = 6 };
        internal Dictionary<string, UIElement> OfferActionParts { get; } = new(StringComparer.Ordinal);
        internal TextBlock OfferReasonText { get; } = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap };
        internal TextBlock BeforeText { get; } = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap, MaxLines = 2, TextTrimming = TextTrimming.CharacterEllipsis };
        internal TextBlock AfterText { get; } = new() { FontSize = 12, TextWrapping = TextWrapping.Wrap, MaxLines = 2, TextTrimming = TextTrimming.CharacterEllipsis };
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
            Heading = new TextBlock { FontSize = 13, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis };
            AutomationProperties.SetHeadingLevel(Heading, AutomationHeadingLevel.Level2);
            Header.Children.Add(Heading);
            Grid.SetColumn(HeaderTrailing, 1);
            Header.Children.Add(HeaderTrailing);
            AutomationProperties.SetName(PillsPanel, "Versions");
            AutomationProperties.SetName(VersionsPanel, "Versions");
            AutomationProperties.SetAutomationId(VersionWaitText, "Chat.ChangeCard.VersionWait");
        }

        internal void Invoke(string automationId)
        {
            if (Actions.TryGetValue(automationId, out var action)) action();
        }
    }

    private void RefreshChangeCard(AgentChatViewModel chat)
    {
        if (chat.OpenChange is not { } row)
        {
            if (ChangeCardHost.Child is not null) Timeline.FocusProposal(null);
            ChangeCardHost.Visibility = Visibility.Collapsed;
            ChangeCardHost.Child = null;
            changeCardView = null;
            return;
        }
        var card = changeCardView ??= new ChangeCardView();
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

        var versionWait = chat.VersionWaitReason(row);
        var offerRow = hasAlternates ? chat.ShowingAlternateOfferRow(row) : null;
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
        var enabledById = new Dictionary<string, bool>(StringComparer.Ordinal);
        var pendingEnabled = new List<(Button Control, bool Enabled)>();

        card.Heading.Text = title;
        var secondaryBrush = Ui.ThemeBrush(this, "VcTextSecondaryBrush");
        var elevatedBrush = Ui.ThemeBrush(this, "VcBgElevatedBrush");

        var sectionKeys = ChangeCardPresentation.SectionKeys(hasAlternates, versionWait is not null, offerRow is not null,
            offerRow?.Reason is not null, check is not null, disabled.Length > 0, confirmation is not null);
        KeyedParts.Reconcile(card.Root.Children, card.Sections, sectionKeys, key => key switch
        {
            "header" => card.Header,
            "versions" => card.VersionsPanel,
            "versionWait" => card.VersionWaitText,
            "offerActions" => card.OfferActionsPanel,
            "offerReason" => card.OfferReasonText,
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
                case "header":
                    KeyedParts.Reconcile(card.HeaderTrailing.Children, card.HeaderTrailingParts,
                        ChangeCardPresentation.HeaderTrailingKeys(hasAlternates),
                        partKey => partKey == "pills" ? card.PillsPanel : card.HintText,
                        (partKey, part) =>
                        {
                            if (partKey == "pills")
                            {
                                var pillKeys = altList.Select(alt => alt.Id).ToArray();
                                KeyedParts.Reconcile(card.PillsPanel.Children, card.PillParts, pillKeys,
                                    altId => CreateVersionPillButton(card, altId),
                                    (altId, element) =>
                                    {
                                        var alt = altList.First(item => item.Id == altId);
                                        var pill = (VersionOptionButton)element;
                                        var selected = alt.Id == activeId;
                                        var spoken = AgentChatViewModel.VersionSpoken(alt, altList.Count);
                                        UpdateCardButton(card, pill, ChangeCardPresentation.PillAutomationId(alt.Id), alt.Id, spoken,
                                            versionWait, versionWait ?? $"Version {alt.Id} of {altList.Count}",
                                            () => chat.SelectChangeAlternate(row, alt.Id), enabledById, pendingEnabled);
                                        pill.UpdateSelection(selected);
                                        pill.FontWeight = selected ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal;
                                        if (selected) pill.Background = elevatedBrush;
                                        else pill.ClearValue(Control.BackgroundProperty);
                                    });
                            }
                            else
                            {
                                card.HintText.Foreground = secondaryBrush;
                            }
                        });
                    break;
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
                            letter.Text = alt.Id;
                            label.Text = alt.Label;
                            if (selected)
                            {
                                letter.ClearValue(TextBlock.ForegroundProperty);
                                label.ClearValue(TextBlock.ForegroundProperty);
                                versionRow.Background = elevatedBrush;
                            }
                            else
                            {
                                letter.Foreground = secondaryBrush;
                                label.Foreground = secondaryBrush;
                                versionRow.ClearValue(Control.BackgroundProperty);
                            }
                            RegisterButton(card, versionRow, automationId, spoken, versionWait, versionWait ?? spoken,
                                () => chat.SelectChangeAlternate(row, alt.Id), enabledById, pendingEnabled);
                            versionRow.UpdateSelection(selected);
                        });
                    break;
                case "versionWait":
                    card.VersionWaitText.Text = versionWait!;
                    card.VersionWaitText.Foreground = secondaryBrush;
                    break;
                case "offerActions":
                    var hasTopUp = offerRow!.TopUpLabel is not null && offerRow.TopUpUSD is not null;
                    KeyedParts.Reconcile(card.OfferActionsPanel.Children, card.OfferActionParts,
                        ChangeCardPresentation.OfferActionKeys(hasTopUp),
                        buttonKey => CreateCardButton(card, ChangeCardPresentation.ControlAutomationId(buttonKey)),
                        (buttonKey, element) =>
                        {
                            var button = (Button)element;
                            if (buttonKey == "GenerateToHear")
                            {
                                UpdateCardButton(card, button, ChangeCardPresentation.ControlAutomationId(buttonKey),
                                    offerRow.Label, offerRow.Label, offerRow.Reason, offerRow.Reason ?? offerRow.Label,
                                    () => { _ = chat.BuyAsync(offerRow.Offer, lifetime.Token); }, enabledById, pendingEnabled);
                            }
                            else
                            {
                                var topUp = offerRow.TopUpLabel!;
                                var amount = offerRow.TopUpUSD!.Value;
                                UpdateCardButton(card, button, ChangeCardPresentation.ControlAutomationId(buttonKey),
                                    topUp, topUp, null, topUp,
                                    () => { _ = chat.ContinueOfferAsync(offerRow.Offer, amount, lifetime.Token); }, enabledById, pendingEnabled);
                            }
                        });
                    break;
                case "offerReason":
                    card.OfferReasonText.Text = offerRow!.Reason!;
                    card.OfferReasonText.Foreground = secondaryBrush;
                    break;
                case "before":
                    var beforeContext = AgentChangeContext.Build(row.Change, ViewModel.Project);
                    UpdateContextLine(card.BeforeText, "Before", beforeContext.Before);
                    break;
                case "after":
                    var afterContext = AgentChangeContext.Build(row.Change, ViewModel.Project);
                    UpdateContextLine(card.AfterText, "After", afterContext.After);
                    break;
                case "check":
                    card.CheckText.Text = $"Review: {check}";
                    card.CheckText.Foreground = Ui.ThemeBrush(this, "VcStatusWarningBrush");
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
                                case "Compare":
                                    card.CompareBeforeRun.FontWeight = before ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal;
                                    card.CompareAfterRun.FontWeight = before ? Microsoft.UI.Text.FontWeights.Normal : Microsoft.UI.Text.FontWeights.SemiBold;
                                    var spoken = $"Before and After, {(before ? "Before" : "After")} selected, backslash";
                                    RegisterButton(card, button, ChangeCardPresentation.ControlAutomationId("Compare"),
                                        spoken, compareReason, compareReason ?? spoken,
                                        () => chat.CompareChangeCard(row), enabledById, pendingEnabled);
                                    break;
                                case "NextVersion":
                                    UpdateCardButton(card, button, ChangeCardPresentation.NextVersionAutomationId,
                                        "Tab  next version", "Next version, Tab", null, "Switch to the next version (Tab)",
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
        var button = new Button { FontSize = 12, Padding = padding ?? new(8, 3, 8, 3), CornerRadius = new(cornerRadius) };
        AutomationProperties.SetAutomationId(button, automationId);
        button.Click += (_, _) => card.Invoke(automationId);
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

    private static VersionOptionButton CreateVersionPillButton(ChangeCardView card, string altId)
    {
        var automationId = ChangeCardPresentation.PillAutomationId(altId);
        var pill = new VersionOptionButton
        {
            FontSize = 12,
            Padding = new(8, 2, 8, 2),
            CornerRadius = new(12),
            Container = card.PillsPanel,
            SelectAction = () => card.Invoke(automationId),
        };
        AutomationProperties.SetAutomationId(pill, automationId);
        pill.Click += (_, _) => card.Invoke(automationId);
        return pill;
    }

    private static VersionOptionButton CreateVersionRowButton(ChangeCardView card, string altId)
    {
        var automationId = ChangeCardPresentation.VersionRowAutomationId(altId);
        var lineGrid = new Grid { ColumnSpacing = 6 };
        lineGrid.ColumnDefinitions.Add(new() { Width = new(14) });
        lineGrid.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        var letter = new TextBlock { FontSize = 12, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
        var label = new TextBlock { FontSize = 12, TextWrapping = TextWrapping.Wrap, MaxLines = 2, TextTrimming = TextTrimming.CharacterEllipsis };
        Grid.SetColumn(label, 1);
        lineGrid.Children.Add(letter);
        lineGrid.Children.Add(label);
        card.VersionRowTexts[altId] = (letter, label);
        var versionRow = new VersionOptionButton
        {
            Content = lineGrid,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Padding = new(4, 2, 4, 2),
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
        AutomationProperties.SetName(button, spoken);
        AutomationProperties.SetHelpText(button, reason ?? spoken);
        ToolTipService.SetToolTip(button, tooltip);
        card.Actions[automationId] = action;
        card.ButtonsById[automationId] = button;
        enabledById[automationId] = isEnabled;
        pendingEnabled.Add((button, isEnabled));
    }

    private void UpdateContextLine(TextBlock line, string label, IReadOnlyList<AgentChangeContext.Segment> segments)
    {
        line.Inlines.Clear();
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
