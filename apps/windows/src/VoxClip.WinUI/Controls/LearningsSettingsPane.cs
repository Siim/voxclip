using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;

namespace VoxClip.App.Controls;

/// <summary>Settings → Learnings (#113): every rule Claude offered, rewordable inline, with its skill, evidence, Approve and Decline.</summary>
internal sealed class LearningsSettingsPane : UserControl
{
    private const string EmptyText =
        "No learnings yet. When you state a preference, or keep undoing the same kind of change, Claude may offer a rule for one of your skills here.";
    private readonly LearningsSettingsModel model;
    private readonly CancellationToken lifetime;
    /// <summary>Ends when the window closes or the window replaces this pane with another Settings tab.</summary>
    private readonly CancellationTokenSource open;
    private readonly StackPanel rows = new() { Spacing = 12 };
    private readonly TextBlock message = Text("");
    private readonly Dictionary<string, Row> views = [];
    private string? revealed;

    internal LearningsSettingsPane(LearningsSettingsModel model, CancellationToken lifetime)
    {
        this.model = model;
        this.lifetime = lifetime;
        open = CancellationTokenSource.CreateLinkedTokenSource(lifetime);
        Content = rows;
        model.Reload();
    }

    /// <summary>The window is about to show another Settings tab: a save queued by the rule box losing focus then does nothing.</summary>
    internal void Close()
    {
        open.Cancel();
        open.Dispose();
    }

    /// <summary>
    /// Updates the rows in place. A row's rule box and skill picker are never recreated, so typing and focus survive a reword or a
    /// new offer, and its status, evidence and actions are rebuilt only when they change, so the next click target survives too.
    /// </summary>
    internal void Refresh()
    {
        var text = model.LoadError ?? (model.Learnings.Count == 0 ? EmptyText : null);
        message.Text = text ?? "";
        if (text is null) rows.Children.Remove(message);
        else if (!rows.Children.Contains(message)) rows.Children.Insert(0, message);
        var learnings = model.Learnings.Reverse().ToArray();
        var ids = learnings.Select(learning => learning.Id).ToHashSet(StringComparer.Ordinal);
        foreach (var gone in views.Keys.Where(id => !ids.Contains(id)).ToArray())
        {
            rows.Children.Remove(views[gone].Border);
            views.Remove(gone);
        }
        var offset = text is null ? 0 : 1;
        for (var index = 0; index < learnings.Length; index++)
        {
            var learning = learnings[index];
            var position = index + offset;
            if (!views.TryGetValue(learning.Id, out var view))
            {
                view = new Row(this, learning);
                views[learning.Id] = view;
                rows.Children.Insert(Math.Min(position, rows.Children.Count), view.Border);
            }
            else if (rows.Children.IndexOf(view.Border) is var current && current != position)
            {
                rows.Children.RemoveAt(current);
                rows.Children.Insert(Math.Min(position, rows.Children.Count), view.Border);
            }
            view.Update(learning);
        }
        if (model.Focused == revealed) return;
        revealed = model.Focused;
        if (revealed is { } id && views.TryGetValue(id, out var focused))
            DispatcherQueue?.TryEnqueue(() => focused.Border.StartBringIntoView(new() { VerticalAlignmentRatio = 0 }));
    }

    /// <summary>One rule. Its rule box and skill picker live as long as the row; the details below them follow <see cref="LearningRowState"/>.</summary>
    private sealed class Row
    {
        private readonly LearningsSettingsPane pane;
        private readonly TextBlock created = Text("", small: true);
        private readonly TextBox rule;
        private readonly ComboBox skill = new() { Header = "Skill", MinWidth = 220 };
        private readonly StackPanel details = new() { Spacing = 6 };
        private readonly StackPanel statusLine = new() { Orientation = Orientation.Horizontal, Spacing = 8 };
        private readonly StackPanel buttons = new() { Orientation = Orientation.Horizontal, Spacing = 8 };
        private readonly Dictionary<string, UIElement> parts = [];
        private readonly Dictionary<string, UIElement> statusParts = [];
        private readonly Dictionary<string, UIElement> buttonParts = [];
        private Learning learning;
        private LearningRowState? shown;
        // The offer the Allow button rendered: a click grants exactly it (#112).
        private AgentChatViewModel.PricedOffer? allowOffer;
        private string[] names = [];
        private bool updating;

        internal Border Border { get; }

        internal Row(LearningsSettingsPane pane, Learning learning)
        {
            this.pane = pane;
            this.learning = learning;
            rule = new TextBox { Text = learning.Rule, TextWrapping = TextWrapping.Wrap, MaxLength = 400 };
            // Leaving the box saves only a changed rule; the store's change event then updates this row in place.
            // Leaving the box saves after the current input completes, so a click that moved the focus lands on the button it pressed.
            rule.LostFocus += (_, _) =>
            {
                var id = this.learning.Id;
                var text = rule.Text;
                if (pane.open.IsCancellationRequested) return;
                var live = pane.open.Token;
                if (pane.DispatcherQueue?.TryEnqueue(() => pane.model.RewordQueued(id, text, live)) != true) pane.model.RewordQueued(id, text, live);
            };
            rule.KeyDown += (_, args) =>
            {
                if (args.Key != Windows.System.VirtualKey.Enter) return;
                args.Handled = true;
                pane.model.Reword(this.learning.Id, rule.Text);
            };
            skill.SelectionChanged += (_, _) =>
            {
                if (!updating && skill.SelectedItem is string name && name != this.learning.Skill) pane.model.Retarget(this.learning.Id, name);
            };
            var panel = new StackPanel { Spacing = 6 };
            panel.Children.Add(created);
            panel.Children.Add(rule);
            panel.Children.Add(skill);
            panel.Children.Add(details);
            Border = new Border { Child = panel, Padding = new(12), CornerRadius = new(8) };
            AutomationProperties.SetAutomationId(Border, $"Learnings.{learning.Id}");
        }

        internal void Update(Learning next)
        {
            learning = next;
            var editable = next.State != LearningState.Approved;
            var editing = editable && pane.model.Busy != next.Id && pane.model.CheckingReason(next) is null;
            // The creator's typing wins: the box takes the saved rule only while nobody is editing it.
            if (rule.FocusState == FocusState.Unfocused && rule.Text != next.Rule) rule.Text = next.Rule;
            rule.IsEnabled = editing;
            skill.IsEnabled = editing;
            AutomationProperties.SetName(rule, $"Rule for {next.Skill}");
            AutomationProperties.SetName(skill, $"Skill for this rule, {next.Skill}");
            updating = true;
            try
            {
                var choices = pane.model.SkillNames.Append(next.Skill).Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal).ToArray();
                if (!choices.SequenceEqual(names, StringComparer.Ordinal))
                {
                    names = choices;
                    skill.Items.Clear();
                    foreach (var name in names) skill.Items.Add(name);
                }
                if (!Equals(skill.SelectedItem, next.Skill)) skill.SelectedItem = next.Skill;
            }
            finally { updating = false; }
            var state = pane.model.RowState(next);
            if (state == shown) return;
            shown = state;
            created.Text = next.CreatedAt.LocalDateTime.ToString("g");
            Border.BorderThickness = new(state.Focused ? 2 : 1);
            Border.BorderBrush = (Brush)Application.Current.Resources[state.Focused ? "AccentFillColorDefaultBrush" : "CardStrokeColorDefaultBrush"];
            // Each part keeps its key, so an error clearing or a status change updates the row in place and never replaces the button
            // the creator is about to click.
            KeyedParts.Reconcile(details.Children, parts, LearningsSettingsModel.DetailKeys(state), Create, (key, part) => Show(key, part, state));
        }

        private UIElement Create(string key)
        {
            if (key.StartsWith("evidence:", StringComparison.Ordinal))
            {
                var evidence = LearningsSettingsModel.EvidenceAt(learning, key);
                var label = LearningsSettingsModel.EvidenceLabel(evidence);
                if (pane.model.OpenChat(learning.ProjectId) is not { } chat || evidence.ChangeId is not { } changeId) return Text(label, small: true);
                var link = new HyperlinkButton { Content = label, Padding = new(0) };
                AutomationProperties.SetName(link, $"Open the change: {LearningsSettingsModel.OneLine(evidence.Summary)}");
                link.Click += (_, _) => chat.RevealChange(evidence.TurnId, changeId);
                return link;
            }
            return key switch
            {
                "error" => Text("", small: true, live: true),
                "status" => statusLine,
                "buttons" => buttons,
                _ => Text("", small: true)
            };
        }

        private void Show(string key, UIElement part, LearningRowState state)
        {
            switch (key)
            {
                case "error": Say((TextBlock)part, state.Error!); break;
                case "status":
                    KeyedParts.Reconcile(statusLine.Children, statusParts, LearningsSettingsModel.StatusKeys(state), status => status == "undo"
                        ? Button("Undo", () => { pane.model.UndoDecline(learning.Id); pane.Refresh(); })
                        : Text("", small: true, live: true), (status, item) =>
                        {
                            if (status == "undo")
                            {
                                AutomationProperties.SetName(item, $"Undo decline for {learning.Skill}");
                                ((Button)item).IsEnabled = !state.Checking;
                            }
                            else Say((TextBlock)item, state.Status!);
                        });
                    break;
                case "working": ((TextBlock)part).Text = $"Working the rule into {learning.Skill}…"; break;
                case "billed": ((TextBlock)part).Text = "Billed to your key."; break;
                case "buttons": KeyedParts.Reconcile(buttons.Children, buttonParts, LearningsSettingsModel.ButtonKeys(state), CreateButton, (name, item) => ShowButton(name, (Button)item, state)); break;
                case "reason": ((TextBlock)part).Text = state.Reason!; break;
            }
        }

        private UIElement CreateButton(string key) => key switch
        {
            // Approve reads the row as it is when clicked: the rule box is saved first, and a shown price is confirmed.
            "approve" => Button("", () => _ = pane.Run(pane.model.Quote?.Id == learning.Id
                ? pane.model.ConfirmDraftAsync(learning.Id, rule.Text, pane.lifetime)
                : pane.model.ApproveDraftAsync(learning.Id, rule.Text, pane.lifetime))),
            "notNow" => Button("Not now", () => { pane.model.CancelQuote(); pane.Refresh(); }),
            // The rule's own binding asks first, on its line (#112); Approve then shows the price.
            "allow" => Button("", () =>
            {
                if (allowOffer is { } offer) _ = pane.Run(pane.model.AllowAsync(learning.Id, offer, pane.lifetime));
            }),
            _ => Button("Decline", () => { pane.model.Decline(learning.Id); pane.Refresh(); })
        };

        private void ShowButton(string key, Button button, LearningRowState state)
        {
            switch (key)
            {
                case "approve":
                    var verb = pane.model.IsInterrupted(learning) ? "Try again" : "Approve";
                    var price = state.Price is { } amount ? $", up to {LearningsSettingsModel.Price(amount)}" : "";
                    button.Content = pane.model.ApproveTitle(learning);
                    button.IsEnabled = state.Reason is null;
                    AutomationProperties.SetName(button, $"{verb} the rule for {learning.Skill}{price}");
                    AutomationProperties.SetHelpText(button, state.Reason ?? "");
                    break;
                case "allow":
                    allowOffer = state.Offer;
                    button.Content = $"Allow {state.Allow} for This Thread";
                    button.IsEnabled = state.AllowReason is null;
                    AutomationProperties.SetName(button, $"Allow {state.Allow} for this thread");
                    AutomationProperties.SetHelpText(button, state.AllowReason ?? "");
                    break;
                case "decline":
                    AutomationProperties.SetName(button, $"Decline the rule for {learning.Skill}");
                    button.IsEnabled = !state.Checking;
                    AutomationProperties.SetHelpText(button, state.Checking ? state.Reason ?? "" : "");
                    break;
            }
        }

        /// <summary>Updates a live text in place and tells Narrator it changed.</summary>
        private static void Say(TextBlock block, string text)
        {
            if (block.Text == text) return;
            block.Text = text;
            FrameworkElementAutomationPeer.CreatePeerForElement(block)?.RaiseAutomationEvent(AutomationEvents.LiveRegionChanged);
        }
    }

    private async Task Run(Task work)
    {
        Refresh();
        await work;
        Refresh();
    }

    private static TextBlock Text(string text, bool small = false, bool live = false)
    {
        var block = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap, Opacity = small ? 0.8 : 1 };
        if (small) block.Style = (Style)Application.Current.Resources["CaptionTextBlockStyle"];
        if (live) AutomationProperties.SetLiveSetting(block, AutomationLiveSetting.Polite);
        return block;
    }

    private static Button Button(string label, Action click, string? accessibleName = null, string? reason = null)
    {
        var button = new Button { Content = label, IsEnabled = reason is null };
        if (accessibleName is not null) AutomationProperties.SetName(button, accessibleName);
        if (reason is not null) AutomationProperties.SetHelpText(button, reason);
        button.Click += (_, _) => click();
        return button;
    }
}
