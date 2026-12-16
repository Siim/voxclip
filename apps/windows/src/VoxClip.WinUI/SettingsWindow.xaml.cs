using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Services.Settings;
using System.Net.Http;
using System.Runtime.InteropServices;
using CommunityToolkit.WinUI.Controls;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using VoxClip.App.Controls;
using VoxClip.App.Services;
using VoxClip.App.ViewModels;
using VoxClip.Core.Services.LLM;
using VoxClip.Core.Services.Models;
using VoxClip.Core.Services.Music;
using VoxClip.Core.Services.Project;
using VoxClip.Core.Services.VoiceLab;

namespace VoxClip.App;

public sealed partial class SettingsWindow : Window
{
    private static readonly SkillsSettingsModel skills = new() { LibraryChanged = App.NotifySkillLibraryChanged };
    private SkillsSettingsPane? skillsPane;
    private LearningsSettingsPane? learningsPane;
    private readonly CancellationTokenSource lifetime = new();
    private readonly InfoBar notice = Ui.Notice();
    private Func<Task>? refreshFalCleanup;
    private readonly List<SettingsTextCommit> textCommits = [];
    private CancellationTokenSource? download;
    private int pageGeneration;
    /// <summary>Redraws the open Local Models rows from the installed list; null while another section shows.</summary>
    private Func<Task>? followModels;
    private int modelRefreshes;
    private readonly SettingsRestartState restartPreparation;
    private bool preparing => restartPreparation.IsPreparing;
    private int keyWrites;
    private int sensitiveActions;
    private VoiceLabSettingsPane? voiceLabPane;
    private CreateVoicePage? createVoicePage;
    private bool closingAfterConsent;
    private NavigationViewItem? currentSection;
    private bool navigating;
#if DEBUG
    internal bool DebugNavigationEnabled => Navigation.IsEnabled;
    internal bool DebugSetLanguageText(string value)
    {
        Navigation.SelectedItem = Navigation.MenuItems[1];
        var field = Body.Children.OfType<TextBox>().FirstOrDefault(item => item.Header?.ToString() == "Language for new imports");
        if (field is null) return false;
        if (!field.Focus(FocusState.Programmatic)) return false;
        field.Text = value;
        return true;
    }
#endif
    public SettingsWindow()
    {
        restartPreparation = new(enabled => { Navigation.IsEnabled = enabled; SettingsContent.IsEnabled = enabled; });
        InitializeComponent(); Title = "VoxClip Settings"; SystemBackdrop = new MicaBackdrop();
        ExtendsContentIntoTitleBar = true; SetTitleBar(SettingsTitleBar);
        var scale = GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;
        AppWindow.Resize(new Windows.Graphics.SizeInt32((int)(760 * scale), (int)(600 * scale)));
        if (AppWindow.Presenter is Microsoft.UI.Windowing.OverlappedPresenter presenter) { presenter.PreferredMinimumWidth = (int)(560 * scale); presenter.PreferredMinimumHeight = (int)(480 * scale); }
        AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "VoxClip.ico"));
        App.Services.ApplyTheme(Root); App.Services.SettingsChanged += SettingsChanged;
        UpdateVoiceLabVisibility();
        Navigation.SelectedItem = Navigation.MenuItems[0];
        AppWindow.Closing += async (_, args) =>
        {
            if (App.Restart.IsPreparing) { args.Cancel = true; return; }
            if (closingAfterConsent || createVoicePage is null) return;
            args.Cancel = true;
            await Ui.RunAsync(notice, async () =>
            {
                if (!await LeaveCreateVoiceAsync(App.Windows.Count == 0 ? VoiceCreationLeaveTrigger.AppExit : VoiceCreationLeaveTrigger.Closing)) return;
                closingAfterConsent = true; Close();
            }, "Stop creating your voice");
        };
        Root.KeyDown += (_, args) =>
        {
            if (args.Key != Windows.System.VirtualKey.Escape || createVoicePage is null || createVoicePage.DialogOpen) return;
            args.Handled = true; ReturnFromCreateVoice(VoiceCreationLeaveTrigger.Escape);
        };
        // Downloads and removals in the Transcribe dialog or the welcome tour show up on an open Local Models page.
        App.Services.ModelsChanged += ModelsChanged;
        App.Services.FalCleanup.Changed += FalCleanupChanged;
        App.Learnings.Changed += LearningsChanged;
        App.Learnings.Reload();
        Closed += (_, _) => { lifetime.Cancel(); download?.Cancel(); App.Services.SettingsChanged -= SettingsChanged; App.Services.ModelsChanged -= ModelsChanged; App.Services.FalCleanup.Changed -= FalCleanupChanged; App.Learnings.Changed -= LearningsChanged; };
    }
    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr window);
    private void ModelsChanged(object? sender, EventArgs args)
    {
        if (followModels is { } follow && !lifetime.IsCancellationRequested) _ = Ui.RunAsync(notice, follow, "Local models");
    }
    internal void ShowSection(string tag)
    {
        if (Navigation.MenuItems.OfType<NavigationViewItem>().FirstOrDefault(item => (string)item.Tag == tag && item.Visibility == Visibility.Visible) is { } item) Navigation.SelectedItem = item;
    }
    private async void SettingsChanged(object? sender, EventArgs args)
    {
        App.Services.ApplyTheme(Root);
        if (createVoicePage is { } page) await Ui.RunAsync(notice, page.GateChangedAsync, "Voice Lab");
        UpdateVoiceLabVisibility();
        voiceLabPane?.Refresh();
    }
    private void UpdateVoiceLabVisibility()
    {
        VoiceLabItem.Visibility = VoiceLabSettingsState.PaneVisible
            ? Visibility.Visible : Visibility.Collapsed;
        if (VoiceLabItem.Visibility == Visibility.Collapsed && ReferenceEquals(Navigation.SelectedItem, VoiceLabItem)) ShowSection("General");
    }
    private async void PaneChanged(NavigationView sender, NavigationViewSelectionChangedEventArgs args)
    {
        if (args.SelectedItem is not NavigationViewItem item || Body is null) return;
        if (navigating || preparing) return;
        navigating = true;
        Navigation.IsEnabled = false;
        try
        {
        if (!await LeaveCreateVoiceAsync(VoiceCreationLeaveTrigger.Navigation)) { Navigation.SelectedItem = currentSection; return; }
        foreach (var commit in textCommits)
            if (!await commit.CommitAsync()) { Navigation.SelectedItem = currentSection; return; }
        currentSection = item;
        pageGeneration++;
        textCommits.Clear();
        learningsPane?.Close();
        Body.Children.Clear(); notice.IsOpen = false;
        voiceLabPane = null; followModels = null;
        skillsPane = null;
        learningsPane = null;
        if ((string)item.Tag != "Voice Lab") Body.Children.Add(Ui.Text((string)item.Tag, "TitleTextBlockStyle"));
        Body.Children.Add(notice);
        await Ui.RunAsync(notice, async () =>
        {
            switch ((string)item.Tag)
            {
                case "General": General(); break;
                case "Clips": Clips(); break;
                case "Style kits": StyleKits(); break;
                case "Transcription": await TranscriptionAsync(); break;
                case "Providers & Keys": await ProvidersAsync(); break;
                case "Local Models": await ModelsAsync(); break;
                case "Export": Export(); break;
                case "Accounts": Body.Children.Add(Ui.Text("VoxConvo sharing is coming later. No account is needed to cut, caption or export.")); break;
                case "Voice Lab": voiceLabPane = new(this, lifetime.Token); Body.Children.Add(voiceLabPane); break;
                case "Skills":
                    if (App.Services.SharedRoot is { } shared) skills.Load(new(shared, VoxClip.Core.Services.Project.DataLocations.Resolve().Root));
                    skillsPane = new(skills);
                    Body.Children.Add(skillsPane);
                    break;
                case "Learnings":
                    learningsPane = new(App.Learnings, lifetime.Token);
                    Body.Children.Add(learningsPane);
                    learningsPane.Refresh();
                    break;
                case "About": await AboutAsync(); break;
            }
        }, "Settings");
        }
        finally { navigating = false; Navigation.IsEnabled = !preparing; }
    }
    /// <summary>Settings → Learnings at one rule (Review on the chat line).</summary>
    internal void ShowLearning(string id)
    {
        App.Learnings.Focus(id);
        if (learningsPane is { } pane) pane.Refresh();
        else ShowSection("Learnings");
    }

    /// <summary>The count badge for new offers, and the open Learnings pane.</summary>
    private void LearningsChanged()
    {
        var count = App.Learnings.OfferedCount;
        LearningsItem.InfoBadge = count > 0 ? new InfoBadge { Value = count } : null;
        AutomationProperties.SetName(LearningsItem, App.Learnings.TabName);
        learningsPane?.Refresh();
    }

    internal static void ShowSkillDraft(SkillEditorStore store, string markdown, bool paid)
    {
        skills.Load(store);
        skills.OpenDraft(markdown, paid);
        App.OpenSettings();
        if (App.Settings?.skillsPane is { } pane) pane.Refresh();
        else App.Settings?.ShowSection("Skills");
    }

    internal void ShowCreateVoice() => ShowCreateVoice(null);
    /// <summary>Opens Create Your Voice. <paramref name="from"/> is the window that asked, whose editor project the sheet offers as
    /// training audio (voice-lab.md §6.5.2); without it, the first window with an editor project.</summary>
    internal void ShowCreateVoice(MainWindow? from) => RunSensitive(async () =>
    {
        if (preparing || navigating || createVoicePage is not null || !App.Services.VoiceLabEnabled) return;
        navigating = true; Navigation.IsEnabled = false;
        try
        {
            foreach (var commit in textCommits) if (!await commit.CommitAsync()) return;
            var session = await App.Services.CreateVoiceEnrollmentAsync(lifetime.Token);
            textCommits.Clear(); voiceLabPane = null; Body.Children.Clear(); Body.Children.Add(notice);
            createVoicePage = new(this, session, from); Body.Children.Add(createVoicePage);
        }
        finally { navigating = false; Navigation.IsEnabled = !preparing; }
    }, "Create Your Voice");
    private async Task<bool> LeaveCreateVoiceAsync(VoiceCreationLeaveTrigger trigger)
    {
        if (createVoicePage is not { } page) return true;
        if (!await page.TryLeaveAsync(trigger)) return false;
        await page.DisposeAsync();
        createVoicePage = null;
        return true;
    }
    internal void ReturnFromCreateVoice(VoiceCreationLeaveTrigger trigger) => RunSensitive(async () =>
    {
        if (preparing || navigating || createVoicePage is null) return;
        navigating = true; Navigation.IsEnabled = false;
        try
        {
            if (!await LeaveCreateVoiceAsync(trigger)) return;
            Body.Children.Clear(); Body.Children.Add(notice);
            voiceLabPane = new(this, lifetime.Token); Body.Children.Add(voiceLabPane);
        }
        finally { navigating = false; Navigation.IsEnabled = !preparing; }
    }, "Stop creating your voice");
    private void Save(string key, object value)
    {
        if (preparing) return;
        _ = Ui.RunAsync(notice, () => App.Services.SetAsync(key, value, lifetime.Token), "Save settings");
    }
    internal void CompleteCreateVoice(string recordId, string text) => RunSensitive(async () =>
    {
        if (preparing || navigating || createVoicePage is null) return;
        navigating = true; Navigation.IsEnabled = false;
        try
        {
            await createVoicePage.DisposeAsync(); createVoicePage = null;
            App.Services.VoiceLab.ClearUnsaved(recordId);
            await App.Services.VoiceLab.CreationReturnedAsync(text);
            Body.Children.Clear(); Body.Children.Add(notice);
            voiceLabPane = new(this, lifetime.Token, recordId); Body.Children.Add(voiceLabPane);
        }
        finally { navigating = false; Navigation.IsEnabled = !preparing; }
    }, "Create voice");
    internal void RunSensitive(Func<Task> action, string feature)
    {
        if (preparing) return;
        sensitiveActions++;
        _ = CompleteAsync();
        async Task CompleteAsync()
        {
            try { await Ui.RunAsync(notice, action, feature); }
            finally { sensitiveActions--; }
        }
    }
    internal async Task SaveKeyAsync(string account, string secret, CancellationToken ct)
    {
        keyWrites++;
        try { await App.Services.Keys.SaveAsync(account, secret, ct); }
        finally { keyWrites--; }
    }
    private void FalCleanupChanged() => Root.DispatcherQueue.TryEnqueue(() => _ = refreshFalCleanup?.Invoke());
    private static async Task<bool> SaveTextAsync(string key, object value)
    {
        await App.Services.SetAsync(key, value);
        return true;
    }
    internal void TrackTextField(TextBox field, Func<Task<bool>> save)
    {
        var commit = new SettingsTextCommit(() => field.Text, save,
            exception => Ui.Show(notice, UiError.Message(exception, "Save settings"), InfoBarSeverity.Warning));
        field.LostFocus += async (_, _) => { if (!preparing) await commit.CommitAsync(); };
        textCommits.Add(commit);
    }
    internal async Task<RestartPreparation> PrepareForRestartAsync()
    {
        if (createVoicePage is { } page && await page.PrepareForRestartAsync()) return RestartPreparation.Busy;
        if (download is not null || keyWrites != 0 || sensitiveActions != 0 || navigating) return RestartPreparation.Busy;
        if (preparing) return RestartPreparation.TransitionActive;
        return await restartPreparation.PrepareAsync(textCommits) ? RestartPreparation.Ready : RestartPreparation.SaveFailed;
    }
    internal void ResumeAfterRestart()
    {
        restartPreparation.Resume();
    }
    private void AddSetting(FrameworkElement content) => Body.Children.Add(content);
    /// <summary>Settings › Clips (design §6.6): who makes the clips of every new video, how many and the spend that approves paid
    /// voice. The same choices as the editor's card A and the clip style card's mode rows.</summary>
    private void Clips()
    {
        var settings = App.Services.Settings.GetClipsAutopilot();
        Body.Children.Add(Ui.Text("Who makes the clips", "BodyStrongTextBlockStyle"));
        var modes = new[] { ClipsMode.Claude, ClipsMode.Pick };
        var mode = Ui.Radios("Every new video", ["✦ Claude does it all", "I'll pick"], Array.IndexOf(modes, settings.Mode));
        mode.SelectionChanged += (_, _) => { if (mode.SelectedIndex >= 0) Save(ClipsMode.Key, modes[mode.SelectedIndex]); };
        AddSetting(mode);
        if (settings.Mode is null) Body.Children.Add(Ui.Text("Not chosen yet", "HelperText"));
        var count = Ui.Choice("Clips per video", ClipsMode.Counts.Select(value => $"Top {value}"), ClipsMode.Counts.ToList().IndexOf(settings.Count));
        count.SelectionChanged += (_, _) => { if (count.SelectedIndex >= 0) Save(ClipsMode.CountKey, ClipsMode.Counts[count.SelectedIndex]); };
        AddSetting(count);
        var cap = Ui.Choice("Spend per video", ClipsMode.CapsUsd.Select(value => value == 0 ? "$0 · no paid voice" : $"Up to ${value}"), ClipsMode.CapsUsd.ToList().IndexOf(settings.CapUsd));
        cap.SelectionChanged += (_, _) => { if (cap.SelectedIndex >= 0) Save(ClipsMode.CapKey, ClipsMode.CapsUsd[cap.SelectedIndex]); };
        AddSetting(cap);
        try
        {
            var library = SkillLibrary.Load(SharedResources.ResolveRoot(), DataLocations.Resolve().Root);
            AddClipSkillChoice("Claude mode skill", new(ClipSkillPicker.Use.ClaudeMode, library, settings, Save));
            AddClipSkillChoice("Make it postable skill", new(ClipSkillPicker.Use.MakeItPostable, library, settings, Save));
        }
        catch (VoxClipException exception) { Body.Children.Add(Ui.Text(exception.Message, "HelperText")); }
        Body.Children.Add(Ui.Text("✦ Claude does it all: after a new video is transcribed and its clips found, Claude (Opus, extra high) makes the top clips " +
            "postable by itself: cuts, rewording in your voice, captions and shape. The spend cap is your approval for ElevenLabs voice; Claude never spends " +
            "past it and asks inline for more. I'll pick: Claude suggests clips and you press ✦ Make it postable on the ones you want.", "HelperText"));
        YourTones();
    }

    private void AddClipSkillChoice(string label, ClipSkillPicker model)
    {
        var picker = Ui.Radios(label, model.Options, model.SelectedIndex);
        picker.IsEnabled = model.Options.Count > 1;
        var fallback = Ui.Text(model.Notice ?? "", "HelperText");
        fallback.Visibility = fallback.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        picker.SelectionChanged += (_, _) =>
        {
            if (picker.SelectedIndex < 0) return;
            model.SelectedIndex = picker.SelectedIndex;
            fallback.Text = model.Notice ?? "";
            fallback.Visibility = fallback.Text.Length == 0 ? Visibility.Collapsed : Visibility.Visible;
        };
        AddSetting(picker);
        AddSetting(fallback);
    }

    /// <summary>Settings › Clips › Your tones: the saved tones (rewrite.myTones), renamed inline or deleted. A rename keeps the id, so a
    /// clip style that chose the tone keeps it; a deleted tone plans as Auto from then on.</summary>
    private void YourTones()
    {
        Body.Children.Add(Ui.Text("Your tones", "BodyStrongTextBlockStyle"));
        var saved = MainWindow.SavedRewriteTones();
        if (saved.Count == 0)
            Body.Children.Add(Ui.Text("No saved tones yet. Type how you want words rewritten in Rewrite's field, then choose “+ Save as my tone”.", "HelperText"));
        foreach (var tone in saved)
        {
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            var name = new TextBox { Text = tone.Title, MaxLength = 32, MinWidth = 180 };
            AutomationProperties.SetName(name, "Tone name");
            AutomationProperties.SetAutomationId(name, "Settings.Clips.Name." + tone.Id);
            var rename = Ui.Button("Rename", () =>
            {
                try { SaveTones(MyRewriteTones.Renaming(tone.Id, name.Text, MainWindow.SavedRewriteTones())); }
                catch (VoxClip.Core.Domain.VoiceLab.VoiceLabException) { Ui.Show(notice, "Use a name of 1 to 32 characters."); }
            });
            AutomationProperties.SetName(rename, "Rename " + tone.Title);
            var delete = Ui.Button("Delete", () => _ = DeleteToneAsync(tone.Id));
            AutomationProperties.SetName(delete, "Delete " + tone.Title);
            row.Children.Add(name); row.Children.Add(rename); row.Children.Add(delete);
            Body.Children.Add(row);
        }
        Body.Children.Add(Ui.Text("They show after the built-in tones in every Rewrite as menu and in the clip style card's Tone menu.", "HelperText"));
    }

    private void SaveTones(IReadOnlyList<RewriteTone> tones) => Save(RewriteToneCatalog.SettingsKey, MyRewriteTones.Encode(tones));

    /// <summary>Deletes a saved tone, then lists the rest once the setting is written.</summary>
    private async Task DeleteToneAsync(string id)
    {
        await Ui.RunAsync(notice, () => App.Services.SetAsync(RewriteToneCatalog.SettingsKey, MyRewriteTones.Encode(MyRewriteTones.Deleting(id, MainWindow.SavedRewriteTones())), lifetime.Token), "Save settings");
        ShowSection("Clips");
    }

    private void General()
    {
        var appearance = Ui.Choice("Appearance", ["System", "Light", "Dark"], Array.IndexOf(new[] { "system", "light", "dark" }, App.Services.Get("general.appearance", "system")));
        appearance.SelectionChanged += (_, _) => Save("general.appearance", new[] { "system", "light", "dark" }[appearance.SelectedIndex]); AddSetting(appearance);
        var reopen = new ToggleSwitch { Header = "Open the last project at launch", IsOn = App.Services.Get("general.openLastProject", false) };
        reopen.Toggled += (_, _) => Save("general.openLastProject", reopen.IsOn); AddSetting(reopen);
        var textSize = new Slider { Header = "Transcript text size", Minimum = 13, Maximum = 28, StepFrequency = 1, Value = App.Services.Get("general.transcriptTextSize", TranscriptView.DefaultFontSize) };
        textSize.ValueChanged += (_, _) => Save("general.transcriptTextSize", textSize.Value); AddSetting(textSize);
        var confidence = new ToggleSwitch { Header = "Mark low-confidence words", IsOn = App.Services.Get("general.showLowConfidence", false) };
        confidence.Toggled += (_, _) => Save("general.showLowConfidence", confidence.IsOn); AddSetting(confidence);
        AddMusicFolderSetting();
        // Caption cards (design §5.4.2).
        var placeholders = new ToggleSwitch { Header = "Show transcript words on placeholders", IsOn = App.Services.ShowPlaceholderWords };
        placeholders.Toggled += (_, _) => Save("general.showPlaceholderWords", placeholders.IsOn); AddSetting(placeholders);
        const string placeholderHelp = "When off, placeholders show the project title instead of its first words.";
        AutomationProperties.SetHelpText(placeholders, placeholderHelp);
        Body.Children.Add(Ui.Text(placeholderHelp, "HelperText"));
        var breath = Ui.Choice("Breath kept in tightened pauses", ["Tight · 0.05 s", "Natural · 0.15 s", "Relaxed · 0.30 s"], Array.IndexOf(new[] { "tight", "natural", "relaxed" }, App.Services.Get("editing.pauseBreath", "natural")));
        breath.SelectionChanged += (_, _) => Save("editing.pauseBreath", new[] { "tight", "natural", "relaxed" }[breath.SelectedIndex]); AddSetting(breath);
        Body.Children.Add(Ui.Text("New-project defaults only. Existing projects keep their choices.", "HelperText"));
        var updates = new ToggleSwitch { Header = "Check for updates automatically", IsOn = App.Services.Get("update.autoCheck", true) };
        updates.Toggled += (_, _) => Save("update.autoCheck", updates.IsOn); AddSetting(updates);
        // Cache size limit, Clear cache and Clear everything (design Settings → General, architecture §8.2). A lower limit is
        // enforced at once in the background; the Clear actions wait for a pass that is running and never touch an entry in use.
        var cacheSizes = CacheUpkeep.LimitChoices;
        var cache = Ui.Choice(CacheUpkeep.LimitLabel, cacheSizes.Select(size => size + " GB"), Array.IndexOf(cacheSizes, App.Services.Get(CacheUpkeep.LimitKey, 5)));
        cache.SelectionChanged += (_, _) => Save(CacheUpkeep.LimitKey, cacheSizes[cache.SelectedIndex]); AddSetting(cache);
        var clear = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        clear.Children.Add(Ui.Button(CacheUpkeep.ClearCacheLabel, () => ClearCache(false)));
        clear.Children.Add(Ui.Button(CacheUpkeep.ClearEverythingLabel, () => ClearCache(true)));
        AddSetting(clear);
        Body.Children.Add(Ui.Text(CacheUpkeep.ClearHelp, "HelperText"));
        Body.Children.Add(Ui.Text("Local first. No telemetry. No account wall. Your source media is never changed.", "HelperText"));
        Body.Children.Add(Ui.Button("Show data folder", () => ShareHelpers.Reveal(App.Services.Data.Logs)));
    }

    private void AddMusicFolderSetting()
    {
        var row = Ui.Stack(4);
        var path = new TextBlock { TextWrapping = TextWrapping.Wrap };
        var choose = new Button { Content = "Choose Music Folder…" };
        var reset = new Button { Content = "Use Default Folder" };
        void Refresh()
        {
            var chosen = App.Services.Settings.GetString(MusicLibraryFolder.SettingsKey);
            path.Text = MusicLibraryFolder.Resolve(chosen) ?? "No Music folder selected.";
            reset.IsEnabled = chosen is not null;
        }
        choose.Click += (_, _) => RunSensitive(async () =>
        {
            var picker = new Windows.Storage.Pickers.FolderPicker();
            picker.FileTypeFilter.Add("*");
            WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
            if (await picker.PickSingleFolderAsync() is not { } folder || preparing || lifetime.IsCancellationRequested) return;
            await App.Services.SetAsync(MusicLibraryFolder.SettingsKey, folder.Path, lifetime.Token);
            Refresh();
        }, "Choose Music Folder");
        reset.Click += (_, _) => RunSensitive(async () =>
        {
            await App.Services.SetAsync<string?>(MusicLibraryFolder.SettingsKey, null, lifetime.Token);
            Refresh();
        }, "Save settings");
        Refresh();
        row.Children.Add(new TextBlock { Text = "Music folder" });
        row.Children.Add(path);
        row.Children.Add(choose);
        row.Children.Add(reset);
        AddSetting(row);
    }
    /// <summary>Clear cache, or Clear everything, then say what happened. A failed pass is only logged: a missing entry is
    /// recomputed. An update restart waits for it.</summary>
    private void ClearCache(bool everything) => RunSensitive(async () =>
    {
        var upkeep = App.Services.CacheUpkeep;
        var message = everything ? await upkeep.ClearEverythingAsync() : await upkeep.ClearCacheAsync();
        Ui.Show(notice, message, InfoBarSeverity.Success);
    }, everything ? CacheUpkeep.ClearEverythingLabel : CacheUpkeep.ClearCacheLabel);
    private async Task TranscriptionAsync()
    {
        var generation = pageGeneration;
        var modes = new[] { "local", "elevenlabs", "ask" };
        var current = App.Services.Get("transcription.engineMode", "local");
        var engine = Ui.Choice("Engine for new imports", ["On this PC", "ElevenLabs Scribe", "Ask each time"], Math.Max(0, Array.IndexOf(modes, current)));
        engine.SelectionChanged += (_, _) => Save("transcription.engineMode", modes[engine.SelectedIndex]); AddSetting(engine);
        var language = new TextBox { Header = "Language for new imports", Text = App.Services.Get("transcription.language", "auto"), PlaceholderText = "auto or language code, such as en" };
        TrackTextField(language, async () =>
        {
            var code = language.Text.Trim().ToLowerInvariant();
            if (code == "auto" || code.Length is >= 2 and <= 3 && code.All(char.IsAsciiLetterLower)) return await SaveTextAsync("transcription.language", code);
            Ui.Show(notice, "Enter auto or a two or three letter language code.", InfoBarSeverity.Warning); return false;
        });
        AddSetting(language);
        var regions = new[] { "default", "us", "eu", "in", "sg" };
        var region = Ui.Choice("ElevenLabs region", ["Default", "US", "EU", "India", "Singapore"], Math.Max(0, Array.IndexOf(regions, App.Services.Get("transcription.elevenlabs.region", "default"))));
        region.SelectionChanged += (_, _) => Save("transcription.elevenlabs.region", regions[region.SelectedIndex]); AddSetting(region);
        Body.Children.Add(Ui.Text("Residency regions are for ElevenLabs Enterprise workspaces with data residency, which have their own keys. Most accounts use Default.", "HelperText"));
        await ProviderRowAsync("ElevenLabs", "Sends the audio track to ElevenLabs, which keeps it under its terms. You confirm the first upload before audio is sent. " + VoiceLabCopy.SharedKeyFootnote, "elevenlabs-api-key", null);
        if (generation != pageGeneration) return;
        Body.Children.Add(Ui.Button("Manage local models…", () => Navigation.SelectedItem = Navigation.MenuItems.OfType<NavigationViewItem>().First(item => (string)item.Tag == SettingsSections.LocalModels)));
        Body.Children.Add(Ui.Text("Models download only after you confirm. Local transcription runs entirely on this PC.", "HelperText"));
    }
    private async Task ProvidersAsync()
    {
        var generation = pageGeneration;
        string[] levels = ["less", "balanced", "more"];
        var review = Ui.Choice("Check with me", ["Less", "Balanced", "More"]);
        var reviewIndex = Array.IndexOf(levels, App.Services.Get("llm.reviewLevel", "balanced"));
        review.SelectedIndex = reviewIndex < 0 ? 1 : reviewIndex;
        review.SelectionChanged += (_, _) => { if (review.SelectedIndex >= 0) Save("llm.reviewLevel", levels[review.SelectedIndex]); };
        Body.Children.Add(review);
        Body.Children.Add(Ui.Text("Keys are encrypted for your Windows account using DPAPI. Saved keys are never shown and never stored in settings or logs.", "HelperText"));
        var entries = await ProviderCatalog.ReadAsync(lifetime.Token);
        if (generation != pageGeneration) return;
        var selected = Ui.Choice("Default connector for AI clips", ["None · manual clips still work", .. entries.Select(entry => entry.Label)]);
        selected.SelectedIndex = Math.Max(0, entries.ToList().FindIndex(entry => entry.WireId == App.Services.Get("llm.connector", "")) + 1);
        selected.SelectionChanged += (_, _) => Save("llm.connector", selected.SelectedIndex == 0 ? "" : entries[selected.SelectedIndex - 1].WireId); Body.Children.Add(selected);
        await ProviderRowAsync("ElevenLabs", "Sends the audio track to ElevenLabs. No video is sent. " + VoiceLabCopy.SharedKeyFootnote, "elevenlabs-api-key", null);
        if (generation != pageGeneration) return;
        await ProviderRowAsync("fal.ai", "Sends the edited picture and voice for lip sync with your approval.", FalLipsyncProvider.KeyAccount, null);
        foreach (var entry in entries)
        {
            if (generation != pageGeneration) return;
            await ProviderRowAsync(entry.Label, entry.DataFlow, entry.Account, entry);
        }
    }
    private async Task ProviderRowAsync(string label, string dataFlow, string? account, ProviderEntry? entry)
    {
        var generation = pageGeneration;
        var panel = Ui.Stack(12); panel.Children.Add(Ui.Text(dataFlow, "HelperText"));
        var hasKey = false;
        var keyUnreadable = false;
        if (account is not null)
        {
            try { hasKey = await App.Services.Keys.GetKeyAsync(account, lifetime.Token) is not null; }
            catch (Exception exception) when (exception is not OperationCanceledException) { keyUnreadable = true; hasKey = true; }
        }
        if (generation != pageGeneration) return;
        var status = Ui.Text(keyUnreadable ? "This saved key can't be read. Forget it, then save a new key. Your media and edits are still here." : hasKey ? "Key saved securely." : account is null ? "Check detects availability; Test sends only a connection test." : "No key saved.", "HelperText");
        panel.Children.Add(status);
        var cleanup = account == FalLipsyncProvider.KeyAccount ? Ui.Text(FalCleanupNotice.Message, "HelperText") : null;
        if (cleanup is not null)
        {
            cleanup.Visibility = Visibility.Collapsed;
            panel.Children.Add(cleanup);
            refreshFalCleanup = RefreshCleanupAsync;
            await RefreshCleanupAsync();
            if (generation != pageGeneration) return;
        }
        async Task RefreshCleanupAsync()
        {
            if (cleanup is null || generation != pageGeneration || lifetime.IsCancellationRequested) return;
            bool show;
            try { show = App.Services.FalCleanup.AppliesTo(await App.Services.Keys.GetKeyAsync(FalLipsyncProvider.KeyAccount, lifetime.Token)); }
            catch (OperationCanceledException) { return; }
            catch (Exception error) when (error is not OutOfMemoryException) { show = false; }
            if (generation != pageGeneration) return;
            cleanup.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
        }
        var model = new TextBox { Header = "Model ID", Text = App.Services.Get("llm.model." + entry?.WireId, entry?.DefaultModel ?? "") };
        if (entry is not null && AiEffortLabel.SettingsNote(entry.Metadata) is { } effortNote) panel.Children.Add(Ui.Text(effortNote, "HelperText"));
        if (entry is not null) { panel.Children.Add(model); TrackTextField(model, async () => { if (model.Text.Trim().Length == 0) { Ui.Show(notice, "Enter a model ID.", InfoBarSeverity.Warning); return false; } return await SaveTextAsync("llm.model." + entry.WireId, model.Text.Trim()); }); }
        if (entry?.Cli == true)
        {
            var path = new TextBox { Header = "CLI path (optional override)", Text = App.Services.Get("llm.cliPath." + entry.WireId, ""), PlaceholderText = "Find the installed CLI automatically" };
            TrackTextField(path, () => SaveTextAsync("llm.cliPath." + entry.WireId, path.Text.Trim())); panel.Children.Add(path);
            panel.Children.Add(Ui.Text("VoxClip does not read CLI sign-in files. Install, update and sign in in your terminal.", "HelperText"));
        }
        if (entry?.Group == "local")
        {
            var endpoint = new TextBox { Header = "Local server URL", Text = App.Services.Get("llm.baseUrl." + entry.WireId, entry.WireId == "ollama" ? "http://localhost:11434" : "http://localhost:1234") };
            TrackTextField(endpoint, async () => { if (Uri.TryCreate(endpoint.Text, UriKind.Absolute, out var address) && address.IsLoopback && address.Scheme is "http" or "https") return await SaveTextAsync("llm.baseUrl." + entry.WireId, endpoint.Text); Ui.Show(notice, "Use a loopback HTTP or HTTPS address.", InfoBarSeverity.Warning); return false; }); panel.Children.Add(endpoint);
        }
        if (account is not null)
        {
            var key = new PasswordBox { Header = "New API key", PasswordRevealMode = PasswordRevealMode.Hidden, PlaceholderText = hasKey ? "Saved for your Windows account; paste to replace" : "Paste an API key" };
            panel.Children.Add(key);
            Button? forget = null;
            var save = Ui.Button("Save key", () => _ = Ui.RunAsync(notice, async () =>
            {
                if (preparing) return;
                var secret = key.Password; key.Password = "";
                if (string.IsNullOrWhiteSpace(secret)) return;
                keyWrites++;
                try
                {
                    await App.Services.Keys.SaveAsync(account, secret, lifetime.Token); status.Text = "Key saved securely."; key.PlaceholderText = "Saved for your Windows account; paste to replace";
                    await RefreshCleanupAsync();
                    if (forget is not null) forget.Visibility = Visibility.Visible;
                }
                finally { keyWrites--; }
            }, "Save key"));
            save.IsEnabled = false; key.PasswordChanged += (_, _) => save.IsEnabled = !string.IsNullOrWhiteSpace(key.Password); panel.Children.Add(save);
            forget = Ui.Button("Forget key", () => _ = Ui.RunAsync(notice, async () =>
            {
                if (preparing) return;
                keyWrites++;
                try { key.Password = ""; await App.Services.Keys.SaveAsync(account, "", lifetime.Token); status.Text = "Key forgotten."; key.PlaceholderText = "Paste an API key"; if (forget is not null) forget.Visibility = Visibility.Collapsed; await RefreshCleanupAsync(); }
                finally { keyWrites--; }
            }, "Forget key"));
            forget.Visibility = hasKey ? Visibility.Visible : Visibility.Collapsed; panel.Children.Add(forget);
        }
        if (entry is not null)
        {
            _ = RefreshStatusAsync();
            async Task RefreshStatusAsync()
            {
                try
                {
                    var detected = await ProviderCatalog.ProbeAsync(entry, App.Services.Connector(entry.Id), lifetime.Token);
                    if (generation == pageGeneration && !lifetime.IsCancellationRequested) status.Text = ProviderCatalog.Status(detected);
                }
                catch (OperationCanceledException) { }
                catch (Exception error) when (error is not OutOfMemoryException)
                {
                    if (generation == pageGeneration) status.Text = UiError.Message(error, "Connector status");
                }
            }
            panel.Children.Add(Ui.Button("Check status", () => _ = Ui.RunAsync(notice, async () => status.Text = ProviderCatalog.Status(await ProviderCatalog.ProbeAsync(entry, App.Services.Connector(entry.Id), lifetime.Token)), "Connector status")));
            panel.Children.Add(Ui.Button("Test", () => RunSensitive(async () =>
            {
                var selectedConnector = App.Services.Connector(entry.Id);
                var connectorStatus = await ProviderCatalog.ProbeAsync(entry, selectedConnector, lifetime.Token);
                status.Text = ProviderCatalog.Status(connectorStatus);
                if (connectorStatus is not ConnectorStatus.Ready) return;
                try
                {
                    var result = await ProviderCatalog.TestAsync(entry, model.Text.Trim(),
                        token => ProviderCatalog.ConsentAsync(entry, Root.XamlRoot, ConnectorConsentAction.Test, 0, selectedConnector, connectorStatus, token), lifetime.Token);
                    if (result is null) return;
                    status.Text = ConnectorTestPresentation.Text(result);
                    status.Foreground = Ui.ThemeBrush(status, result.Passed ? "VcStatusSuccessBrush" : "VcStatusWarningBrush");
                }
                catch (OperationCanceledException) { }
                catch (Exception error) when (error is not OutOfMemoryException)
                {
                    status.Text = ConnectorTestPresentation.Failure(error);
                    status.Foreground = Ui.ThemeBrush(status, "VcStatusWarningBrush");
                }
            }, "Connection test")));
        }
        else panel.Children.Add(Ui.Button("Test", () => _ = Ui.RunAsync(notice, async () =>
        {
            using var transcriber = VoxClip.Core.Services.Speech.ElevenLabsTranscriber.FromSettings(App.Services.Keys, App.Services.Settings, App.Services.Log);
            var result = await transcriber.TestKeyAsync(lifetime.Token);
            status.Text = result.Message;
        }, "Connection test")));
        var group = new SettingsExpander { Header = label, HorizontalAlignment = HorizontalAlignment.Stretch };
        group.Items.Add(new SettingsCard { Content = panel, HorizontalContentAlignment = HorizontalAlignment.Stretch }); Body.Children.Add(group);
    }
    private async Task ModelsAsync()
    {
        Body.Children.Add(Ui.Text("Models stay on this computer. Downloads start only when you choose Download and confirm the licence.", "HelperText"));
        var catalogue = await App.Services.Models.GetModelsAsync(lifetime.Token);
        var installed = await App.Services.Downloads.ListInstalledAsync(lifetime.Token);
        if (catalogue.Count == 0) Body.Children.Add(Ui.Text("No models are available in this build."));
        var rows = new List<Action<IReadOnlyList<InstalledModel>>>();
        foreach (var model in catalogue.Where(entry => entry.Listed))
        {
            var panel = Ui.Stack(12); var row = new LocalModelRowState(installed.Any(entry => entry.Id == model.Id && entry.Verified));
            panel.Children.Add(Ui.Text($"{model.Engine} · {model.TotalBytes / 1_000_000d:0} MB · {model.License}", "HelperText"));
            var status = Ui.Text(row.Status, "HelperText"); panel.Children.Add(status);
            var bar = new ProgressBar { Visibility = Visibility.Collapsed }; panel.Children.Add(bar);
            AutomationProperties.SetName(bar, row.ProgressName(model.Id));
            Button? action = null;
            action = Ui.Button(row.Action, () => RunSensitive(async () =>
            {
                if (preparing) return;
                if (download is not null) { Ui.Show(notice, "A model download is already running."); return; }
                var available = row.Installed;
                if (available && !await Ui.ConfirmAsync(Root.XamlRoot, "Remove model?", $"Remove {model.Id}? Your projects and source videos stay here.", "Remove")) return;
                if (preparing) return;
                download = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token); bar.Visibility = available ? Visibility.Visible : Visibility.Collapsed;
                try
                {
                    if (available) await App.Services.Downloads.RemoveAsync(model.Id, download.Token);
                    else await App.Services.Installer(ConfirmDownloadAsync).InstallAsync(model.Id, new Progress<ModelDownloadProgress>(value => { bar.Visibility = Visibility.Visible; bar.IsIndeterminate = value.TotalBytes is null; bar.Value = value.TotalBytes > 0 ? value.BytesReceived * 100d / value.TotalBytes.Value : 0; Ui.Show(notice, ModelDownloadCopy.Progress(model, value)); }), download.Token);
                    // The row follows the change in place; reopening Local Models is not needed (design §Settings, model row).
                    Ui.Show(notice, row.Finish(removed: available));
                    Redraw();
                    App.Services.NotifyModelsChanged();
                }
                catch (OperationCanceledException) when (!lifetime.IsCancellationRequested) { notice.IsOpen = false; throw; }
                finally { download.Dispose(); download = null; bar.Visibility = Visibility.Collapsed; }
            }, "Local models"));
            void Redraw()
            {
                status.Text = row.Status; action!.Content = row.Action;
                AutomationProperties.SetName(action, row.Action); AutomationProperties.SetName(bar, row.ProgressName(model.Id));
            }
            rows.Add(list => { if (row.Follow(list, model.Id)) Redraw(); });
            panel.Children.Add(action);
            panel.Children.Add(Ui.Button("Cancel download", () => download?.Cancel()));
            var group = new SettingsExpander { Header = model.Id, HorizontalAlignment = HorizontalAlignment.Stretch };
            group.Items.Add(new SettingsCard { Content = panel, HorizontalContentAlignment = HorizontalAlignment.Stretch }); Body.Children.Add(group);
        }
        var page = pageGeneration;
        followModels = async () =>
        {
            var refresh = ++modelRefreshes;
            var now = await App.Services.Downloads.ListInstalledAsync(lifetime.Token);
            // Only the newest list is drawn, and only on the page it was read for.
            if (page != pageGeneration || refresh != modelRefreshes || lifetime.IsCancellationRequested) return;
            foreach (var follow in rows) follow(now);
        };
    }
    private Task<bool> ConfirmDownloadAsync(TranscriptionModel model, IReadOnlyList<TranscriptionModel> dependencies, CancellationToken ct) =>
        Ui.OnUiThreadAsync(DispatcherQueue, async () => !preparing && await Ui.ConfirmDownloadAsync(Root.XamlRoot, model, dependencies, ct) && !preparing);
    private void Export()
    {
        var aspects = new[] { "source", "16:9", "9:16", "1:1" };
        // "Original" is the editor's and the Export dialog's word for the source's own frame; the stored value stays "source".
        var aspect = Ui.Choice("Default aspect", ["Original", "16:9", "9:16", "1:1"], Array.IndexOf(aspects, App.Services.Get("export.defaultAspect", "source")));
        aspect.SelectionChanged += (_, _) => Save("export.defaultAspect", aspects[aspect.SelectedIndex]); Body.Children.Add(aspect);
        var quality = Ui.Choice("Quality", ["Standard", "High"], App.Services.Get("export.quality", "standard") == "high" ? 1 : 0);
        quality.SelectionChanged += (_, _) => Save("export.quality", quality.SelectedIndex == 1 ? "high" : "standard"); Body.Children.Add(quality);
        var srt = new ToggleSwitch { Header = "Save an SRT sidecar", IsOn = App.Services.Get("export.srt", false) };
        srt.Toggled += (_, _) => Save("export.srt", srt.IsOn); Body.Children.Add(srt);
        var folder = new TextBox { Header = "Default destination folder", Text = App.Services.Get("export.folder", Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyVideos), "VoxClip")) };
        TrackTextField(folder, async () => { if (Path.IsPathFullyQualified(folder.Text)) return await SaveTextAsync("export.folder", folder.Text); Ui.Show(notice, "Choose an absolute folder path.", InfoBarSeverity.Warning); return false; }); Body.Children.Add(folder);
        var pattern = new TextBox { Header = "File name pattern", Text = App.Services.Get("export.fileNamePattern", "{project}-{clip}-{aspect}"), MaxLength = 200 };
        TrackTextField(pattern, async () => { if (string.IsNullOrWhiteSpace(pattern.Text)) { Ui.Show(notice, "Enter a file name pattern.", InfoBarSeverity.Warning); return false; } return await SaveTextAsync("export.fileNamePattern", pattern.Text); }); Body.Children.Add(pattern);
        var openFolder = new ToggleSwitch { Header = "Open destination folder after export", IsOn = App.Services.Get("export.openFolderAfter", false) };
        openFolder.Toggled += (_, _) => Save("export.openFolderAfter", openFolder.IsOn); Body.Children.Add(openFolder);
        Body.Children.Add(Ui.Text("VoxClip uses H.264 hardware encoding when available and the Windows software encoder when needed. GPL encoders are never used.", "HelperText"));
    }
    private async Task AboutAsync()
    {
        Body.Children.Add(Ui.Text("VoxClip " + AppServices.Version, "SubtitleTextBlockStyle"));
        Body.Children.Add(Ui.Text("A fast way to cut, because we already know where every word sits.\nOpen source · MIT · No telemetry."));
        Body.Children.Add(Ui.Button("Check for updates", () => RunSensitive(async () => { if (App.Windows.FirstOrDefault() is { } window) { await window.CheckUpdatesAsync(true);  } }, "Updates")));
        Body.Children.Add(Ui.Text("What leaves this device: local transcription and editing stay here. ElevenLabs receives audio only after consent. AI connectors receive transcript text only, never video or audio. Automatic update checks contact GitHub and download available updates in the background; restarting to apply an update is your choice. Model downloads contact their publishers only when you choose Download. Posting happens only when you choose to share.", "HelperText"));
        Body.Children.Add(Ui.Text(VoiceLabPrivacy.Heading, "SubtitleTextBlockStyle"));
        foreach (var row in VoiceLabPrivacy.Rows)
        {
            var content = Ui.Stack(4);
            content.Children.Add(Ui.Text(row.Data));
            content.Children.Add(Ui.Text(row.LeavesDevice, "HelperText"));
            content.Children.Add(Ui.Text(row.Storage, "HelperText"));
            Body.Children.Add(content);
        }
        Body.Children.Add(Ui.Button("Welcome tour", () => RunSensitive(async () => { if (App.Windows.FirstOrDefault() is { } window) await window.ShowOnboardingAsync(); }, "Welcome tour")));
        Body.Children.Add(Ui.Button("Reveal logs", () => ShareHelpers.Reveal(Path.Combine(App.Services.Data.Logs, "voxclip.log"))));
        Body.Children.Add(Ui.Button("Copy diagnostics", () => _ = Ui.RunAsync(notice, async () => { var lines = await App.Services.Log.ReadRecentAsync(200, lifetime.Token); ShareHelpers.Copy($"VoxClip {AppServices.Version}\n{System.Runtime.InteropServices.RuntimeInformation.OSArchitecture}\n" + string.Join('\n', lines)); Ui.Show(notice, "Redacted diagnostics copied. No transcript text or keys are included."); }, "Diagnostics")));
        Body.Children.Add(Ui.Text("Licences", "SubtitleTextBlockStyle"));
        Body.Children.Add(Ui.Text("This software uses libraries from the FFmpeg project under the LGPL. The FFmpeg DLLs are dynamically linked. You may replace those DLLs with compatible versions and reverse engineer them to debug changes.", "HelperText"));
        Body.Children.Add(new HyperlinkButton { Content = "FFmpeg corresponding source for VoxClip " + AppServices.Version,
            NavigateUri = new Uri("https://github.com/Siim/voxclip/releases/download/v" + AppServices.Version + "/VoxClip-win-ffmpeg-source.tar.xz") });
        Body.Children.Add(Ui.Text("FFmpeg.AutoGen 9.0.1.1 is MIT-licensed. Its notice is included with the other third-party licences below.", "HelperText"));
        var path = Path.Combine(AppContext.BaseDirectory, "THIRD_PARTY_NOTICES.md");
        Body.Children.Add(new TextBox { Text = await File.ReadAllTextAsync(path, lifetime.Token), IsReadOnly = true, AcceptsReturn = true, TextWrapping = TextWrapping.Wrap, MaxHeight = 420, FontFamily = new FontFamily("Cascadia Mono"), FontSize = 12 });
    }
}
