using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

internal sealed class SkillsSettingsModel
{
    internal SkillEditorStore? Store { get; private set; }
    internal SkillLibrary Library { get; private set; } = new(new Dictionary<string, string>(), new Dictionary<string, string>());
    internal string? Selected { get; private set; }
    internal bool IsEditing { get; private set; }
    internal IReadOnlyList<SkillEditorStore.Version> Versions { get; private set; } = [];
    internal string? Error { get; private set; }
    internal string Markdown { get; set; } = "";
    internal string Search { get; set; } = "";
    internal IReadOnlyList<SkillLibrary.Entry> Matches => Library.Search(Search);
    internal SkillLibrary.Entry? Entry => Library.Entries.FirstOrDefault(entry => entry.Name == Selected);
    internal Action? LibraryChanged { get; set; }

    internal void Load(SkillEditorStore store)
    {
        Store = store;
        Library = store.Library();
    }

    internal void OpenDraft(string text)
    {
        Search = "";
        Selected = null;
        IsEditing = true;
        Markdown = text;
        Versions = [];
        Error = null;
    }

    internal void Open(string name)
    {
        if (Library.Entries.FirstOrDefault(entry => entry.Name == name) is not { } entry) return;
        Selected = name;
        IsEditing = true;
        Markdown = entry.Markdown;
        Versions = [];
        Error = entry.Reason;
        Perform(() => Versions = Store?.History(name) ?? []);
    }

    internal void CloseEditor()
    {
        Selected = null;
        IsEditing = false;
        Markdown = "";
        Versions = [];
        Error = null;
    }

    internal void Save()
    {
        if (Store is not { } store) return;
        Perform(() =>
        {
            var name = store.Save(Markdown, Selected, creating: Selected is null);
            Refresh(store);
            if (!Matches.Any(entry => entry.Name == name)) Search = "";
            Open(name);
        });
    }

    internal void SetPreference(SkillLibrary.Entry entry, SkillLibrary.Preference preference)
    {
        if (Store is not { } store) return;
        Perform(() => { store.SetPreference(entry.Name, preference); Refresh(store); });
    }

    internal void Restore(int version)
    {
        if (Store is not { } store || Selected is not { } name) return;
        Perform(() => { store.Restore(name, version); Refresh(store); Open(name); });
    }

    internal void Reset()
    {
        if (Store is not { } store || Selected is not { } name) return;
        Perform(() => { store.Reset(name); Refresh(store); Open(name); });
    }

    internal string RowState(SkillLibrary.Entry entry)
    {
        var version = entry.IsOverride ? "v1 · yours" : "shipped";
        if (entry.IsOverride) Perform(() => version = $"v{(Store?.History(entry.Name).FirstOrDefault()?.Number ?? 0) + 1} · yours");
        return entry.Preference.Enabled ? version : $"{version} · off";
    }

    internal static string DateLabel(DateTime? date)
    {
        if (date is null) return "";
        var days = (DateTime.Today - date.Value.ToLocalTime().Date).Days;
        return days <= 0 ? "today" : $"{days}d";
    }

    private void Refresh(SkillEditorStore store)
    {
        Library = store.Library();
        LibraryChanged?.Invoke();
    }

    private void Perform(Action action)
    {
        try { action(); }
        catch (SkillEditorStore.EditException error) { Error = error.Message; }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or System.Text.Json.JsonException)
        { Error = "VoxClip couldn't update the skill library."; }
    }
}
