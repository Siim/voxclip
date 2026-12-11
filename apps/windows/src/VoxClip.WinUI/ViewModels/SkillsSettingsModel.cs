using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Services.Settings;

namespace VoxClip.App.ViewModels;

internal sealed record LearnedNoteRow(string Id, string Text, string Spoken);

internal sealed class SkillsSettingsModel
{
    internal sealed record Draft(Guid Id, string Markdown)
    {
        internal string Title => SkillLibrary.DraftName(Markdown) ?? "New skill";
    }

    private readonly List<Draft> drafts = [];
    private readonly Dictionary<string, string> edits = [];
    internal IReadOnlyList<Draft> Drafts => drafts;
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
    internal bool HasUnsaved => IsEditing && (Selected is null || Entry?.Markdown != Markdown);
    internal bool IsUnsaved(string name) => Selected == name ? HasUnsaved : edits.ContainsKey(name);
    internal Action? LibraryChanged { get; set; }

    internal void Load(SkillEditorStore store)
    {
        Store = store;
        Library = store.Library();
    }

    internal void OpenDraft(string text)
    {
        ParkDraft();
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
        ParkDraft();
        Selected = name;
        IsEditing = true;
        Markdown = edits.Remove(name, out var draft) ? draft : entry.Markdown;
        Versions = [];
        Error = entry.Reason;
        Perform(() => Versions = Store?.History(name) ?? []);
    }

    internal void CloseEditor()
    {
        ParkDraft();
        ClearEditor();
    }

    internal void ReopenDraft(Guid id)
    {
        if (drafts.Find(draft => draft.Id == id) is not { } draft) return;
        drafts.Remove(draft);
        OpenDraft(draft.Markdown);
    }

    internal void DiscardDraft(Guid id) => drafts.RemoveAll(draft => draft.Id == id);

    internal void DiscardEdit(string name)
    {
        edits.Remove(name);
        if (Selected == name) DiscardCurrentDraft();
    }

    internal void DiscardCurrentDraft()
    {
        var name = Selected;
        ClearEditor();
        if (name is not null) Open(name);
    }

    private void ParkDraft()
    {
        if (!HasUnsaved) return;
        if (Selected is { } name) edits[name] = Markdown;
        else drafts.Add(new(Guid.NewGuid(), Markdown));
    }

    private void ClearEditor()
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
            ClearEditor();
            Refresh(store);
            if (!Matches.Any(entry => entry.Name == name)) Search = "";
            Open(name);
        });
    }

    internal string? SetPreference(SkillLibrary.Entry entry, SkillLibrary.Preference preference)
    {
        if (Store is not { } store) return "The skill library is unavailable.";
        try { store.SetPreference(entry.Name, preference); Refresh(store); return null; }
        catch (SkillEditorStore.EditException error) { return error.Message; }
        catch (Exception) { return "VoxClip couldn't update the skill library."; }
    }

    internal void Restore(int version)
    {
        if (HasUnsaved || Store is not { } store || Selected is not { } name) return;
        Perform(() => { store.Restore(name, version); ClearEditor(); Refresh(store); Open(name); });
    }

    internal void Reset()
    {
        if (HasUnsaved || Store is not { } store || Selected is not { } name) return;
        Perform(() => { store.Reset(name); ClearEditor(); Refresh(store); Open(name); });
    }

    internal string RowState(SkillLibrary.Entry entry)
    {
        var version = entry.IsOverride ? "v1 · yours" : "shipped";
        if (entry.IsOverride) Perform(() => version = $"v{(Store?.History(entry.Name).FirstOrDefault()?.Number ?? 0) + 1} · yours");
        var availability = entry.Preference.Enabled ? version : $"{version} · off";
        return IsUnsaved(entry.Name) ? $"{availability} · Unsaved" : availability;
    }

    /// <summary>Frame 7: each approved learning's passage in the open recipe, as a note beside its line. Narrator reads <c>Spoken</c>.</summary>
    internal IReadOnlyList<LearnedNoteRow> LearnedNotes(IEnumerable<Learning> learnings, DateTime? now = null)
    {
        if (!IsEditing || Selected is not { } selected) return [];
        var today = now ?? DateTime.Now;
        return [.. AgentLearning.LearnedNotes(Markdown, selected, learnings).Select(note =>
        {
            var approved = note.ApprovedAt.LocalDateTime;
            return new LearnedNoteRow(note.Id, $"Line {note.Line}: {note.Passage}  {AgentLearning.LearnedLabel(approved, today)}",
                $"Line {note.Line}: {note.Passage} Learned, approved {AgentLearning.LearnedDay(approved, today)}.");
        })];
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
