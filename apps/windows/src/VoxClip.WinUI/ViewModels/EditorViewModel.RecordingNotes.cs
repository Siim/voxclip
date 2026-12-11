using VoxClip.Core.Domain.Editing;
using VoxClip.Core.Domain.Shared;

namespace VoxClip.App.ViewModels;

internal sealed class RecordingNotesMode(MediaReference source, double seconds)
{
    internal MediaReference Source { get; } = source;
    internal double Seconds { get; private set; } = Math.Clamp(seconds, 0, source.DurationSeconds);

    internal void Seek(double time) => Seconds = Math.Clamp(time, 0, Source.DurationSeconds);
}

public sealed partial class EditorViewModel
{
    internal RecordingNotesMode? NotesMode { get; private set; }
    internal string? NotesEntryReason => IsReadOnly ? "This version is read-only." : IsLeaving ? "This project is closing." : null;

    internal IReadOnlyList<RecordingNote> CurrentRecordingNotes => NotesMode is { } mode
        ? (Project.Notes ?? []).Where(note => note.RecordingKey == mode.Source.ContentKey)
            .OrderBy(note => note.Seconds).ThenBy(note => note.CreatedAt).ThenBy(note => note.Id, StringComparer.Ordinal).ToArray()
        : [];

    internal bool OpenNotesMode(string? key = null)
    {
        if (NotesEntryReason is not null) return false;
        var local = RecordingClock?.LocalTime(SourceTime);
        if (key is null && recordingView is { Kind: RecordingViewKind.Recording, Key: { } selected } && RecordingReference(selected) is not null)
            key = selected;
        key ??= local?.Key ?? Project.Media.Source.ContentKey;
        if (RecordingReference(key) is not { } source) return false;
        NotesMode = new(source, local is { } position && position.Key == key ? position.LocalSeconds : local is null && key == Project.Media.Source.ContentKey ? SourceTime : 0);
        return true;
    }

    internal void CloseNotesMode() => NotesMode = null;

    internal RecordingNote? SaveRecordingNote(string text, bool spoken = false, double? seconds = null)
    {
        if (NotesMode is not { } mode || string.IsNullOrWhiteSpace(text)) return null;
        var note = new RecordingNote(Guid.NewGuid().ToString("D"), mode.Source.ContentKey, seconds ?? mode.Seconds, text.Trim(), spoken, now());
        return ReplaceProject(Project with { Notes = [.. (Project.Notes ?? []), note] }, "Add recording note", allowsUntranscribed: true) ? note : null;
    }

    internal bool UpdateRecordingNote(string id, string text)
    {
        text = text.Trim();
        if (text.Length == 0 || Project.Notes is not { } notes || !notes.Any(note => note.Id == id && note.Text != text)) return false;
        return ReplaceProject(Project with { Notes = notes.Select(note => note.Id == id ? note with { Text = text } : note).ToArray() },
            "Edit recording note", allowsUntranscribed: true);
    }

    internal bool RemoveRecordingNote(string id)
    {
        if (Project.Notes is not { } notes || !notes.Any(note => note.Id == id)) return false;
        return ReplaceProject(Project with { Notes = notes.Where(note => note.Id != id).ToArray() }, "Delete recording note", allowsUntranscribed: true);
    }

    internal AgentRequest? RecordingNoteRequest(string id)
    {
        if (Project.Notes?.FirstOrDefault(note => note.Id == id) is not { } note) return null;
        var text = $"At {RecordingNotes.Time(note.Seconds)} in {RecordingNotes.RecordingName(Project.Media, note.RecordingKey)}: {note.Text}";
        AgentAim? aim = null;
        if (ProjectClock.Build(Project).ClockTime(note.RecordingKey, note.Seconds) is { } sourceTime)
        {
            try { aim = new(AgentAimKind.Moment, Seconds: RenderCallerInputs.Timeline(Project).MapTime(sourceTime)); }
            catch (VoxClipException) { }
        }
        return new(text, [], aim);
    }

    internal Task EditRecordingNoteNowAsync(string id, Func<AgentRequest, Action, Task> sendNewRequest, Action close)
    {
        if (RecordingNoteRequest(id) is not { } request) return Task.CompletedTask;
        return sendNewRequest(request, () =>
        {
            if (RemoveRecordingNote(id)) close();
        });
    }

    internal static string? SpokenNoteReason(string engineMode) => engineMode == "elevenlabs" ? "Spoken notes need an on-device engine" : null;
}
