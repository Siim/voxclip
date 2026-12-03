using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using VoxClip.App.Controls;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Clips;
using Windows.System;

namespace VoxClip.App.Pages;

/// <summary>The "Rewrite as" strip (design §6.3.1) in the editor: the scope bar's tone row (a menu, with "+ Save as my tone" naming the
/// field's text inline), the selection flyout's and clip rows' "Rewrite as", and Rewrite opened on the asked words at once.</summary>
public sealed partial class EditorPage
{
    private RewritePanel? rewritePanel;
    private readonly HashSet<string> announcedUnappliedRewrites = [];
    private (UnappliedRewriteNotice Notice, string? Reason)[] shownUnappliedRewrites = [];
    private bool canDiscardUnappliedRewrite;

    internal void OpenUnappliedRewrite(UnappliedRewriteNotice notice) =>
        _ = RunAsync(() => ViewModel.BringBackRewrite(notice) ? OpenRewriteAsync(false, savedNotice: notice) : Task.CompletedTask, "Rewrite");

    private void RefreshUnappliedRewrites()
    {
        if (disposed || UnappliedRewrites is null) return;
        var notices = ViewModel.UnappliedRewrites;
        announcedUnappliedRewrites.IntersectWith(notices.Select(notice => notice.Key));
        var visible = notices.Where(notice => notice.ClipId == ViewModel.Project.Edits.ActiveClipId)
            .Select(notice => (Notice: notice, Reason: ViewModel.BringBackRewriteReason(notice))).ToArray();
        var canDiscard = !ViewModel.IsReadOnly && !ViewModel.Busy && !ViewModel.IsLeaving;
        if (!visible.SequenceEqual(shownUnappliedRewrites) || canDiscard != canDiscardUnappliedRewrite)
        {
            shownUnappliedRewrites = visible;
            canDiscardUnappliedRewrite = canDiscard;
            UnappliedRewrites.Children.Clear();
            UnappliedRewrites.Visibility = visible.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
            foreach (var (notice, reason) in visible)
            {
                var row = new StackPanel { Spacing = 2 };
                row.Children.Add(new TextBlock { Text = notice.Text, TextWrapping = TextWrapping.Wrap });
                var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
                var bringBack = new HyperlinkButton { Content = "Bring back", IsEnabled = reason is null };
                bringBack.Click += (_, _) => OpenUnappliedRewrite(notice);
                var discard = new HyperlinkButton { Content = "Discard", IsEnabled = canDiscard };
                discard.Click += (_, _) => { if (ViewModel.DiscardRewrite(notice)) FocusTranscript(); };
                actions.Children.Add(bringBack);
                actions.Children.Add(new TextBlock { Text = "·", VerticalAlignment = VerticalAlignment.Center });
                actions.Children.Add(discard);
                row.Children.Add(actions);
                if (reason is not null) row.Children.Add(new TextBlock { Text = reason, TextWrapping = TextWrapping.Wrap });
                UnappliedRewrites.Children.Add(row);
            }
        }
        if (IsLoaded)
            foreach (var (notice, _) in visible)
                if (announcedUnappliedRewrites.Add(notice.Key)) Transcript.Announce(notice.Text);
    }

    private void InitializeRewriteTones()
    {
        Loaded += (_, _) => RefreshUnappliedRewrites();
        RefreshUnappliedRewrites();
        if (App.Services.SharedRoot is { } root)
        {
            try
            {
                var catalog = RewriteToneCatalog.Load(root);
                ViewModel.Tones = new RewriteToneServices(catalog, MainWindow.SavedRewriteTones,
                    tones => App.Services.SetAsync(RewriteToneCatalog.SettingsKey, MyRewriteTones.Encode(tones)));
            }
            catch (Exception exception) when (exception is IOException or VoxClip.Core.Domain.Shared.VoxClipException) { }
        }
        ViewModel.RewriteAsRequested += (_, request) => _ = RunAsync(() => RewriteAsAsync(request), "Rewrite");
    }

    /// <summary>Opens Rewrite on the request's words (the selection) or scope (a clip, or the full take) with the tone's instruction in
    /// the field, and sends it at once; a send that asks first asks inline in the panel.</summary>
    private async Task RewriteAsAsync(RewriteAsRequest request)
    {
        if (ViewModel.IsStoryClip) return;
        // Over the open Rewrite's paid takes the tone asks first, there; its Discard and Rewrite runs the tone again.
        if (AskBeforeReplacingRewrite(() => RewriteAsAsync(request))) return;
        if (request.Words is { } words)
        {
            ViewModel.Select(words.First);
            ViewModel.Select(words.Last, extend: true);
        }
        ShellAsk.Text = request.Instruction;
        await OpenRewriteAsync(false, request.Instruction);
        if (rewritePanel is { } panel && rewrite is { IsOpen: true } session && ReferenceEquals(panel.Session, session)) await panel.SendNowAsync();
    }

    /// <summary>"Tone: ✦ Viral YouTuber" while the scope can be rewritten.</summary>
    private void UpdateToneButton()
    {
        if (ViewModel.IsStoryClip)
        {
            ToneButton.Visibility = Visibility.Visible;
            ToneButton.IsEnabled = false;
            ToneButton.Content = "Rewrite as";
            AutomationProperties.SetName(ToneButton, "Rewrite as");
            AutomationProperties.SetHelpText(ToneButton, EditorViewModel.StoryRewriteReason);
            ToolTipService.SetToolTip(ToneButton, EditorViewModel.StoryRewriteReason);
            SaveToneHost.Visibility = Visibility.Collapsed;
            return;
        }
        ToneButton.IsEnabled = true;
        AutomationProperties.SetHelpText(ToneButton, "");
        ToolTipService.SetToolTip(ToneButton, null);
        var items = ViewModel.ShowsToneStrip ? ViewModel.RewriteStripItems : [];
        ToneButton.Visibility = items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (items.Count == 0) { SaveToneHost.Visibility = Visibility.Collapsed; return; }
        ToneButton.Content = "Tone: " + items[0].Title;
        AutomationProperties.SetName(ToneButton, "Rewrite as a tone, default " + items[0].Title.Replace("✦ ", "", StringComparison.Ordinal));
    }

    /// <summary>The tone row's menu: each chip (the one the field shows is checked), then "+ Save as my tone".</summary>
    private void FillToneMenu()
    {
        ToneMenu.Items.Clear();
        var match = ViewModel.RewriteStripMatch(ShellAsk.Text);
        foreach (var item in ViewModel.RewriteStripItems)
        {
            var entry = new ToggleMenuFlyoutItem { Text = item.Label, IsChecked = match?.Id == item.Id };
            ToolTipService.SetToolTip(entry, item.Detail);
            entry.Click += (_, _) =>
            {
                ShellAsk.Text = item.Instruction;
                ViewModel.RewriteScopeAs(item);
            };
            ToneMenu.Items.Add(entry);
        }
        ToneMenu.Items.Add(new MenuFlyoutSeparator());
        var save = new MenuFlyoutItem { Text = "+ Save as my tone", IsEnabled = ViewModel.CanSaveAsTone(ShellAsk.Text) };
        if (!save.IsEnabled) ToolTipService.SetToolTip(save, "Type how you want words rewritten in the Ask field first.");
        save.Click += (_, _) =>
        {
            SaveToneHost.Visibility = Visibility.Visible;
            SaveToneName.Text = "";
            SaveToneName.Focus(FocusState.Programmatic);
        };
        ToneMenu.Items.Add(save);
    }

    /// <summary>"+ Save as my tone": the field's text under the typed name; the new tone shows as a chip and in the card's Tone menu.</summary>
    private async Task SaveFieldAsToneAsync()
    {
        if (await ViewModel.SaveToneAsync(SaveToneName.Text, ShellAsk.Text) is null) return;
        SaveToneHost.Visibility = Visibility.Collapsed;
        UpdateToneButton();
        ShellAsk.Focus(FocusState.Programmatic);
    }

    private void SaveToneKey(KeyRoutedEventArgs args)
    {
        if (args.Key == VirtualKey.Enter) { args.Handled = true; _ = SaveFieldAsToneAsync(); }
        else if (args.Key == VirtualKey.Escape) { args.Handled = true; SaveToneHost.Visibility = Visibility.Collapsed; ShellAsk.Focus(FocusState.Programmatic); }
    }
}
