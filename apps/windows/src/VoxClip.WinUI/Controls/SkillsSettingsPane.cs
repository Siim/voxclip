using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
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
    private readonly TextBlock preferenceError = Error("");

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
        root.Children.Add(preferenceError);
        root.Children.Add(rows);
        Content = root;
        Refresh();
    }

    internal void Refresh(bool focusEditor = false)
    {
        if (search.Text != model.Search) { search.Text = model.Search; return; }
        preferenceError.Visibility = Visibility.Collapsed;
        rows.Children.Clear();
        if (model.Store is null) rows.Children.Add(new TextBlock { Text = "The skill library is unavailable." });
        var matches = model.Matches;
        if (model.IsEditing && (model.Selected is null || !matches.Any(entry => entry.Name == model.Selected)))
            rows.Children.Add(Editor(model.Entry, focusEditor));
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
                if (model.Selected == entry.Name && model.IsEditing) rows.Children.Add(Editor(entry, focusEditor));
                else if (model.IsUnsaved(entry.Name))
                    rows.Children.Add(Button("Discard draft", () => { model.DiscardEdit(entry.Name); Refresh(); }));
            }
        }
        if (model.Error is { } error && !model.IsEditing) rows.Children.Add(Error(error));
    }

    private Grid Row(SkillLibrary.Entry entry)
    {
        var row = new Grid { ColumnSpacing = 8 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var toggle = new ToggleSwitch { IsOn = entry.Preference.Enabled, OnContent = "", OffContent = "", MinWidth = 0 };
        AutomationProperties.SetName(toggle, $"Enable {entry.Name}");
        row.Children.Add(toggle);
        var info = new StackPanel { Spacing = 2 };
        var title = new TextBlock { TextTrimming = TextTrimming.CharacterEllipsis };
        info.Children.Add(title);
        info.Children.Add(new TextBlock { Text = entry.Description, MaxLines = 1, TextTrimming = TextTrimming.CharacterEllipsis });
        var open = new Button { Content = info, HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left };
        open.Click += (_, _) =>
        {
            if (entry.Name == model.Selected) model.CloseEditor(); else model.Open(entry.Name);
            Refresh(focusEditor: model.IsEditing);
        };
        AutomationProperties.SetAutomationId(open, $"Settings.Skills.{entry.Name}");
        Grid.SetColumn(open, 1);
        row.Children.Add(open);
        var star = new Button();
        Grid.SetColumn(star, 2);
        row.Children.Add(star);
        var time = new TextBlock { Text = SkillsSettingsModel.DateLabel(model.Store?.Modified(entry)), VerticalAlignment = VerticalAlignment.Center };
        Grid.SetColumn(time, 3);
        row.Children.Add(time);
        var current = entry;
        var updating = false;
        void UpdatePreference(Control control, SkillLibrary.Preference preference)
        {
            var keyboardFocused = control.FocusState == FocusState.Keyboard;
            var error = model.SetPreference(current, preference);
            preferenceError.Text = error ?? "";
            preferenceError.Visibility = error is null ? Visibility.Collapsed : Visibility.Visible;
            current = model.Library.Entries.FirstOrDefault(item => item.Name == entry.Name) ?? current;
            UpdateRow();
            if (keyboardFocused && control.XamlRoot is { } root &&
                !ReferenceEquals(FocusManager.GetFocusedElement(root), control)) control.Focus(FocusState.Keyboard);
        }
        void UpdateRow()
        {
            updating = true;
            var state = model.RowState(current);
            title.Text = $"{current.Name} · {state}";
            AutomationProperties.SetName(open, $"{current.Name}, {state}, {current.Description}");
            star.Content = current.Preference.Starred ? "★" : "☆";
            AutomationProperties.SetName(star, $"{(current.Preference.Starred ? "Unstar" : "Star")} {current.Name}");
            toggle.IsOn = current.Preference.Enabled;
            updating = false;
        }
        star.Click += (_, _) => UpdatePreference(star, current.Preference with { Starred = !current.Preference.Starred });
        toggle.Toggled += (_, _) => { if (!updating) UpdatePreference(toggle, current.Preference with { Enabled = toggle.IsOn }); };
        UpdateRow();
        return row;
    }

    private StackPanel Editor(SkillLibrary.Entry? entry, bool focusEditor)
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
        // Frame 7: "← learned, approved <day>" beside each line an approved learning added.
        var learned = new StackPanel { Spacing = 2 };
        void ShowLearned()
        {
            learned.Children.Clear();
            foreach (var note in model.LearnedNotes(App.Learnings.Learnings))
            {
                var line = new TextBlock { Text = note.Text, TextWrapping = TextWrapping.Wrap, FontFamily = new FontFamily("Consolas"), Opacity = 0.8 };
                AutomationProperties.SetName(line, note.Spoken);
                AutomationProperties.SetAutomationId(line, $"Skills.learned.{note.Id}");
                learned.Children.Add(line);
            }
        }
        ShowLearned();
        editor.Children.Add(learned);
        if (focusEditor) markdown.Loaded += (_, _) => markdown.Focus(FocusState.Keyboard);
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
        markdown.TextChanged += (_, _) => { model.Markdown = markdown.Text; UpdateDraftControls(); ShowLearned(); };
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
