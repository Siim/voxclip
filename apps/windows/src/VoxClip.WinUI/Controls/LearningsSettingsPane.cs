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
    private readonly StackPanel rows = new() { Spacing = 12 };
    private readonly TextBlock message = Text("");
    private readonly Dictionary<string, Row> views = [];
    private string? revealed;

    internal LearningsSettingsPane(LearningsSettingsModel model, CancellationToken lifetime)
    {
        this.model = model;
        this.lifetime = lifetime;
        Content = rows;
        model.Reload();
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
        private Learning learning;
        private LearningRowState? shown;
        private string[] names = [];
        private bool updating;

        internal Border Border { get; }

        internal Row(LearningsSettingsPane pane, Learning learning)
        {
            this.pane = pane;
            this.learning = learning;
            rule = new TextBox { Text = learning.Rule, TextWrapping = TextWrapping.Wrap, MaxLength = 400 };
            // Leaving the box saves only a changed rule; the store's change event then updates this row in place.
            rule.LostFocus += (_, _) => pane.model.Reword(this.learning.Id, rule.Text);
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
            var editing = editable && pane.model.Busy != next.Id;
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
            details.Children.Clear();
            var chat = pane.model.OpenChat(next.ProjectId);
            foreach (var evidence in next.Evidence)
            {
                var label = LearningsSettingsModel.EvidenceLabel(evidence);
                if (chat is not null && evidence.ChangeId is { } changeId)
                {
                    var link = new HyperlinkButton { Content = label, Padding = new(0) };
                    AutomationProperties.SetName(link, $"Open the change: {evidence.Summary}");
                    link.Click += (_, _) => chat.RevealChange(evidence.TurnId, changeId);
                    details.Children.Add(link);
                }
                else details.Children.Add(Text(label, small: true));
            }
            if (state.Error is { } error) details.Children.Add(Text(error, small: true, live: true));
            if (state.Status is { } status)
            {
                var line = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
                line.Children.Add(Text(status, small: true, live: true));
                if (next.State == LearningState.Declined)
                    line.Children.Add(Button("Undo", () => { pane.model.UndoDecline(next.Id); pane.Refresh(); }, $"Undo decline for {next.Skill}"));
                details.Children.Add(line);
            }
            if (editable) details.Children.Add(pane.Actions(next, rule));
        }
    }

    /// <summary>Approve always sends the wording shown: the rule box is saved first, and a changed rule needs a new price.</summary>
    private StackPanel Actions(Learning learning, TextBox rule)
    {
        var panel = new StackPanel { Spacing = 4 };
        if (model.Busy == learning.Id) panel.Children.Add(Text($"Working the rule into {learning.Skill}…", small: true));
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        var verb = model.IsInterrupted(learning) ? "Try again" : "Approve";
        string? reason;
        if (model.Quote is { } quote && quote.Id == learning.Id && quote.Prepared.MaximumUsd is { } price)
        {
            panel.Children.Add(Text("Billed to your key.", small: true));
            reason = model.PriceReason(learning);
            buttons.Children.Add(Button(model.ApproveTitle(learning), () =>
            {
                model.Reword(learning.Id, rule.Text);
                _ = Run(model.ConfirmQuoteAsync(lifetime));
            },
                $"{verb} the rule for {learning.Skill}, up to {LearningsSettingsModel.Price(price)}", reason));
            buttons.Children.Add(Button("Not now", () => { model.CancelQuote(); Refresh(); }));
        }
        else
        {
            reason = model.ApproveReason(learning);
            buttons.Children.Add(Button(model.ApproveTitle(learning), () =>
            {
                model.Reword(learning.Id, rule.Text);
                if (model.Learnings.FirstOrDefault(item => item.Id == learning.Id) is { } current) _ = Run(model.ApproveAsync(current, lifetime));
            }, $"{verb} the rule for {learning.Skill}", reason));
            if (learning.State != LearningState.Declined)
                buttons.Children.Add(Button("Decline", () => { model.Decline(learning.Id); Refresh(); }, $"Decline the rule for {learning.Skill}"));
        }
        panel.Children.Add(buttons);
        if (reason is not null) panel.Children.Add(Text(reason, small: true));
        return panel;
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
