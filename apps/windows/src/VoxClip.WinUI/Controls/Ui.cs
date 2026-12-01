using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using VoxClip.App.ViewModels;
using VoxClip.Core.Services.Models;

namespace VoxClip.App.Controls;

internal static class Ui
{
    internal static void HoldRecordingPlayback(Control button, EditorViewModel model)
    {
        void Refresh()
        {
            var reason = model.RecordingTransportHold;
            button.IsEnabled = reason is null;
            AutomationProperties.SetHelpText(button, reason ?? "");
            ToolTipService.SetToolTip(button, reason);
        }
        void Changed(object? sender, System.ComponentModel.PropertyChangedEventArgs args)
        {
            if (args.PropertyName == nameof(EditorViewModel.RecordingTransportHold)) Refresh();
        }
        button.Loaded += (_, _) => { model.PropertyChanged += Changed; Refresh(); };
        button.Unloaded += (_, _) => model.PropertyChanged -= Changed;
        Refresh();
    }

    private static AccessibilitySnapshot snapshot = AccessibilitySnapshot.Default;
    internal static bool HighContrast => snapshot.Effects.HighContrast;
    internal static string HighContrastScheme => snapshot.Scheme;
    /// <summary>Windows "Animation effects": off means Reduce Motion (design §5.4.9).</summary>
    internal static bool AnimationsEnabled => snapshot.Effects.Animations;
    /// <summary>Windows "Transparency effects": off selects the opaque media chips (design §5.4.9).</summary>
    internal static bool TransparencyEnabled => snapshot.Effects.AdvancedEffects;
    internal static AccessibilityEffects EffectPolicy => snapshot.Effects;
    /// <summary>Window-owned system settings changed. Raised on the UI thread.</summary>
    internal static event EventHandler? EffectsChanged;

    internal static void SetEffects(AccessibilitySnapshot value)
    {
        if (snapshot == value) return;
        snapshot = value;
#if DEBUG
        TraceEffects("settings");
#endif
        EffectsChanged?.Invoke(null, EventArgs.Empty);
    }
#if DEBUG
    internal static void TraceEffects(string phase, FrameworkElement? owner = null)
    {
        string? Color(string key) => owner is not null && ThemeBrush(owner, key) is SolidColorBrush brush
            ? $"{brush.Color.R},{brush.Color.G},{brush.Color.B}" : null;
        var directory = Core.Services.Project.DataLocations.Resolve().Logs;
        Directory.CreateDirectory(directory);
        var entry = System.Text.Json.JsonSerializer.Serialize(new
        {
            At = DateTimeOffset.UtcNow, Phase = phase, HighContrast, Scheme = HighContrastScheme,
            ProcessId = Environment.ProcessId, Selected = Color("VcSelectionTranscriptBrush"),
            Playing = Color("VcWordPlayingBackgroundBrush"), PlayingText = Color("VcWordPlayingForegroundBrush")
        });
        File.AppendAllText(Path.Combine(directory, "accessibility-effects.jsonl"), entry + "\n");
    }
#endif
    internal static void Announce(FrameworkElement owner, string text, string activity,
        AutomationNotificationProcessing processing = AutomationNotificationProcessing.MostRecent)
    {
        if (text.Length == 0) return;
        FrameworkElementAutomationPeer.CreatePeerForElement(owner)?.RaiseNotificationEvent(AutomationNotificationKind.ActionCompleted,
            processing, text, activity);
    }
    internal static void ApplyFlyoutEffects(Flyout flyout, FrameworkElement owner)
    {
        flyout.AreOpenCloseAnimationsEnabled = EffectPolicy.Animations;
        if (!EffectPolicy.OpaqueTransientSurfaces) { flyout.FlyoutPresenterStyle = null; return; }
        var style = new Style(typeof(FlyoutPresenter));
        style.Setters.Add(new Setter(Control.BackgroundProperty, ThemeBrush(owner, "VcBgElevatedBrush")));
        style.Setters.Add(new Setter(Control.BorderBrushProperty, ThemeBrush(owner, "VcLineStrongBrush")));
        style.Setters.Add(new Setter(Control.BorderThicknessProperty, new Thickness(1)));
        flyout.FlyoutPresenterStyle = style;
    }
    internal static Brush ThemeBrush(FrameworkElement owner, string key)
    {
        var themeKey = HighContrast ? "HighContrast" : owner.ActualTheme == ElementTheme.Light ? "Light" : "Default";
        foreach (var dictionary in Application.Current.Resources.MergedDictionaries.Reverse())
            if (dictionary.ThemeDictionaries.TryGetValue(themeKey, out var resource) && resource is ResourceDictionary theme && theme.TryGetValue(key, out var value) && value is Brush brush) return brush;
        return (Brush)Application.Current.Resources[key];
    }
    internal static TextBlock Text(string text, string? style = null) => new()
    {
        Text = text, TextWrapping = TextWrapping.Wrap,
        Style = style is null ? null : (Style)Application.Current.Resources[style]
    };
    internal static StackPanel Stack(double spacing = 12) => new() { Spacing = spacing, HorizontalAlignment = HorizontalAlignment.Stretch };
    internal static Button Button(string label, Action action, bool accent = false)
    {
        var button = new Button { Content = label, HorizontalAlignment = HorizontalAlignment.Left };
        if (accent) button.Style = (Style)Application.Current.Resources["AccentButtonStyle"];
        AutomationProperties.SetName(button, label);
        button.Click += (_, _) =>
        {
            try { action(); }
            catch (Exception exception) { App.Windows.FirstOrDefault()?.ShowError(exception, label); }
        };
        return button;
    }
    internal static ComboBox Choice(string label, IEnumerable<string> items, int selected = 0)
    {
        var choice = new ComboBox { Header = label, HorizontalAlignment = HorizontalAlignment.Stretch };
        foreach (var item in items) choice.Items.Add(item);
        choice.SelectedIndex = choice.Items.Count == 0 ? -1 : Math.Clamp(selected, 0, choice.Items.Count - 1);
        AutomationProperties.SetName(choice, label);
        return choice;
    }
    internal static RadioButtons Radios(string label, IEnumerable<string> items, int selected = 0)
    {
        var choices = new RadioButtons { Header = label, MaxColumns = 4 };
        foreach (var item in items) choices.Items.Add(item);
        choices.SelectedIndex = selected;
        AutomationProperties.SetName(choices, label);
        return choices;
    }
    internal static InfoBar Notice() => new() { IsOpen = false, IsClosable = true, Severity = InfoBarSeverity.Informational };
    internal static async Task RunAsync(InfoBar notice, Func<Task> action, string feature)
    {
        try { await action(); }
        catch (OperationCanceledException) { }
        catch (Exception exception)
        {
            var message = UiError.Message(exception, feature);
            if (message.Length == 0) return;
            notice.Message = message; notice.Severity = InfoBarSeverity.Error; notice.IsOpen = true;
        }
    }
    internal static void Show(InfoBar notice, string message, InfoBarSeverity severity = InfoBarSeverity.Informational)
    {
        notice.Message = message; notice.Severity = severity; notice.IsOpen = true;
    }
    internal static async Task<bool> ConfirmAsync(XamlRoot root, string title, string text, string action, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        var dialog = new ContentDialog { XamlRoot = root, Title = title, Content = Text(text), PrimaryButtonText = action, CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Close };
        var showing = dialog.ShowAsync();
        try { return await showing.AsTask().WaitAsync(ct) == ContentDialogResult.Primary; }
        finally
        {
            if (ct.IsCancellationRequested) dialog.Hide();
        }
    }
    internal static async Task<bool> ConfirmDownloadAsync(XamlRoot root, TranscriptionModel model, IReadOnlyList<TranscriptionModel> dependencies, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        var source = ModelDownloadCopy.SourcePage(model);
        var dialog = new ContentDialog { XamlRoot = root, Title = ModelDownloadCopy.Title(model), Content = Text(ModelDownloadCopy.Body(model, dependencies)),
            PrimaryButtonText = "Download", SecondaryButtonText = source is null ? "" : "Open source page", CloseButtonText = "Cancel", DefaultButton = ContentDialogButton.Primary };
        dialog.SecondaryButtonClick += (sender, args) =>
        {
            args.Cancel = true;
            if (source is not null) _ = Windows.System.Launcher.LaunchUriAsync(source);
        };
        var showing = dialog.ShowAsync();
        try { return await showing.AsTask().WaitAsync(ct) == ContentDialogResult.Primary; }
        finally
        {
            if (ct.IsCancellationRequested) dialog.Hide();
        }
    }
    internal static Task<T> OnUiThreadAsync<T>(DispatcherQueue queue, Func<Task<T>> action)
    {
        if (queue.HasThreadAccess) return action();
        var result = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        if (!queue.TryEnqueue(async () =>
        {
            try { result.TrySetResult(await action()); }
            catch (OperationCanceledException exception) { result.TrySetCanceled(exception.CancellationToken); }
            catch (Exception exception) { result.TrySetException(exception); }
        })) result.TrySetCanceled();
        return result.Task;
    }
}
