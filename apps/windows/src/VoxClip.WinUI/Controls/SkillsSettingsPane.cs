using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.Controls;

internal sealed class SkillsSettingsPane : UserControl
{
    private readonly SkillsSettingsModel model;
    private readonly StackPanel rows = new() { Spacing = 8 };
    private readonly TextBox search = new() { PlaceholderText = "Search skills" };

    internal SkillsSettingsPane(SkillsSettingsModel model)
    {
        this.model = model;
        var root = new StackPanel { Spacing = 10 };
        var toolbar = new Grid { ColumnSpacing = 8 };
        toolbar.ColumnDefinitions.Add(new ColumnDefinition { Width = new(1, GridUnitType.Star) });
        toolbar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        AutomationProperties.SetName(search, "Search skills");
        search.TextChanged += (_, _) => { model.Search = search.Text; Refresh(); };
        toolbar.Children.Add(search);
        var create = Button("+ New skill", () => { model.OpenDraft(SkillEditorStore.Template); Refresh(); });
        create.IsEnabled = model.Store is not null;
        Grid.SetColumn(create, 1);
        toolbar.Children.Add(create);
        root.Children.Add(toolbar);
        root.Children.Add(rows);
        Content = root;
        Refresh();
    }

    internal void Refresh()
    {
        if (search.Text != model.Search) { search.Text = model.Search; return; }
        rows.Children.Clear();
        if (model.Store is null) rows.Children.Add(new TextBlock { Text = "The skill library is unavailable." });
        var matches = model.Matches;
        if (model.IsEditing && (model.Selected is null || !matches.Any(entry => entry.Name == model.Selected)))
            rows.Children.Add(Editor(model.Entry));
        foreach (var draft in model.Drafts)
        {
            var draftRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            draftRow.Children.Add(Button($"{draft.Title} · Unsaved", () => { model.ReopenDraft(draft.Id); Refresh(); }));
            draftRow.Children.Add(Button("Discard draft", () => { model.DiscardDraft(draft.Id); Refresh(); }));
            rows.Children.Add(draftRow);
        }
        if (matches.Count == 0 && model.Search.Length > 0) rows.Children.Add(new TextBlock { Text = "No matching skills" });
        foreach (var category in SkillLibrary.Categories)
        {
            var group = matches.Where(entry => entry.Category == category).ToArray();
            if (group.Length == 0) continue;
            var heading = new TextBlock { Text = category };
            AutomationProperties.SetHeadingLevel(heading, AutomationHeadingLevel.Level3);
            rows.Children.Add(heading);
            foreach (var entry in group)
            {
                rows.Children.Add(Row(entry));
                if (model.Selected == entry.Name && model.IsEditing) rows.Children.Add(Editor(entry));
                else if (model.IsUnsaved(entry.Name))
                    rows.Children.Add(Button("Discard draft", () => { model.DiscardEdit(entry.Name); Refresh(); }));
            }
        }
        if (model.Error is { } error && !model.IsEditing) rows.Children.Add(Error(error));
    }

    private Grid Row(SkillLibrary.Entry entry)
    {
        var row = new Grid { ColumnSpacing = 8 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new(1, GridUnitType.Star) });
        for (var index = 0; index < 3; index++) row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var state = model.RowState(entry);
        var info = new StackPanel { Spacing = 2 };
        info.Children.Add(new TextBlock { Text = $"{entry.Name} · {state}", TextTrimming = TextTrimming.CharacterEllipsis });
        info.Children.Add(new TextBlock { Text = entry.Description, MaxLines = 1, TextTrimming = TextTrimming.CharacterEllipsis });
        var open = new Button { Content = info, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left };
        open.Click += (_, _) => { if (entry.Name == model.Selected) model.CloseEditor(); else model.Open(entry.Name); Refresh(); };
        AutomationProperties.SetName(open, $"{entry.Name}, {state}, {entry.Description}");
        AutomationProperties.SetAutomationId(open, $"Settings.Skills.{entry.Name}");
        row.Children.Add(open);
        var time = new TextBlock { Text = SkillsSettingsModel.DateLabel(model.Store?.Modified(entry)), VerticalAlignment = VerticalAlignment.Center };
        Grid.SetColumn(time, 1);
        row.Children.Add(time);
        var star = Button(entry.Preference.Starred ? "★" : "☆", () =>
        {
            model.SetPreference(entry, entry.Preference with { Starred = !entry.Preference.Starred });
            Refresh();
        });
        AutomationProperties.SetName(star, $"{(entry.Preference.Starred ? "Unstar" : "Star")} {entry.Name}");
        Grid.SetColumn(star, 2);
        row.Children.Add(star);
        var toggle = new ToggleSwitch { IsOn = entry.Preference.Enabled, OnContent = "", OffContent = "", MinWidth = 0 };
        AutomationProperties.SetName(toggle, $"Enable {entry.Name}");
        toggle.Toggled += (_, _) => { model.SetPreference(entry, entry.Preference with { Enabled = toggle.IsOn }); Refresh(); };
        Grid.SetColumn(toggle, 3);
        row.Children.Add(toggle);
        return row;
    }

    private StackPanel Editor(SkillLibrary.Entry? entry)
    {
        var editor = new StackPanel { Spacing = 6, Padding = new(8) };
        if (entry is null) editor.Children.Add(new TextBlock { Text = "New skill · Unsaved" });
        var markdown = new TextBox
        {
            Text = model.Markdown, AcceptsReturn = true, MinHeight = 160, MaxHeight = 320,
            TextWrapping = TextWrapping.Wrap, FontFamily = new FontFamily("Consolas"),
        };
        AutomationProperties.SetName(markdown, "Skill Markdown");
        editor.Children.Add(markdown);
        var versionButtons = new List<Button>();
        if (entry is { Bases.Count: > 0 }) editor.Children.Add(new TextBlock { Text = $"extends: {string.Join(", ", entry.Bases)}" });
        if (model.Versions.Count > 0 || entry?.HasShipped == true)
        {
            var versions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            versions.Children.Add(new TextBlock { Text = "Versions:" });
            foreach (var version in model.Versions)
            {
                var button = Button($"v{version.Number} {SkillsSettingsModel.DateLabel(version.Modified)}", () => { model.Restore(version.Number); Refresh(); });
                versionButtons.Add(button);
                AutomationProperties.SetName(button, $"Restore version {version.Number}");
                versions.Children.Add(button);
            }
            if (entry?.HasShipped == true) versions.Children.Add(new TextBlock { Text = "Shipped" });
            editor.Children.Add(new ScrollViewer { Content = versions, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled });
        }
        if (model.Error is { } error) editor.Children.Add(Error(error));
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        Button? reset = null;
        if (entry?.HasShipped == true)
        {
            reset = Button("Reset to shipped", () => { model.Reset(); Refresh(); });
            actions.Children.Add(reset);
        }
        actions.Children.Add(Button("Close editor", () => { model.CloseEditor(); Refresh(); }));
        var discard = Button("Discard draft", () => { model.DiscardCurrentDraft(); Refresh(); });
        actions.Children.Add(discard);
        actions.Children.Add(Button("Save", () => { model.Save(); Refresh(); }));
        editor.Children.Add(actions);
        void UpdateDraftControls()
        {
            discard.Visibility = model.HasUnsaved ? Visibility.Visible : Visibility.Collapsed;
            foreach (var button in versionButtons) button.IsEnabled = !model.HasUnsaved;
            if (reset is not null) reset.IsEnabled = entry?.IsOverride == true && !model.HasUnsaved;
        }
        markdown.TextChanged += (_, _) => { model.Markdown = markdown.Text; UpdateDraftControls(); };
        UpdateDraftControls();
        return editor;
    }

    private static TextBlock Error(string text)
    {
        var message = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap };
        AutomationProperties.SetLiveSetting(message, AutomationLiveSetting.Polite);
        return message;
    }

    private static Button Button(string label, Action click)
    {
        var button = new Button { Content = label };
        button.Click += (_, _) => click();
        return button;
    }
}
