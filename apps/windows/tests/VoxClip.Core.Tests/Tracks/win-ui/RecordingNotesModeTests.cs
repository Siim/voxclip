#if WIN_UI_TESTS
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Shared;
using VoxClip.Tests.Support;
using Xunit;

namespace VoxClip.Core.Tests.Tracks.WinUi;

public sealed class RecordingNotesModeTests
{
    private static string NotesPage() => File.ReadAllText(Path.Combine(FixtureLoader.SharedRoot,
        "../apps/windows/src/VoxClip.WinUI/Pages/EditorPage.RecordingNotes.cs"));

    [Fact]
    public void NotesCommandUsesTheSelectedTranscriptRecording()
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/recordings/two-recordings.voxclip"));
        var editor = new EditorViewModel(project);
        var companion = project.Media.AdditionalSources![0].ContentKey;
        var playhead = editor.SourceTime;
        Assert.True(editor.ChooseRecordingShortcut(2));
        Assert.Equal(playhead, editor.SourceTime);
        Assert.True(editor.OpenNotesMode());
        Assert.Equal(companion, editor.NotesMode!.Source.ContentKey);
        Assert.Equal(companion, editor.SaveRecordingNote("Keep the lantern.")?.RecordingKey);
    }

    [Fact]
    public void NoteChangesUndoSeparatelyFromAnOwningRun()
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/recordings/two-recordings.voxclip"));
        var editor = new EditorViewModel(project);
        var cut = project.Transcript!.Words.First().Id;
        editor.BeginUndoGroup("Make it postable");
        Assert.True(editor.ReplaceProject(project with { Edits = project.Edits with { CutWordIds = [cut] } }, "Cut words"));
        Assert.True(editor.OpenNotesMode(project.Media.Source.ContentKey));
        var note = Assert.IsType<RecordingNote>(editor.SaveRecordingNote("Keep the lantern."));
        Assert.True(editor.UpdateRecordingNote(note.Id, "Use the lantern payoff."));
        Assert.True(editor.RemoveRecordingNote(note.Id));
        editor.EndUndoGroup();
        editor.Undo();
        Assert.Equal("Use the lantern payoff.", Assert.Single(editor.CurrentRecordingNotes).Text);
        editor.Undo();
        Assert.Equal("Keep the lantern.", Assert.Single(editor.CurrentRecordingNotes).Text);
        editor.Undo();
        Assert.Empty(editor.CurrentRecordingNotes);
        Assert.Contains(cut, editor.Project.Edits.CutWordIds);
    }

    [Fact]
    public void RefreshingNotesDismissesTheNoticeWhenItsNoteWasUndone()
    {
        var source = NotesPage();
        var refresh = source.Split("private void RefreshRecordingNoteRows()", 2)[1].Split("foreach", 2)[0];
        Assert.Contains("savedNoteId is { } id && !notes.Any(note => note.Id == id)) DismissSavedNote()", refresh);
    }

    [Fact]
    public void NotesHeaderGivesOnlyTheFileNameFlexibleWidth()
    {
        var source = NotesPage();
        Assert.Contains("index == 1 ? new GridLength(1, GridUnitType.Star) : GridLength.Auto", source);
        Assert.Contains("Text = name, TextTrimming = TextTrimming.CharacterEllipsis", source);
        Assert.Contains("Ui.Button(\"‹ Back to your edit\", CloseRecordingNotes), Ui.Text(\"Esc\"", source);
    }

    [Fact]
    public void NotesControlsExposeTheRecordingStateAndSeekTargets()
    {
        var source = NotesPage();
        Assert.Contains("SetName(button, \"Stop recording the note\")", source);
        Assert.Contains("SetName(marker, $\"Seek to", source);
        Assert.Contains("IsTabStop = true", source);
        Assert.Contains("marker.Click += (_, _) => SeekRecordingNote(note.Seconds)", source);
    }

    [Fact]
    public void NotesMicOffersInlineSettingsWhenAccessIsDenied()
    {
        var source = NotesPage();
        Assert.Contains("StreamingCaptureMode.Audio", source);
        Assert.Contains("MicrophoneError.Permission", source);
        Assert.Contains("NavigateUri = new(VoiceLabCopy.MicrophoneSettingsUri)", source);
    }

    [Fact]
    public void NotesModeKeepsAndEditsSourceLocalNotes()
    {
        var project = ProjectSerialization.Deserialize(FixtureLoader.ReadText("fixtures/recordings/two-recordings.voxclip"));
        var editor = new EditorViewModel(project);
        var recording = project.Media.AdditionalSources![0];
        Assert.True(editor.OpenNotesMode(recording.ContentKey));
        editor.Select(0);
        var cuts = editor.Project.Edits.CutWordIds.ToArray();
        editor.CutSelection();
        Assert.Equal(cuts, editor.Project.Edits.CutWordIds.ToArray());
        Assert.Equal("Spoken notes need an on-device engine", EditorViewModel.SpokenNoteReason("elevenlabs"));
        editor.NotesMode!.Seek(0.75);
        var note = Assert.IsType<RecordingNote>(editor.SaveRecordingNote("The lantern payoff."));
        Assert.Equal((recording.ContentKey, 0.75), (note.RecordingKey, note.Seconds));
        Assert.True(editor.UpdateRecordingNote(note.Id, "Use the lantern payoff."));
        Assert.Equal("Use the lantern payoff.", Assert.Single(editor.CurrentRecordingNotes).Text);
        Assert.True(editor.RemoveRecordingNote(note.Id));
        Assert.Empty(editor.CurrentRecordingNotes);
        editor.Undo();
        Assert.Equal(note.Id, Assert.Single(editor.CurrentRecordingNotes).Id);
        Assert.Contains("Use the lantern payoff.", editor.MakeStoryRequest(project.Transcript!).NotesBlock());
        Assert.Equal("At 0:00 in DJI_0010.MOV: Use the lantern payoff.", editor.RecordingNoteRequest(note.Id));
        Assert.NotNull(editor.NotesMode);
        Assert.Equal(note.Id, Assert.Single(editor.Project.Notes!).Id);
        Assert.True(editor.OpenNotesMode(recording.ContentKey));
        editor.CloseNotesMode();
        Assert.Null(editor.NotesMode);
    }
}
#endif
