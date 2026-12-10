using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using VoxClip.App.Controls;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Clips;
using VoxClip.Core.Services.Settings;
using Windows.Storage.Pickers;

namespace VoxClip.App;

public sealed partial class SettingsWindow
{
    private void StyleKits()
    {
        var library = MainWindow.OpenStyleKitLibrary();
        var search = new TextBox { PlaceholderText = "Search style kits" };
        var list = Ui.Stack(4);
        var details = Ui.Stack(8);
        var feedback = Ui.Text("");
        feedback.TextWrapping = TextWrapping.Wrap;
        StyleKit? selected = null;

        void Run(Action operation)
        {
            try { operation(); feedback.Text = ""; Refresh(); }
            catch (Exception error) { feedback.Text = error.Message; }
        }

        Button Action(string label, Action operation)
        {
            var button = new Button { Content = label };
            button.Click += (_, _) => Run(operation);
            return button;
        }

        void Refresh(string? typedName = null)
        {
            list.Children.Clear();
            foreach (var kit in library.List().Where(item => item.Name.Contains(search.Text, StringComparison.CurrentCultureIgnoreCase)))
            {
                var name = kit.Id == library.DefaultId ? $"{kit.Name} · Default" : kit.Name;
                list.Children.Add(Action($"{name} · {kit.Summary()}", () => selected = kit));
            }
            details.Children.Clear();
            if (selected is not { } current) return;
            details.Children.Add(Ui.Text($"@{current.MentionName()} · Version {current.Version}"));
            var nameField = new TextBox { Header = "Kit name", Text = typedName ?? current.Name };
            var music = new TextBox { Header = "Music taste", Text = current.MusicTaste ?? "" };
            details.Children.Add(nameField);
            details.Children.Add(music);
            details.Children.Add(Ui.Text($"Captions: {current.ClipStyle.Captions} · {string.Join(", ", current.ClipStyle.Shapes)} · {current.ClipStyle.MaxLengthSec} s"));
            details.Children.Add(Ui.Text($"Look: {current.Look ?? "Not set"} · Title: {current.TitleTemplateId ?? "Not set"} · Motion: {current.MotionTemplateId ?? "Not set"}"));
            details.Children.Add(Ui.Text($"Sounds: {string.Join(", ", current.SoundEffectIds ?? [])} · Intro: {current.Intro ?? "Not set"} · Outro: {current.Outro ?? "Not set"}"));
            var effects = StyleKitSettingsModel.SavedEffects(current);
            if (effects.Count > 0)
            {
                details.Children.Add(Ui.Text("Saved effects"));
                foreach (var (kind, description) in effects)
                    details.Children.Add(new TextBlock { Text = $"{kind} — {description}", TextWrapping = TextWrapping.Wrap });
            }
            var save = new Button { Content = "Save changes" };
            save.Click += (_, _) =>
            {
                try
                {
                    var result = StyleKitSettingsModel.Save(library, current, nameField.Text, music.Text);
                    selected = result.Kit;
                    feedback.Text = result.Notice ?? "";
                    Refresh(result.Name);
                }
                catch (Exception error) { feedback.Text = error.Message; }
            };
            details.Children.Add(save);
            details.Children.Add(Action("Duplicate", () =>
            {
                var copy = current with { Id = $"kit-{Guid.NewGuid():D}", Name = string.Concat(current.Name.EnumerateRunes().Take(75).Select(rune => rune.ToString())) + " copy", Version = 1 };
                library.Save(copy);
                selected = copy;
            }));
            var useDefault = Action("Set as default", () => library.SetDefault(current.Id));
            useDefault.IsEnabled = library.DefaultId != current.Id;
            details.Children.Add(useDefault);
            var delete = Action("Delete", () => { StyleKitSettingsModel.Delete(library, current.Id); selected = null; });
            delete.IsEnabled = library.List().Count > 1;
            ToolTipService.SetToolTip(delete, "Keep at least one style kit.");
            details.Children.Add(delete);
            var export = new Button { Content = "Export…" };
            export.Click += async (_, _) =>
            {
                try
                {
                    var picker = new FileSavePicker { SuggestedFileName = current.MentionName() };
                    picker.FileTypeChoices.Add("VoxClip style kit", [".voxclipkit"]);
                    WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
                    if (await picker.PickSaveFileAsync() is { } file && !preparing && !lifetime.IsCancellationRequested)
                        await Windows.Storage.FileIO.WriteBytesAsync(file, current.Data());
                }
                catch (Exception error) { feedback.Text = error.Message; }
            };
            details.Children.Add(export);
        }

        var newKit = Action("+ New kit", () =>
        {
            if (library.DefaultId is not { } id || library.Kit(id) is not { } initial) return;
            var kit = StyleKit.Create($"kit-{Guid.NewGuid():D}", "New kit", initial.ClipStyle);
            library.Save(kit);
            selected = kit;
            search.Text = "";
        });
        var import = new Button { Content = "Import…" };
        import.Click += async (_, _) =>
        {
            try
            {
                var picker = new FileOpenPicker();
                picker.FileTypeFilter.Add(".voxclipkit");
                WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
                if (await picker.PickSingleFileAsync() is not { } file || preparing || lifetime.IsCancellationRequested) return;
                var path = file.Path;
                var token = lifetime.Token;
                selected = await Task.Run(() => library.ImportFile(path, token), token);
                search.Text = "";
                feedback.Text = "";
                Refresh();
            }
            catch (Exception error) { feedback.Text = StyleKitSettingsModel.ImportErrorMessage(error); }
        };
        search.TextChanged += (_, _) => Refresh();
        foreach (var control in new FrameworkElement[] { search, newKit, import, feedback, list, details }) Body.Children.Add(control);
        Refresh();
    }
}
