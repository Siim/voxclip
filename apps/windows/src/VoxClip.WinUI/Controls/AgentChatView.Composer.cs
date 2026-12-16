using System.Globalization;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.LLM;
using VirtualKey = Windows.System.VirtualKey;

namespace VoxClip.App.Controls;

public sealed partial class AgentChatView
{
    private Func<IReadOnlyList<(string Label, Func<Task> Action)>> composerFixes = null!;
    private Action<AgentMode> chooseMode = null!;
    private Func<ConnectorId, Task> chooseAgent = null!;
    private IReadOnlyList<AgentChatAgent> agents = [];
    private (AgentContext Context, string Label)[] renderedChips = [];
    private string[] renderedFixes = [];
    private bool composingText;
    private bool compositionJustEnded;

    private void InitializeComposer(Func<IReadOnlyList<(string Label, Func<Task> Action)>> fixes, Action<AgentMode> mode, Func<ConnectorId, Task> agent)
    {
        composerFixes = fixes;
        chooseMode = mode;
        chooseAgent = agent;
        AimTag.Click += (_, _) => { model.SetAim(null); FocusComposer(); };
        UndoMark.Click += (_, _) => { model.UndoPictureMark?.Invoke(); FocusComposer(); };
        Composer.TextCompositionStarted += (_, _) => { composingText = true; compositionJustEnded = false; };
        Composer.TextCompositionEnded += (_, _) => { composingText = false; compositionJustEnded = true; };
        Composer.KeyUp += (_, _) => compositionJustEnded = false;
        Composer.LostFocus += (_, _) => { composingText = false; compositionJustEnded = false; };
        Composer.TextChanged += (_, _) =>
        {
            model.Draft = Composer.Text;
            RefreshDraftActions();
            RefreshSkills();
            UpdateMentions();
        };
        Composer.PreviewKeyDown += ComposerKeyDown;
        SendButton.Click += (_, _) => SubmitDraft(steer: false);
        StopButton.Click += (_, _) => { FocusComposer(); model.StopFromComposer(); };
        ModeButton.Click += (_, _) => ToggleModeOptions();
        AgentButton.Click += (_, _) =>
        {
            var open = AgentsScroll.Visibility != Visibility.Visible;
            ModeOptions.Visibility = Visibility.Collapsed;
            AgentsScroll.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
            if (open) RenderAgentOptions();
        };
        ProposeMode.Click += (_, _) => ChooseMode(AgentMode.Propose);
        ClaudeMode.Click += (_, _) => ChooseMode(AgentMode.Claude);
        AllowKey.Click += (_, _) => AnswerApproval(true);
        DeclineKey.Click += (_, _) => AnswerApproval(false);
    }

    internal void SetAgents(IReadOnlyList<AgentChatAgent> available)
    {
        if (agents.SequenceEqual(available)) return;
        agents = available;
        if (AgentsScroll.Visibility == Visibility.Visible) RenderAgentOptions();
    }

    internal Control WorkspaceFocusTarget => Composer.IsEnabled ? Composer : KeyApproval.Visibility == Visibility.Visible ? DeclineKey : ChatSteps;

    internal void InsertTime(double seconds)
    {
        if (!Composer.IsEnabled) return;
        var index = Composer.SelectionStart;
        var time = AgentAim.Time(seconds);
        Composer.SelectedText = time;
        Composer.Select(index + time.Length, 0);
        FocusComposer();
    }

    internal void FocusComposer() => DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
    {
        if (!Composer.Focus(FocusState.Programmatic) &&
            !(KeyApproval.Visibility == Visibility.Visible && DeclineKey.Focus(FocusState.Programmatic)))
            ChatSteps.Focus(FocusState.Programmatic);
    });

    internal void FocusMode() => DispatcherQueue.TryEnqueue(DispatcherQueuePriority.Low, () =>
    {
        if (ModeButton.Focus(FocusState.Programmatic)) ToggleModeOptions();
        else FocusComposer();
    });

    private void ComposerKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (composingText || compositionJustEnded) return;
        if (!InputState.Down(VirtualKey.Shift) && args.Key == VirtualKey.Enter && model.HighlightedStyleKit is { } kit)
        {
            args.Handled = true;
            if (!args.KeyStatus.WasKeyDown) SelectStyleKit(kit);
            return;
        }
        if (args.Key is VirtualKey.Up or VirtualKey.Down && !InputState.Down(VirtualKey.Shift) &&
            model.MoveStyleKitHighlight(args.Key == VirtualKey.Up ? -1 : 1))
        {
            args.Handled = true;
            UpdateMentions(scrollToHighlight: true);
            return;
        }
        if (args.Key == VirtualKey.Escape && model.DismissMentions())
        {
            args.Handled = true;
            UpdateMentions();
            return;
        }
        if (model.SkillPickerOpen && !InputState.Down(VirtualKey.Shift) &&
            args.Key is VirtualKey.Up or VirtualKey.Down or VirtualKey.Enter or VirtualKey.Escape)
        {
            args.Handled = true;
            if (args.Key == VirtualKey.Up) model.MoveSkillHighlight(-1);
            else if (args.Key == VirtualKey.Down) model.MoveSkillHighlight(1);
            else if (args.Key == VirtualKey.Escape) model.DismissSkills();
            else if (!args.KeyStatus.WasKeyDown) model.PickHighlightedSkill();
            if (Composer.Text != model.Draft) Composer.Text = model.Draft;
            RefreshDraftActions();
            RefreshSkills(scrollToHighlight: true);
            return;
        }
        var action = AgentChatViewModel.ComposerKey(args.Key.ToString(), InputState.Down(VirtualKey.Shift), InputState.Down(VirtualKey.Control),
            InputState.Down(VirtualKey.Menu), Composer.Text.Length == 0, model.IsRunning, model.StopAvailable,
            model.ComposerStop == ComposerStopKind.Hold);
        if (action == AgentChatKey.None) return;
        args.Handled = true;
        if (args.KeyStatus.WasKeyDown) return;
        if (action is AgentChatKey.Stop or AgentChatKey.StopAndHold) model.StopFromComposer();
        else SubmitDraft(action == AgentChatKey.Steer);
    }

    private void SubmitDraft(bool steer)
    {
        if (model.TakeDraft() is { } request)
        {
            _ = send(request, steer && request.Skill is null && request.StyleKit is null);
            if (Composer.IsEnabled) FocusComposer();
        }
    }

    private void AnswerApproval(bool allow)
    {
        if (model.Approval is not { } approval) return;
        _ = respond(approval, allow);
        FocusComposer();
    }

    private void RefreshComposer()
    {
        if (Composer.Text != model.Draft) Composer.Text = model.Draft;
        var blocked = model.SendReason;
        var approval = model.Approval;
        var wasFocused = Composer.FocusState != FocusState.Unfocused || SendButton.FocusState != FocusState.Unfocused;
        var showApproval = KeyApproval.Visibility != Visibility.Visible && approval is not null;
        Composer.PlaceholderText = model.Placeholder;
        var aim = model.CurrentAim;
        var label = model.AimLabel(aim);
        AimTag.Visibility = label is null ? Visibility.Collapsed : Visibility.Visible;
        if (label is not null)
        {
            var icon = aim.Kind switch { AgentAimKind.Moment => "◷", AgentAimKind.Range => "⟷", AgentAimKind.Words => "❝", AgentAimKind.Mark => "▢", _ => "⊙" };
            SetButtonText(AimTag, $"{icon} {label} ×", $"Clear aim: {label}");
        }
        // The disclosure names what goes to the agent the chat shows: the pinned one while busy (#112).
        MarkSendNote.Visibility = aim.Kind == AgentAimKind.Mark && model.MarkSendNote is not null ? Visibility.Visible : Visibility.Collapsed;
        UndoMark.Visibility = aim.Kind == AgentAimKind.Mark ? Visibility.Visible : Visibility.Collapsed;
        if (model.MarkSendNote is { } note) MarkSendNote.Text = note;
        SetAvailable(Composer, blocked);
        RefreshDraftActions();
        RefreshSkills();
        StopButton.Visibility = model.ComposerStop == ComposerStopKind.Hidden ? Visibility.Collapsed : Visibility.Visible;
        SetButtonText(StopButton, model.ComposerStopLabel, model.ComposerStopLabel);
        SetAvailable(StopButton, model.CanStop ? null : "Stopping at the next safe point.", model.ComposerStopHelp);
        SetLine(CapLine, model.CapLine);
        SetLine(OptionReason, model.AgentChangeReason ?? model.OptionReason);
        OptionReason.Foreground = Ui.ThemeBrush(this, "VcMarginDecisionBrush");
        Composer.Background = Ui.ThemeBrush(this, "VcMarginSurfaceBrush");
        Composer.BorderBrush = Ui.ThemeBrush(this, "VcMarginEdgeBrush");
        SetAvailable(ModeButton, model.OptionReason);
        SetAvailable(AgentButton, model.ProviderReason);
        if (model.OptionReason is not null) ModeOptions.Visibility = Visibility.Collapsed;
        if (model.ProviderReason is not null) AgentsScroll.Visibility = Visibility.Collapsed;
        var mode = AgentChatViewModel.ModeTitle(model.Mode);
        var provider = model.ShownAgent;
        SetButtonText(ModeButton, $"{mode} ▾", $"Mode: {mode}");
        SetButtonText(AgentButton, provider is null ? "No agent chosen ▾" : $"{provider.Name} ▾ · {provider.Billing}", $"Agent: {provider?.Name ?? "No agent chosen"}{(provider is null ? "" : $", {provider.Billing}")}");
        RefreshModeButtons();

        KeyApproval.Visibility = approval is null ? Visibility.Collapsed : Visibility.Visible;
        // Allow stays in sight while the project can't be written, disabled, with the reason (r25 E1).
        AllowKey.IsEnabled = model.AllowReason is null;
        AutomationProperties.SetHelpText(AllowKey, model.AllowReason ?? "");
        if (approval is not null)
        {
            ApprovalDetails.Text = approval.EstimatedUSD is { } estimate
                ? $"{approval.Billing} · about {estimate.Minimum.ToString("$0.00", CultureInfo.InvariantCulture)}–{estimate.Maximum.ToString("0.00", CultureInfo.InvariantCulture)} a turn on {(approval.Model == "claude-sonnet-5-5" ? "Claude Sonnet 5.5" : approval.Model)}."
                : $"{approval.Billing}. The cost per turn depends on the model and how much it reads and writes.";
            if (showApproval && wasFocused) FocusComposer();
        }
        RefreshChips();
        RefreshFixes(blocked is null || approval is not null ? [] : composerFixes());
    }

    private void RefreshDraftActions()
    {
        SetAvailable(SendButton, model.DraftReason);
        SetButtonText(SendButton, model.IsRunning ? "Queue" : "Send", model.IsRunning ? "Queue message" : "Send message");
        SetLine(ComposerReason, model.DraftReason);
        ComposerReason.Foreground = Ui.ThemeBrush(this, "VcMarginDecisionBrush");
    }

    private void RefreshFixes(IReadOnlyList<(string Label, Func<Task> Action)> fixes)
    {
        // A fix that changes the agent waits while the chat is busy, with why (#112).
        string? Reason(string label) => label is "Save a Copy…" or "AI Settings…" ? null : model.AgentChangeReason;
        var labels = fixes.Select(fix => fix.Label + "\n" + Reason(fix.Label)).ToArray();
        if (renderedFixes.SequenceEqual(labels)) return;
        renderedFixes = labels;
        ComposerFixes.Children.Clear();
        foreach (var fix in fixes) ComposerFixes.Children.Add(ActionButton(fix.Label, Reason(fix.Label), () => _ = fix.Action()));
        ComposerFixes.Visibility = fixes.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private void RefreshChips()
    {
        var chips = model.Attachments.Select(context => (Context: context, Label: model.AttachmentLabel(context))).ToArray();
        if (renderedChips.SequenceEqual(chips)) return;
        renderedChips = chips;
        ContextChips.Children.Clear();
        foreach (var chip in chips)
            ContextChips.Children.Add(ActionButton($"{chip.Label} ✕", null, () => { model.Remove(chip.Context); FocusComposer(); }, $"Remove {chip.Label}"));
        AttachmentsScroll.Visibility = chips.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
    }

    private void RefreshSkills(bool scrollToHighlight = false)
    {
        SkillsScroll.Visibility = model.SkillPickerOpen ? Visibility.Visible : Visibility.Collapsed;
        SkillOptions.Children.Clear();
        SkillTag.Children.Clear();
        if (model.ChosenStyleKit is { } selectedKit)
            SkillTag.Children.Add(MarginChip(ActionButton($"@{selectedKit.MentionName()} ✕", null, () =>
            {
                model.RemoveStyleKit();
                RefreshDraftActions();
                RefreshSkills();
            }, $"Remove style kit {selectedKit.Name}")));
        if (model.ChosenSkill is { } chosen)
            SkillTag.Children.Add(MarginChip(ActionButton($"{chosen.Name} ✕", null, () =>
            {
                model.RemoveSkill();
                RefreshDraftActions();
                RefreshSkills();
                FocusComposer();
            }, $"Remove skill {chosen.Name}")));

        if (!model.SkillPickerOpen) return;
        var matches = model.SkillMatches;
        if (matches.Count == 0) SkillOptions.Children.Add(new TextBlock { Text = "No matching skills" });
        var highlighted = model.HighlightedSkill?.Name;
        Button? selected = null;
        var groups = SkillLibrary.Categories.Select(category => (category, entries: matches.Where(entry => entry.Category == category && !entry.Preference.Starred).ToArray()))
            .Prepend(("Starred", matches.Where(entry => entry.Preference.Starred).ToArray()));
        foreach (var (category, group) in groups)
        {
            if (group.Length == 0) continue;
            var heading = new TextBlock { Text = category };
            AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level3);
            SkillOptions.Children.Add(heading);
            foreach (var entry in group)
            {
                var button = ActionButton(entry.Name == highlighted ? $"✓ {entry.Name}" : entry.Name, entry.Reason, () =>
                {
                    model.PickSkill(entry);
                    Composer.Text = model.Draft;
                    FocusComposer();
                });
                if (entry.Name == highlighted) PaintAim(button);
                SkillOptions.Children.Add(button);
                SkillOptions.Children.Add(new TextBlock { Text = entry.Reason ?? entry.Description, TextWrapping = TextWrapping.Wrap, FontSize = 12 });
                if (entry.Name == highlighted) selected = button;
            }
        }
        if (scrollToHighlight) selected?.StartBringIntoView();
    }

    private void UpdateMentions(bool scrollToHighlight = false)
    {
        var draft = model.Draft;
        var at = draft.LastIndexOf('@');
        MentionOptions.Children.Clear();
        Button? selected = null;
        if (model.MentionQuery is { } query)
        {
            var kits = model.StyleKitMatches(query);
            if (kits.Count > 0) MentionOptions.Children.Add(new TextBlock { Text = "STYLE KITS", FontSize = 11 });
            var current = kits.Count > 0 ? model.CurrentStyleKitId : null;
            var highlighted = model.HighlightedStyleKit?.Id;
            foreach (var kit in kits)
            {
                var name = model.StyleKitAccessibilityName(kit);
                var button = ActionButton($"{(kit.Id == highlighted ? "✓ " : "")}{(kit.Id == current ? "● " : "")}@{kit.MentionName()} · {kit.Summary()}",
                    null, () => SelectStyleKit(kit), name);
                if (kit.Id == highlighted) PaintAim(button);
                MentionOptions.Children.Add(button);
                if (kit.Id == highlighted) selected = button;
            }
            foreach (var item in model.Mentions().Where(item => item.Label.Contains(query, StringComparison.CurrentCultureIgnoreCase)).Take(8))
                MentionOptions.Children.Add(ActionButton(item.Label, null, () =>
                {
                    model.Attach(item.Context);
                    Composer.Text = draft[..at];
                    Composer.SelectionStart = Composer.Text.Length;
                    FocusComposer();
                }, $"Attach {item.Label}"));
        }
        MentionsScroll.Visibility = MentionOptions.Children.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        if (scrollToHighlight) selected?.StartBringIntoView();
    }

    private void SelectStyleKit(VoxClip.Core.Domain.Clips.StyleKit kit)
    {
        model.PickStyleKit(kit);
        Composer.Text = model.Draft;
        Composer.SelectionStart = Composer.Text.Length;
        RefreshDraftActions();
        RefreshSkills();
        FocusComposer();
    }

    private void ToggleModeOptions()
    {
        var open = ModeOptions.Visibility != Visibility.Visible;
        AgentsScroll.Visibility = Visibility.Collapsed;
        ModeOptions.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        if (open)
        {
            var selected = model.Mode == AgentMode.Claude ? ClaudeMode : ProposeMode;
            DispatcherQueue.TryEnqueue(() => selected.Focus(FocusState.Programmatic));
        }
    }

    private void RefreshModeButtons()
    {
        void SetModeButton(Button button, AgentMode mode)
        {
            var title = AgentChatViewModel.ModeTitle(mode);
            var selected = model.Mode == mode;
            SetButtonText(button, selected ? $"✓ {title}" : title, selected ? $"{title}, selected" : title);
        }
        SetModeButton(ProposeMode, AgentMode.Propose);
        SetModeButton(ClaudeMode, AgentMode.Claude);
    }

    private void ChooseMode(AgentMode mode)
    {
        chooseMode(mode);
        ModeOptions.Visibility = Visibility.Collapsed;
        ModeButton.Focus(FocusState.Programmatic);
    }

    private void RenderAgentOptions()
    {
        AgentOptions.Children.Clear();
        foreach (var agent in agents)
        {
            var selected = model.Provider?.Id == agent.Id;
            // The selected entry says what the collapsed button says (#112).
            var billing = selected ? model.AgentMenuBilling(agent) : agent.Billing;
            AgentOptions.Children.Add(ActionButton($"{(selected ? "✓ " : "")}{agent.Name} · {billing}", null, () =>
            {
                AgentsScroll.Visibility = Visibility.Collapsed;
                _ = chooseAgent(agent.Id);
                AgentButton.Focus(FocusState.Programmatic);
            }, $"{agent.Name}, {billing}{(selected ? ", selected" : "")}"));
        }
    }

    private static void SetAvailable(Control control, string? reason, string helpText = "")
    {
        control.IsEnabled = reason is null;
        AutomationProperties.SetHelpText(control, reason ?? helpText);
    }

    private static void SetButtonText(Button button, string text, string name)
    {
        var (changesText, changesName) = ChatChipStrip.ButtonLabelChanges(
            (button.Content as TextBlock)?.Text, AutomationProperties.GetName(button), text, name);
        if (changesText) button.Content = Line(text);
        if (changesName) AutomationProperties.SetName(button, name);
    }

    private static void SetLine(TextBlock line, string? text)
    {
        line.Text = text ?? "";
        line.Visibility = text is null ? Visibility.Collapsed : Visibility.Visible;
    }

    private Button MarginChip(Button button)
    {
        button.Background = Ui.ThemeBrush(this, "VcMarginCardBrush");
        button.Foreground = Ui.ThemeBrush(this, "VcMarginInkBrush");
        button.BorderBrush = Ui.ThemeBrush(this, "VcMarginEdgeBrush");
        button.BorderThickness = new(1);
        return button;
    }

    private void PaintAim(Button button)
    {
        button.Background = Ui.ThemeBrush(this, "VcMarginAimSurfaceBrush");
        button.Foreground = Ui.ThemeBrush(this, "VcMarginAimBrush");
        button.BorderBrush = Ui.ThemeBrush(this, "VcMarginEdgeBrush");
        button.BorderThickness = new(1);
    }
}
