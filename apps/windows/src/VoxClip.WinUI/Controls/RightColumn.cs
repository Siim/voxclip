using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using System.Runtime.CompilerServices;
using VoxClip.App.ViewModels;

namespace VoxClip.App.Controls;

internal sealed class RightColumn : Grid
{
    private static readonly ConditionalWeakTable<EditorViewModel, RightColumn> hosts = new();
    private readonly Border fade = new() { Height = 12, VerticalAlignment = VerticalAlignment.Bottom, IsHitTestVisible = false };
    private readonly Grid surface = new();
    private readonly CaptionsPanel captions;
    private readonly FrameworkElement transcript;
    private readonly ScrollViewer? music;
    private readonly RightColumnTabs tabs;
    private readonly SelectorBar selector = new();
    private readonly ScrollViewer tabScroll;
    private readonly MenuFlyout compactTabs = new();
    private readonly DropDownButton panelMenu = new()
    {
        Content = "Transcript & panels", Visibility = Visibility.Collapsed,
        HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Left, Margin = new(8, 0, 8, 4),
    };
    private bool syncingTabs;
    private RewritePanel? rewrite;
    private InlineEditorJob? job;
    private readonly TextBlock heading = Ui.Text("Transcript", "BodyStrongTextBlockStyle");
    private readonly TextBlock context = Ui.Text("");
    private PicturePanel? picture;
    private readonly Border titleAccessory = new() { VerticalAlignment = VerticalAlignment.Center, Visibility = Visibility.Collapsed };
    private readonly DirectorPanel director = new();
    private readonly Button startRewrite = new() { Content = "Rewrite…", Margin = new(12) };
    private readonly DirectorPanel voice = new();

    internal event EventHandler? SourcePlaybackRequested;
    internal static void RequestSourcePlayback(EditorViewModel editor)
    {
        if (hosts.TryGetValue(editor, out var host)) host.SourcePlaybackRequested?.Invoke(host, EventArgs.Empty);
    }

    internal Control FocusTarget => tabs.Selected switch
    {
        RightColumnTabs.Captions => captions.FocusTarget,
        "Rewrite" => director.FocusTarget ?? selector,
        "Voice" => voice.FocusTarget ?? selector,
        "Picture" => Picture.FocusTarget,
        _ => job is { } current && current.JobLabel == tabs.Selected ? current.FocusTarget : selector,
    };

    internal PicturePanel Picture => picture ??= NewPicture();
    private PicturePanel NewPicture()
    {
        var panel = new PicturePanel(captions.Editor);
        Attach(panel);
        titleAccessory.Child = panel.TitleCompare;
        panel.TitleChanged += (_, _) => RefreshHeader();
        return panel;
    }

    internal bool IsTranscript => tabs.Selected == RightColumnTabs.Transcript;
    private bool transcriptBodyAllowed = true;

    internal void AllowTranscriptBody(bool allowed)
    {
        transcriptBodyAllowed = allowed;
        transcript.Visibility = IsTranscript && allowed ? Visibility.Visible : Visibility.Collapsed;
    }
    internal bool ShowsPicture => tabs.Selected == "Picture";
    internal RightColumn(CaptionsPanel captions, MusicSection? musicSection, FrameworkElement transcript, Func<Task> openRewrite)
    {
        this.captions = captions;
        this.transcript = transcript;
        startRewrite.Click += async (_, _) => await openRewrite();
        director.Show(startRewrite);
        tabs = new(musicSection is not null);
        if (musicSection is not null) music = new ScrollViewer { Content = musicSection, Padding = new(12) };
        hosts.Remove(captions.Editor); hosts.Add(captions.Editor, this);
        RowDefinitions.Add(new() { Height = GridLength.Auto });
        RowDefinitions.Add(new() { Height = GridLength.Auto });
        RowDefinitions.Add(new() { Height = new(1, GridUnitType.Star) });
        var header = new Grid { Padding = new(16, 4, 8, 4), ColumnSpacing = 8 };
        header.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        header.ColumnDefinitions.Add(new() { Width = new(1, GridUnitType.Star) });
        header.ColumnDefinitions.Add(new() { Width = GridLength.Auto });
        header.Children.Add(heading); SetColumn(context, 1); header.Children.Add(context);
        SetColumn(titleAccessory, 2); header.Children.Add(titleAccessory);
        context.TextTrimming = TextTrimming.CharacterEllipsis; context.TextWrapping = TextWrapping.NoWrap; context.FontSize = 12;
        Children.Add(header);
        selector.SelectionChanged += (_, _) =>
        {
            if (!syncingTabs && selector.SelectedItem?.Tag is string tab) Select(tab);
        };
        tabScroll = new ScrollViewer { Content = selector, HorizontalScrollMode = ScrollMode.Enabled,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto, VerticalScrollMode = ScrollMode.Disabled };
        SetRow(tabScroll, 1); Children.Add(tabScroll);
        panelMenu.Flyout = compactTabs;
        AutomationProperties.SetAutomationId(panelMenu, "Panel.Menu");
        compactTabs.Opening += (_, _) =>
        {
            compactTabs.Items.Clear();
            foreach (var tab in tabs.Available)
            {
                var menuItem = new RadioMenuFlyoutItem { Text = PanelLabel(tab), GroupName = "StagePanels", IsChecked = tab == tabs.Selected };
                AutomationProperties.SetAutomationId(menuItem, "Panel." + tab);
                menuItem.Click += (_, _) => Select(tab);
                compactTabs.Items.Add(menuItem);
            }
        };
        SetRow(panelMenu, 1); Children.Add(panelMenu);
        foreach (var element in new FrameworkElement[] { header, tabScroll, panelMenu })
            element.SizeChanged += (_, _) => ChromeSizeChanged?.Invoke(this, EventArgs.Empty);
        Attach(transcript); Attach(captions); Attach(director); Attach(voice);
        if (music is not null) Attach(music);
        SetRow(surface, 2); SetRow(fade, 2);
        Children.Add(surface);
        surface.SizeChanged += (_, _) => ConstrainActivePanel();
        Children.Add(fade);
        Loaded += (_, _) =>
        {
            captions.Editor.Changed -= EditorChanged; captions.Editor.Changed += EditorChanged;
            App.Services.SettingsChanged -= EditorChanged; App.Services.SettingsChanged += EditorChanged;
            RefreshHeader();
        };
        Unloaded += (_, _) =>
        {
            captions.Editor.Changed -= EditorChanged; App.Services.SettingsChanged -= EditorChanged;
            job?.RequestClose();
        };
        ActualThemeChanged += (_, _) => UpdateFade();
        UpdateFade();
    }

    internal double ChromeHeight => RowDefinitions[0].ActualHeight + RowDefinitions[1].ActualHeight;
    internal event EventHandler? ChromeSizeChanged;
    internal event EventHandler? TabRequested;

    internal void ConstrainActivePanel()
    {
        if (tabs.Selected == RightColumnTabs.Captions) captions.ConstrainHeight(surface.ActualHeight);
    }

    private void Attach(UIElement panel) { panel.Visibility = Visibility.Collapsed; surface.Children.Add(panel); }

    internal void ShowRewrite(RewritePanel panel)
    {
        rewrite = panel;
        director.Show(rewrite);
        tabs.Open("Rewrite"); RefreshHeader();
    }

    internal bool RevealRewrite(RewritePanel panel) => ReferenceEquals(rewrite, panel) && Select("Rewrite");
    internal string? HeldJobLabel => job?.JobLabel;

    internal void CloseRewrite()
    {
        rewrite = null;
        director.Show(startRewrite);
        tabs.Close("Rewrite"); RefreshHeader();
    }

    private bool CloseJob() => job is null || job.RequestClose();
    internal void SetCompactTabs(bool compact)
    {
        var visibility = compact ? Visibility.Visible : Visibility.Collapsed;
        if (panelMenu.Visibility == visibility) return;
        if (!compact) compactTabs.Hide();
        panelMenu.Visibility = visibility;
        tabScroll.Visibility = compact ? Visibility.Collapsed : Visibility.Visible;
    }

    internal void ShowCaptions() => Select(RightColumnTabs.Captions);
    internal void ShowMusic() => Select(RightColumnTabs.Music);
    internal bool ShowPicture() => captions.Editor.Picture.IsAvailable && Select("Picture");

    internal bool Select(string tab, bool requested = true)
    {
        if (!tabs.Select(tab)) return false;
        if (tab == "Voice" && (voice.Content is not DirectorVoiceSteps steps || steps.ShowsStory != captions.Editor.IsStoryClip))
            voice.Show(new DirectorVoiceSteps(captions.Editor));
        RefreshHeader();
        if (requested) TabRequested?.Invoke(this, EventArgs.Empty);
        return true;
    }

    private void EditorChanged(object? sender, EventArgs args) => Select(tabs.Selected, requested: false);

    private void RefreshHeader()
    {
        tabs.SetAvailable("Voice", App.Services.VoiceLabEnabled || captions.Editor.IsStoryClip);
        tabs.SetAvailable("Picture", captions.Editor.Picture.IsAvailable);
        syncingTabs = true;
        try
        {
            if (!selector.Items.Select(item => item.Tag as string).SequenceEqual(tabs.Available))
            {
                selector.Items.Clear();
                foreach (var tab in tabs.Available)
                {
                    var item = new SelectorBarItem { Text = PanelLabel(tab), Tag = tab };
                    AutomationProperties.SetAutomationId(item, "Panel." + tab);
                    selector.Items.Add(item);
                }
            }
            selector.SelectedItem = selector.Items.First(item => Equals(item.Tag, tabs.Selected));
        }
        finally { syncingTabs = false; }
        UIElement? active = RightColumnTabs.Pane(tabs.Selected, transcriptBodyAllowed) switch
        {
            null => null,
            RightColumnTabs.Transcript => transcript,
            RightColumnTabs.Captions => captions, RightColumnTabs.Music => music,
            "Voice" => voice, "Rewrite" => director, "Picture" => Picture, _ => job,
        };
        foreach (var child in surface.Children) child.Visibility = child == active ? Visibility.Visible : Visibility.Collapsed;
        ConstrainActivePanel();
        heading.Text = PanelLabel(tabs.Selected);
        startRewrite.IsEnabled = captions.Editor.HasTranscript && !captions.Editor.IsStoryClip && !captions.Editor.IsReadOnly && !captions.Editor.Busy;
        var look = ShowsPicture ? picture!.TitleLook : null;
        titleAccessory.Visibility = look is null ? Visibility.Collapsed : Visibility.Visible;
        context.Text = captions.Editor.Project.Edits.ActiveClipId is { } id
            ? "Clip " + captions.Editor.Clips.FirstOrDefault(clip => clip.Id == id)?.Number + (look is null ? "" : " · " + look) : "Full Take";
    }

    private static string PanelLabel(string tab) => tab == "Picture" ? "Look" : tab;

    internal static bool TryShow(EditorViewModel editor, InlineEditorJob next)
    {
        if (!hosts.TryGetValue(editor, out var host) || !host.CloseJob()) return false;
        host.job = next;
        next.Dismissed += host.JobDismissed;
        host.Attach(next);
        host.tabs.Open(next.JobLabel); host.RefreshHeader();
        return true;
    }

    internal static void RevealJob(EditorViewModel editor, InlineEditorJob panel)
    {
        if (hosts.TryGetValue(editor, out var host) && ReferenceEquals(host.job, panel) && host.Select(panel.JobLabel))
            panel.FocusTarget.Focus(FocusState.Programmatic);
    }

    private void JobDismissed(object? sender, EventArgs args)
    {
        if (sender is not InlineEditorJob previous) return;
        previous.Dismissed -= JobDismissed;
        if (!ReferenceEquals(job, previous)) return;
        var wasSelected = tabs.Selected == previous.JobLabel;
        job = null; tabs.Close(previous.JobLabel);
        surface.Children.Remove(previous); RefreshHeader();
        if (wasSelected) FocusTarget.Focus(FocusState.Programmatic);
    }

    private void UpdateFade()
    {
        var color = ((SolidColorBrush)Ui.ThemeBrush(this, "VcBgSurfaceBrush")).Color;
        var clear = color; clear.A = 0;
        fade.Background = new LinearGradientBrush { StartPoint = new(0, 0), EndPoint = new(0, 1), GradientStops = { new() { Color = clear, Offset = 0 }, new() { Color = color, Offset = 1 } } };
    }
}
