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
    private readonly LearningsSettingsModel model;
    private readonly CancellationToken lifetime;
    private readonly StackPanel rows = new() { Spacing = 12 };

    internal LearningsSettingsPane(LearningsSettingsModel model, CancellationToken lifetime)
    {
        this.model = model;
        this.lifetime = lifetime;
        Content = rows;
        model.Reload();
    }

    internal void Refresh()
    {
        rows.Children.Clear();
        if (model.LoadError is { } error) rows.Children.Add(Text(error));
        if (model.Learnings.Count == 0 && model.LoadError is null)
            rows.Children.Add(Text("No learnings yet. When you state a preference, or keep undoing the same kind of change, Claude may offer a rule for one of your skills here."));
        FrameworkElement? focused = null;
        foreach (var learning in model.Learnings.Reverse())
        {
            var row = Row(learning);
            rows.Children.Add(row);
            if (learning.Id == model.Focused) focused = row;
        }
        if (focused is not null) DispatcherQueue?.TryEnqueue(() => focused.StartBringIntoView(new() { VerticalAlignmentRatio = 0 }));
    }

    private Border Row(Learning learning)
    {
        var editable = learning.State != LearningState.Approved;
        var editing = editable && model.Busy != learning.Id;
        var panel = new StackPanel { Spacing = 6 };
        panel.Children.Add(Text(learning.CreatedAt.LocalDateTime.ToString("g"), small: true));
        var rule = new TextBox { Text = learning.Rule, TextWrapping = TextWrapping.Wrap, IsEnabled = editing, MaxLength = 400 };
        AutomationProperties.SetName(rule, $"Rule for {learning.Skill}");
        rule.LostFocus += (_, _) => { model.Reword(learning.Id, rule.Text); Refresh(); };
        rule.KeyDown += (_, args) =>
        {
            if (args.Key != Windows.System.VirtualKey.Enter) return;
            args.Handled = true;
            model.Reword(learning.Id, rule.Text);
            Refresh();
        };
        panel.Children.Add(rule);

        var skill = new ComboBox { Header = "Skill", IsEnabled = editing, MinWidth = 220 };
        foreach (var name in model.SkillNames.Append(learning.Skill).Distinct(StringComparer.Ordinal).Order(StringComparer.Ordinal)) skill.Items.Add(name);
        skill.SelectedItem = learning.Skill;
        AutomationProperties.SetName(skill, $"Skill for this rule, {learning.Skill}");
        skill.SelectionChanged += (_, _) =>
        {
            if (skill.SelectedItem is string name && name != learning.Skill) { model.Retarget(learning.Id, name); Refresh(); }
        };
        panel.Children.Add(skill);

        var chat = model.OpenChat(learning.ProjectId);
        foreach (var evidence in learning.Evidence)
        {
            var label = LearningsSettingsModel.EvidenceLabel(evidence);
            if (chat is not null && evidence.ChangeId is { } changeId)
            {
                var link = new HyperlinkButton { Content = label, Padding = new(0) };
                AutomationProperties.SetName(link, $"Open the change: {evidence.Summary}");
                link.Click += (_, _) => chat.RevealChange(evidence.TurnId, changeId);
                panel.Children.Add(link);
            }
            else panel.Children.Add(Text(label, small: true));
        }
        if (model.RowErrors.TryGetValue(learning.Id, out var rowError)) panel.Children.Add(Text(rowError, small: true, live: true));
        if (LearningsSettingsModel.StatusText(learning) is { } status)
        {
            var line = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            line.Children.Add(Text(status, small: true, live: true));
            if (learning.State == LearningState.Declined)
                line.Children.Add(Button("Undo", () => { model.UndoDecline(learning.Id); Refresh(); }, $"Undo decline for {learning.Skill}"));
            panel.Children.Add(line);
        }
        if (editable) panel.Children.Add(Actions(learning, rule));
        var border = new Border
        {
            Child = panel, Padding = new(12), CornerRadius = new(8), BorderThickness = new(learning.Id == model.Focused ? 2 : 1),
            BorderBrush = (Brush)Application.Current.Resources[learning.Id == model.Focused ? "AccentFillColorDefaultBrush" : "CardStrokeColorDefaultBrush"]
        };
        AutomationProperties.SetAutomationId(border, $"Learnings.{learning.Id}");
        return border;
    }

    /// <summary>Approve always sends the wording shown: the rule box is saved first, and a changed rule needs a new price.</summary>
    private StackPanel Actions(Learning learning, TextBox rule)
    {
        var panel = new StackPanel { Spacing = 4 };
        if (model.Busy == learning.Id) panel.Children.Add(Text($"Working the rule into {learning.Skill}…", small: true));
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        string? reason;
        if (model.Quote is { } quote && quote.Id == learning.Id && quote.Prepared.MaximumUsd is { } price)
        {
            panel.Children.Add(Text("Billed to your key.", small: true));
            reason = model.PriceReason(learning);
            buttons.Children.Add(Button($"Approve · up to {LearningsSettingsModel.Price(price)}", () =>
            {
                model.Reword(learning.Id, rule.Text);
                _ = Run(model.ConfirmQuoteAsync(lifetime));
            },
                $"Approve the rule for {learning.Skill}, up to {LearningsSettingsModel.Price(price)}", reason));
            buttons.Children.Add(Button("Not now", () => { model.CancelQuote(); Refresh(); }));
        }
        else
        {
            reason = model.ApproveReason(learning);
            buttons.Children.Add(Button("Approve", () =>
            {
                model.Reword(learning.Id, rule.Text);
                if (model.Learnings.FirstOrDefault(item => item.Id == learning.Id) is { } current) _ = Run(model.ApproveAsync(current, lifetime));
            }, $"Approve the rule for {learning.Skill}", reason));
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
