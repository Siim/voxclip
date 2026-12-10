using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using VoxClip.Core.Domain.Editing;
using Windows.Foundation;
using Windows.System;

namespace VoxClip.App.Controls;

internal sealed class SelectionFlyout
{
    private readonly FrameworkElement owner;
    private readonly CommandBarFlyout flyout = new();
    private readonly AppBarButton make;
    private readonly AppBarButton cut;
    private readonly AppBarButton restore;
    private readonly AppBarButton fillers;
    private readonly AppBarButton pauses;
    private readonly AppBarButton rewrite;
    private readonly AppBarButton rewriteAs;
    private readonly AppBarButton rewriteReason = new() { IsEnabled = false, Visibility = Visibility.Collapsed };
    private readonly AppBarButton makePart = new() { Visibility = Visibility.Collapsed };
    private readonly AppBarButton addRecordingPart;
    private readonly AppBarButton addRecordingPartReason = new() { IsEnabled = false, Visibility = Visibility.Collapsed };
    internal Action? AddRecordingPart { get; set; }
    private readonly AppBarButton askClaude;
    private readonly AppBarButton askClaudeReason = new() { IsEnabled = false, Visibility = Visibility.Collapsed };
    private readonly AppBarSeparator askSeparator = new();
    /// <summary>Whether ✦ Ask Claude can attach the selection to Agent Chat (design §6.8).</summary>
    internal Func<bool>? CanAskClaude { get; set; }
    internal Func<string?>? AskClaudeReason { get; set; }
    /// <summary>✦ Ask Claude: focuses Agent Chat with the selected words attached (design §6.8).</summary>
    internal Action? AskClaude { get; set; }
    private readonly MenuFlyout tones = new() { Placement = FlyoutPlacementMode.Bottom };
    /// <summary>The "Rewrite as" strip's items, the default first (design §6.3.1); empty hides "✦ Rewrite as ▾".</summary>
    internal Func<IReadOnlyList<VoxClip.App.ViewModels.RewriteStripItem>>? Tones { get; set; }
    /// <summary>A chip: rewrites the selected words in that tone at once.</summary>
    internal Action<VoxClip.App.ViewModels.RewriteStripItem>? RewriteAs { get; set; }
    internal Action? MakePart { get; set; }
    private readonly AppBarSeparator separator = new();
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromMilliseconds(150) };
    private Action? pending;
    private bool restoreFocus;
    private readonly KeyEventHandler escape;
    internal bool IsOpen => flyout.IsOpen;

    internal SelectionFlyout(FrameworkElement owner, Action makeClip, Action cutWords, Action<AgentSuggestions.WorkspaceAction> edit, Action rewriteWords)
    {
        this.owner = owner;
        escape = Escape;
        make = Button("Make clip", Symbol.Add, makeClip, true);
        addRecordingPart = Button("", Symbol.Add, () => AddRecordingPart?.Invoke());
        cut = Button("Cut", Symbol.Cut, cutWords);
        restore = Button(AgentSuggestions.RestoreCuts.Label, Symbol.Undo, () => edit(AgentSuggestions.RestoreCuts));
        fillers = Button(AgentSuggestions.CutFillers.Label, Symbol.Clear, () => edit(AgentSuggestions.CutFillers));
        pauses = Button(AgentSuggestions.TightenPauses.Label, Symbol.Trim, () => edit(AgentSuggestions.TightenPauses));
        rewrite = Button("Rewrite…", Symbol.Edit, rewriteWords, true);
        // "✦ Rewrite as ▾": the strip as a menu; "Rewrite…" stays for typing your own (design §6.3.1).
        rewriteAs = new AppBarButton { Label = "✦ Rewrite as", Icon = new SymbolIcon(Symbol.Edit), Height = 40, MinHeight = 40, Flyout = tones };
        AutomationProperties.SetName(rewriteAs, "Rewrite as");
        askClaude = Button("✦ Ask Claude", Symbol.Message, () => AskClaude?.Invoke(), true);
        AutomationProperties.SetAutomationId(askClaude, "Selection.AskClaude");
        AutomationProperties.SetAutomationId(rewriteAs, "Selection.RewriteAs");
        ToolTipService.SetToolTip(cut, "Cut (Delete)");
        ToolTipService.SetToolTip(rewrite, "Rewrite… (Ctrl+R)");
        flyout.PrimaryCommands.Add(askClaude);
        flyout.PrimaryCommands.Add(askSeparator);
        flyout.PrimaryCommands.Add(make);
        flyout.PrimaryCommands.Add(addRecordingPart);
        flyout.PrimaryCommands.Add(cut);
        flyout.PrimaryCommands.Add(fillers);
        flyout.PrimaryCommands.Add(pauses);
        flyout.PrimaryCommands.Add(restore);
        flyout.PrimaryCommands.Add(separator);
        flyout.PrimaryCommands.Add(rewrite);
        flyout.PrimaryCommands.Add(rewriteAs);
        flyout.SecondaryCommands.Add(rewriteReason);
        flyout.SecondaryCommands.Add(askClaudeReason);
        flyout.SecondaryCommands.Add(addRecordingPartReason);
        flyout.SecondaryCommands.Add(makePart);
        makePart.Click += (_, _) => { Hide(); MakePart?.Invoke(); };
        timer.Tick += (_, _) => { timer.Stop(); var action = pending; pending = null; action?.Invoke(); };
        flyout.Opened += (_, _) =>
        {
            ApplyEffects();
            if (flyout.ShowMode == FlyoutShowMode.Standard) (askClaude.Visibility == Visibility.Visible && askClaude.IsEnabled ? askClaude : make).Focus(FocusState.Keyboard);
        };
        flyout.Closing += (_, _) =>
        {
            timer.Stop(); pending = null;
            restoreFocus |= InputState.Down(VirtualKey.Escape);
        };
        flyout.Closed += (_, _) =>
        {
            if (!restoreFocus) return;
            restoreFocus = false;
            RestoreTranscriptFocus();
            owner.DispatcherQueue.TryEnqueue(() =>
            {
                RestoreTranscriptFocus();
            });
        };
        owner.Loaded += (_, _) => Ui.EffectsChanged += EffectsChanged;
        owner.Unloaded += (_, _) => Ui.EffectsChanged -= EffectsChanged;
    }

    private void RestoreTranscriptFocus()
    {
        if (!owner.IsLoaded || owner.XamlRoot is null || flyout.IsOpen) return;
        var focused = FocusManager.GetFocusedElement(owner.XamlRoot);
        if (focused is null || ReferenceEquals(focused, owner) || ReferenceEquals(focused, make) || ReferenceEquals(focused, cut) ||
            ReferenceEquals(focused, restore) || ReferenceEquals(focused, fillers) || ReferenceEquals(focused, pauses) ||
            ReferenceEquals(focused, rewrite) || ReferenceEquals(focused, rewriteAs) || ReferenceEquals(focused, askClaude)) owner.Focus(FocusState.Keyboard);
    }

    private void EffectsChanged(object? sender, EventArgs args) => owner.DispatcherQueue.TryEnqueue(ApplyEffects);
    private void ApplyEffects()
    {
        flyout.AreOpenCloseAnimationsEnabled = Ui.EffectPolicy.Animations;
        if (owner.XamlRoot is null) return;
        foreach (var popup in VisualTreeHelper.GetOpenPopupsForXamlRoot(owner.XamlRoot))
            if (FindBar(popup.Child) is { } bar)
            {
                var surface = (SolidColorBrush)Ui.ThemeBrush(owner, "VcBgElevatedBrush");
                var opaque = Ui.EffectPolicy.OpaqueTransientSurfaces;
                bar.SystemBackdrop = null;
                bar.Background = opaque ? surface : new AcrylicBrush { TintColor = surface.Color, TintOpacity = 0.85, FallbackColor = surface.Color };
                bar.BorderBrush = Ui.ThemeBrush(owner, "VcLineStrongBrush");
                bar.BorderThickness = new(opaque ? 1 : 0);
                bar.RemoveHandler(UIElement.KeyDownEvent, escape);
                bar.AddHandler(UIElement.KeyDownEvent, escape, true);
            }
    }

    private AppBarButton Button(string label, Symbol symbol, Action action, bool labelled = false)
    {
        var button = new AppBarButton { Label = label, Icon = new SymbolIcon(symbol), IsCompact = !labelled,
            LabelPosition = labelled ? CommandBarLabelPosition.Default : CommandBarLabelPosition.Collapsed,
            Height = 40, MinHeight = 40 };
        AutomationProperties.SetName(button, label);
        button.Click += (_, _) => { Hide(); action(); };
        return button;
    }

    internal void Schedule(Action show)
    {
        timer.Stop();
        pending = show;
        timer.Start();
    }

    internal void Hide(bool focus = false)
    {
        timer.Stop(); pending = null;
        restoreFocus |= focus;
        flyout.Hide();
        if (focus && owner.IsLoaded) owner.Focus(FocusState.Keyboard);
    }

    private static void UpdateEditButton(AppBarButton button, AgentSuggestions.WorkspaceAction action, Func<AgentSuggestions.WorkspaceAction, string?> editReason)
    {
        var reason = editReason(action);
        button.IsEnabled = reason is null;
        ToolTipService.SetToolTip(button, reason ?? (action == AgentSuggestions.RestoreCuts ? "Restore Cuts (Shift+Backspace)" : action.Label));
        AutomationProperties.SetAutomationId(button, "Selection." + action.Id);
        AutomationProperties.SetHelpText(button, reason ?? "");
    }

    internal void Show(Rect selection, bool below, bool keyboard, bool editable, Func<AgentSuggestions.WorkspaceAction, string?> editReason, bool voiceLab, bool rewriteAvailable, string? existingClip,
        VoxClip.App.ViewModels.StoryVoiceActions? story = null, string? recordingPart = null, string? recordingPartReason = null)
    {
        restoreFocus = false;
        flyout.AreOpenCloseAnimationsEnabled = Ui.EffectPolicy.Animations;
        ToolTipService.SetToolTip(make, existingClip ?? "Make clip (Ctrl+Alt+K)");
        cut.IsEnabled = make.IsEnabled = editable;
        addRecordingPart.Label = recordingPart ?? "";
        addRecordingPart.Visibility = recordingPart is null ? Visibility.Collapsed : Visibility.Visible;
        addRecordingPart.IsEnabled = editable && string.IsNullOrEmpty(recordingPartReason);
        addRecordingPartReason.Label = recordingPartReason ?? "";
        addRecordingPartReason.Visibility = recordingPart is not null && !string.IsNullOrEmpty(recordingPartReason) ? Visibility.Visible : Visibility.Collapsed;
        AutomationProperties.SetName(addRecordingPart, recordingPart ?? "");
        AutomationProperties.SetHelpText(addRecordingPart, recordingPartReason ?? "");
        // Every ✦ Ask Claude entry opens Chat, which shows any AI setup or read-only gate inline (design §6.8).
        askClaude.Visibility = askSeparator.Visibility = CanAskClaude?.Invoke() == true ? Visibility.Visible : Visibility.Collapsed;
        var reason = AskClaudeReason?.Invoke();
        askClaude.IsEnabled = reason is null;
        ToolTipService.SetToolTip(askClaude, reason ?? "Ask Claude to edit these words: bleep, blur, a title, a rewrite…");
        AutomationProperties.SetHelpText(askClaude, reason ?? "");
        askClaudeReason.Label = reason ?? "";
        askClaudeReason.Visibility = reason is not null && askClaude.Visibility == Visibility.Visible ? Visibility.Visible : Visibility.Collapsed;
        UpdateEditButton(fillers, AgentSuggestions.CutFillers, editReason);
        UpdateEditButton(pauses, AgentSuggestions.TightenPauses, editReason);
        UpdateEditButton(restore, AgentSuggestions.RestoreCuts, editReason);
        rewrite.Visibility = separator.Visibility = voiceLab || story is not null ? Visibility.Visible : Visibility.Collapsed;
        rewrite.IsEnabled = story is null && editable && rewriteAvailable;
        ToolTipService.SetToolTip(rewrite, story?.RewriteReason ?? (rewriteAvailable ? "Rewrite… (Ctrl+R)" : "Rewrite is not available in this build."));
        ToolTipService.SetToolTip(rewriteAs, story?.RewriteReason);
        AutomationProperties.SetHelpText(rewrite, story?.RewriteReason ?? "");
        AutomationProperties.SetHelpText(rewriteAs, story?.RewriteReason ?? "");
        rewriteReason.Label = story?.RewriteReason ?? "";
        makePart.Label = story?.MakeSelected ?? "";
        rewriteReason.Visibility = makePart.Visibility = story is null ? Visibility.Collapsed : Visibility.Visible;
        makePart.IsEnabled = editable;
        var items = Tones?.Invoke() ?? [];
        tones.Items.Clear();
        foreach (var item in items)
        {
            var entry = new MenuFlyoutItem { Text = item.Label };
            ToolTipService.SetToolTip(entry, item.Detail);
            AutomationProperties.SetName(entry, item.Label);
            entry.Click += (_, _) => { Hide(); RewriteAs?.Invoke(item); };
            tones.Items.Add(entry);
        }
        rewriteAs.Visibility = story is not null || voiceLab && items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        rewriteAs.IsEnabled = story is null && editable && rewriteAvailable && items.Count > 0;
        flyout.ShowMode = keyboard ? FlyoutShowMode.Standard : FlyoutShowMode.Transient;
        flyout.ShowAt(owner, new FlyoutShowOptions
        {
            Position = new Point(Math.Clamp(selection.Left - 4, 0, Math.Max(0, owner.ActualWidth - 300)), below ? selection.Bottom + 8 : selection.Top - 8),
            Placement = below ? FlyoutPlacementMode.BottomEdgeAlignedLeft : FlyoutPlacementMode.TopEdgeAlignedLeft,
            ShowMode = flyout.ShowMode
        });
    }

    private void Escape(object sender, KeyRoutedEventArgs args)
    {
        if (args.Key != VirtualKey.Escape) return;
        Hide(true); args.Handled = true;
    }

    private static CommandBarFlyoutCommandBar? FindBar(DependencyObject? root)
    {
        if (root is CommandBarFlyoutCommandBar bar) return bar;
        if (root is null) return null;
        for (var index = 0; index < VisualTreeHelper.GetChildrenCount(root); index++)
            if (FindBar(VisualTreeHelper.GetChild(root, index)) is { } child) return child;
        return null;
    }
}
