using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using VoxClip.App.Controls;
using VoxClip.App.ViewModels;
using VoxClip.Core.Domain.Shared;
using VoxClip.Core.Domain.VoiceLab;
using VoxClip.Media.Audio;
using Windows.Media.Core;
using Windows.Media.Capture;
using Windows.Media.Playback;
using Windows.Devices.Enumeration;
using Windows.System;
using Windows.UI;

namespace VoxClip.App.Pages;

public sealed partial class EditorPage
{
    private static readonly SolidColorBrush NotePurple = new(Color.FromArgb(255, 167, 112, 245));
    private static readonly SolidColorBrush NoteTint = new(Color.FromArgb(35, 167, 112, 245));
    private Grid? noteStage;
    private StackPanel? noteRows;
    private TextBlock? noteTag, noteCount, noteProblem;
    private HyperlinkButton? noteMicrophoneSettings;
    private Canvas? noteMarks;
    private Button? noteMic, notePlay;
    private StackPanel? noteNotice;
    private Slider? noteScrubber;
    private Microsoft.UI.Dispatching.DispatcherQueueTimer? noteTimer;
    private MediaPlayer? notePlayer;
    private VoiceMicrophoneRecorder? noteRecorder;
    private CancellationTokenSource? noteLifetime;
    private readonly Dictionary<string, StackPanel> noteRowById = new(StringComparer.Ordinal);
    private bool notePreviousChat, notePreviousViewer, syncingNoteClock, noteCapturing, noteDecoding;
    private (WorkspaceCanvasTab Tab, bool Viewer, bool Timeline) notePreviousCanvas;
    private double noteMicTime;
    private string? savedNoteId;
    private DateTimeOffset savedNoteUntil;

    private void NotesClicked(object sender, RoutedEventArgs args) => OpenRecordingNotes();

    internal void OpenRecordingNotes(string? key = null)
    {
        if (disposed || demo || noteStage is not null && key is null) return;
        CloseRecordingNotes();
        if (!ViewModel.OpenNotesMode(key) || ViewModel.NotesMode is not { } mode || PreviewStage.Child is not Grid stage) return;
        noteLifetime = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        var source = mode.Source;
        var name = RecordingNotes.RecordingName(ViewModel.Project.Media, source.ContentKey);
        var path = ViewModel.ResolvedRecordingPath(source) ?? (source.ContentKey == ViewModel.Project.Media.Source.ContentKey ? MediaPath : null) ?? source.AbsolutePath;
        notePreviousChat = ChatOn;
        notePreviousViewer = Viewer.IsChecked == true;
        notePreviousCanvas = (canvasTab, canvasViewerVisible, canvasTimelineVisible);
        ShowChatColumn(true);
        SetViewerVisible(true);
        UpdateCanvasPresentation();
        _ = RunAsync(() => SourceTransportAsync(token => preview?.PauseAsync(token) ?? Task.CompletedTask), "Notes");

        var pane = new Grid { Padding = new Thickness(12), RowSpacing = 10 };
        foreach (var height in new[] { GridLength.Auto, GridLength.Auto, new GridLength(1, GridUnitType.Star), GridLength.Auto })
            pane.RowDefinitions.Add(new RowDefinition { Height = height });
        var header = new Grid { ColumnSpacing = 6 };
        FrameworkElement[] headerItems = [NotesTag("✎ Notes mode"),
            new TextBlock { Text = name, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center },
            noteCount = new TextBlock { VerticalAlignment = VerticalAlignment.Center },
            Ui.Button("‹ Back to your edit", CloseRecordingNotes), Ui.Text("Esc", "HelperText")];
        for (var index = 0; index < headerItems.Length; index++)
        {
            header.ColumnDefinitions.Add(new ColumnDefinition { Width = index == 1 ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
            Grid.SetColumn(headerItems[index], index);
            header.Children.Add(headerItems[index]);
        }
        pane.Children.Add(header);
        var notice = new StackPanel { Padding = new Thickness(10), Background = NoteTint, CornerRadius = new CornerRadius(8) };
        notice.Children.Add(Ui.Text("You're in Notes mode"));
        notice.Children.Add(new TextBlock { Text = "Claude reads these notes whenever you ask for an edit or run Claude mode.", TextWrapping = TextWrapping.Wrap });
        pane.Children.Add(notice); Grid.SetRow(notice, 1);
        var list = new ScrollViewer { Content = noteRows = new StackPanel { Spacing = 4 } };
        pane.Children.Add(list); Grid.SetRow(list, 2);
        var footer = new StackPanel { Spacing = 6 };
        footer.Children.Add(noteProblem = new TextBlock { TextWrapping = TextWrapping.Wrap });
        footer.Children.Add(noteMicrophoneSettings = new HyperlinkButton
        {
            Content = PhraseMicrophoneCopy.OpenSettings, NavigateUri = new(VoiceLabCopy.MicrophoneSettingsUri), Visibility = Visibility.Collapsed,
        });
        footer.Children.Add(noteTag = NotesTag(""));
        var compose = new Grid { ColumnSpacing = 8 };
        compose.ColumnDefinitions.Add(new ColumnDefinition { Width = new(1, GridUnitType.Star) });
        compose.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var draft = new TextBox { PlaceholderText = "Add a note…" };
        AutomationProperties.SetAutomationId(draft, "Notes.Composer");
        draft.KeyDown += (_, args) =>
        {
            if (args.Key != VirtualKey.Enter) return;
            args.Handled = true;
            if (ViewModel.SaveRecordingNote(draft.Text) is { } saved) { draft.Text = ""; ShowSavedNote(saved); }
        };
        var mic = noteMic = Ui.Button("🎙", () => _ = RunAsync(ToggleNoteMicAsync, "Spoken note"));
        AutomationProperties.SetName(mic, "Record a spoken note");
        var reason = EditorViewModel.SpokenNoteReason(App.Services.Get("transcription.engineMode", "local"))
            ?? (App.Services.TakeTranscriber is null ? "Spoken notes need an on-device engine" : null);
        mic.IsEnabled = reason is null;
        ToolTipService.SetToolTip(mic, reason ?? "Record a spoken note");
        compose.Children.Add(draft); compose.Children.Add(mic); Grid.SetColumn(mic, 1);
        footer.Children.Add(compose);
        if (reason is not null) footer.Children.Add(Ui.Text(reason, "HelperText"));
        pane.Children.Add(footer); Grid.SetRow(footer, 3);
        ChatHost.Content = pane;

        var stageBody = noteStage = new Grid { Background = new SolidColorBrush(Microsoft.UI.Colors.Black) };
        stageBody.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
        stageBody.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        var playerView = new MediaPlayerElement { Stretch = Stretch.Uniform };
        stageBody.Children.Add(playerView);
        if (File.Exists(path))
        {
            notePlayer = new MediaPlayer { AutoPlay = false, Source = MediaSource.CreateFromUri(new Uri(path)) };
            playerView.SetMediaPlayer(notePlayer);
            notePlayer.MediaOpened += (_, _) => DispatcherQueue.TryEnqueue(() => { if (ViewModel.NotesMode == mode) SeekRecordingNote(mode.Seconds); });
        }
        else SetNoteProblem("This recording is missing. Your notes and edits are safe.");
        var transport = new Grid { Padding = new Thickness(8), ColumnSpacing = 8 };
        transport.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        transport.ColumnDefinitions.Add(new ColumnDefinition { Width = new(1, GridUnitType.Star) });
        var play = notePlay = Ui.Button("Play", () =>
        {
            if (notePlayer?.PlaybackSession.PlaybackState == MediaPlaybackState.Playing) notePlayer.Pause();
            else notePlayer?.Play();
        });
        play.IsEnabled = notePlayer is not null;
        transport.Children.Add(play);
        var ruler = new StackPanel();
        noteScrubber = new Slider { Maximum = Math.Max(0.001, source.DurationSeconds), Value = mode.Seconds };
        AutomationProperties.SetName(noteScrubber, "Recording playhead");
        noteScrubber.ValueChanged += (_, args) => { if (!syncingNoteClock) SeekRecordingNote(args.NewValue); };
        noteMarks = new Canvas { Height = 20 };
        noteMarks.SizeChanged += (_, _) => RefreshNoteMarks();
        ruler.Children.Add(noteScrubber); ruler.Children.Add(noteMarks);
        transport.Children.Add(ruler); Grid.SetColumn(ruler, 1);
        stageBody.Children.Add(transport); Grid.SetRow(transport, 1);
        noteNotice = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 5, Padding = new Thickness(6), Background = NoteTint,
            VerticalAlignment = VerticalAlignment.Top, HorizontalAlignment = HorizontalAlignment.Center, Visibility = Visibility.Collapsed };
        stageBody.Children.Add(noteNotice);
        stage.Children.Add(stageBody);
        noteTimer = DispatcherQueue.CreateTimer(); noteTimer.Interval = TimeSpan.FromMilliseconds(125);
        noteTimer.Tick += (_, _) => RefreshRecordingNoteClock(); noteTimer.Start();
        RefreshRecordingNoteRows(); RefreshRecordingNoteClock();
        draft.Focus(FocusState.Programmatic);
    }

    private static TextBlock NotesTag(string text) => new() { Text = text, Foreground = NotePurple, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center };

    private void SeekRecordingNote(double time)
    {
        ViewModel.NotesMode?.Seek(time);
        if (notePlayer is { } player) player.PlaybackSession.Position = TimeSpan.FromSeconds(time);
        RefreshRecordingNoteClock(readPlayer: false);
    }

    private void RefreshRecordingNoteClock(bool readPlayer = true)
    {
        if (ViewModel.NotesMode is not { } mode || noteTag is null || noteScrubber is null) return;
        var position = notePlayer?.PlaybackSession;
        if (readPlayer && position is not null && position.PlaybackState is MediaPlaybackState.Playing or MediaPlaybackState.Paused) mode.Seek(position.Position.TotalSeconds);
        syncingNoteClock = true; noteScrubber.Value = mode.Seconds; syncingNoteClock = false;
        noteTag.Text = $"✎ Note at {RecordingNotes.Time(mode.Seconds)} · {RecordingNotes.RecordingName(ViewModel.Project.Media, mode.Source.ContentKey)}";
        if (notePlay is not null) notePlay.Content = position?.PlaybackState == MediaPlaybackState.Playing ? "Pause" : "Play";
        var active = ViewModel.CurrentRecordingNotes.LastOrDefault(note => note.Seconds <= mode.Seconds)?.Id;
        foreach (var (id, row) in noteRowById) row.Background = id == active ? NoteTint : null;
        if (savedNoteId is not null && DateTimeOffset.UtcNow >= savedNoteUntil) DismissSavedNote();
    }

    private void RefreshRecordingNoteRows()
    {
        if (noteRows is null || noteCount is null) return;
        var notes = ViewModel.CurrentRecordingNotes;
        if (savedNoteId is { } id && !notes.Any(note => note.Id == id)) DismissSavedNote();
        noteCount.Text = $"· {notes.Count} {(notes.Count == 1 ? "note" : "notes")}";
        noteRows.Children.Clear(); noteRowById.Clear();
        foreach (var note in notes)
        {
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, Padding = new Thickness(4) };
            row.Children.Add(Ui.Button(RecordingNotes.Time(note.Seconds), () => SeekRecordingNote(note.Seconds)));
            var words = Ui.Button(note.Text, () => { });
            words.MaxWidth = 280;
            words.Click += (_, _) =>
            {
                SeekRecordingNote(note.Seconds);
                var edit = new TextBox { Text = note.Text, Width = 225 };
                row.Children.RemoveAt(1);
                row.Children.Insert(1, edit);
                edit.KeyDown += (_, args) =>
                {
                    if (args.Key != VirtualKey.Enter) return;
                    args.Handled = true; ViewModel.UpdateRecordingNote(note.Id, edit.Text); RefreshRecordingNoteRows();
                };
                edit.Focus(FocusState.Programmatic);
            };
            row.Children.Add(words);
            var delete = Ui.Button("×", () => { if (ViewModel.RemoveRecordingNote(note.Id)) RefreshRecordingNoteRows(); if (savedNoteId == note.Id) DismissSavedNote(); });
            AutomationProperties.SetName(delete, "Delete note"); row.Children.Add(delete);
            noteRows.Children.Add(row); noteRowById[note.Id] = row;
        }
        RefreshNoteMarks(); RefreshRecordingNoteClock(readPlayer: false);
    }

    private void RefreshNoteMarks()
    {
        if (noteMarks is not { } marks || ViewModel.NotesMode is not { } mode) return;
        marks.Children.Clear();
        foreach (var note in ViewModel.CurrentRecordingNotes)
        {
            var marker = new Button
            {
                Width = 20, Height = 20, MinWidth = 0, MinHeight = 0, BorderThickness = new Thickness(0), Padding = new Thickness(0),
                Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent), IsTabStop = true,
                Content = new Ellipse { Width = 6, Height = 6, Fill = NotePurple },
            };
            AutomationProperties.SetName(marker, $"Seek to {RecordingNotes.Time(note.Seconds)}: {note.Text}");
            Canvas.SetLeft(marker, Math.Max(0, Math.Clamp(note.Seconds / Math.Max(0.001, mode.Source.DurationSeconds), 0, 1) * (marks.ActualWidth - marker.Width)));
            marker.Click += (_, _) => SeekRecordingNote(note.Seconds);
            marks.Children.Add(marker);
        }
    }

    private void ShowSavedNote(RecordingNote note)
    {
        RefreshRecordingNoteRows();
        if (noteNotice is not { } notice) return;
        savedNoteId = note.Id; savedNoteUntil = DateTimeOffset.UtcNow.AddSeconds(4);
        notice.Children.Clear(); notice.Visibility = Visibility.Visible;
        notice.Children.Add(Ui.Text($"Saved as a note at {RecordingNotes.Time(note.Seconds)} ·"));
        var edit = Ui.Button("Edit now instead", () =>
        {
            if (ViewModel.RecordingNoteRequest(note.Id) is not { } request) return;
            _ = SendChatAsync(new(request, []), steer: false, startsNewTurn: true, onAccepted: () =>
            {
                if (ViewModel.RemoveRecordingNote(note.Id)) CloseRecordingNotes();
            });
        });
        edit.IsEnabled = agentChat is { SendReason: null };
        ToolTipService.SetToolTip(edit, agentChat?.SendReason);
        notice.Children.Add(edit);
    }

    private void DismissSavedNote()
    {
        savedNoteId = null;
        if (noteNotice is { } notice) { notice.Visibility = Visibility.Collapsed; notice.Children.Clear(); }
    }

    private void SetNoteProblem(string problem)
    {
        if (noteProblem is not null) noteProblem.Text = problem;
    }

    private async Task ToggleNoteMicAsync()
    {
        if (ViewModel.NotesMode is not { } mode || noteLifetime is not { } active || noteDecoding ||
            EditorViewModel.SpokenNoteReason(App.Services.Get("transcription.engineMode", "local")) is not null || App.Services.TakeTranscriber is not { } speech) return;
        var recorder = noteRecorder ??= new VoiceMicrophoneRecorder();
        if (noteCapturing)
        {
            noteCapturing = false; noteDecoding = true;
            var take = recorder.Stop();
            if (noteMic is { } button)
            {
                button.IsEnabled = false;
                button.Content = "🎙";
                AutomationProperties.SetName(button, "Record a spoken note");
            }
            try
            {
                var language = ViewModel.Project.Transcript?.Language ?? App.Services.Get("transcription.language", "en");
                var heard = await speech.WordsAsync(VoiceConsentAudio.Resample(take.Mono, take.Rate), language == "auto" ? "en" : language, active.Token);
                if (!active.IsCancellationRequested && ReferenceEquals(ViewModel.NotesMode, mode) &&
                    ViewModel.SaveRecordingNote(string.Join(" ", heard.Words.Select(word => word.Text)), true, noteMicTime) is { } saved) ShowSavedNote(saved);
            }
            catch (OperationCanceledException) when (active.IsCancellationRequested) { }
            catch (Exception) { if (!active.IsCancellationRequested) SetNoteProblem("Couldn't transcribe this note on this PC."); }
            finally
            {
                recorder.Discard();
                if (ReferenceEquals(ViewModel.NotesMode, mode)) { noteDecoding = false; if (noteMic is { } mic) mic.IsEnabled = true; }
            }
            return;
        }
        notePlayer?.Pause(); noteMicTime = mode.Seconds; SetNoteProblem("");
        if (noteMicrophoneSettings is { } settings) settings.Visibility = Visibility.Collapsed;
        noteDecoding = true;
        try
        {
            var access = DeviceAccessInformation.CreateFromDeviceClass(DeviceClass.AudioCapture);
            if (access.CurrentStatus != DeviceAccessStatus.Allowed)
            {
                using var capture = new MediaCapture();
                await capture.InitializeAsync(new MediaCaptureInitializationSettings { StreamingCaptureMode = StreamingCaptureMode.Audio });
            }
            active.Token.ThrowIfCancellationRequested();
            await recorder.StartAsync(30, active.Token);
            if (!ReferenceEquals(ViewModel.NotesMode, mode)) return;
            noteCapturing = true;
            if (noteMic is { } button)
            {
                button.Content = "Stop";
                AutomationProperties.SetName(button, "Stop recording the note");
            }
        }
        catch (OperationCanceledException) when (active.IsCancellationRequested) { }
        catch (Exception error) when (error is UnauthorizedAccessException or MicrophoneException { Error: MicrophoneError.Permission })
        {
            if (!ReferenceEquals(ViewModel.NotesMode, mode)) return;
            SetNoteProblem(PhraseMicrophoneCopy.Denied);
            if (noteMicrophoneSettings is { } link) link.Visibility = Visibility.Visible;
        }
        catch (Exception) { if (!active.IsCancellationRequested) SetNoteProblem("Couldn't start the microphone."); }
        finally { if (ReferenceEquals(ViewModel.NotesMode, mode)) noteDecoding = false; }
    }

    private void CloseRecordingNotes()
    {
        ViewModel.CloseNotesMode();
        if (noteStage is not { } overlay) return;
        noteTimer?.Stop(); noteTimer = null;
        noteLifetime?.Cancel(); noteLifetime?.Dispose(); noteLifetime = null;
        if (noteRecorder is { } recorder) { recorder.Discard(); _ = recorder.DisposeAsync(); noteRecorder = null; }
        noteCapturing = noteDecoding = false;
        if (PreviewStage.Child is Grid stage) stage.Children.Remove(overlay);
        noteStage = null;
        notePlayer?.Pause(); notePlayer?.Dispose(); notePlayer = null;
        DismissSavedNote(); noteRowById.Clear();
        ChatHost.Content = chatView;
        if (disposed) return;
        ShowChatColumn(notePreviousChat);
        (canvasTab, canvasViewerVisible, canvasTimelineVisible) = notePreviousCanvas;
        if (!workspaceVariant.TimelineInCanvas()) SetViewerVisible(notePreviousViewer);
        UpdateCanvasPresentation();
    }
}
