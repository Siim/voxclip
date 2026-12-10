import SwiftUI
import VoxClipCore

@MainActor struct RecordingNotesView: View {
    let editor: EditorModel
    @Bindable var mode: RecordingNotesMode
    @FocusState private var composerFocused: Bool
    @State private var editing: String?
    @State private var editedText = ""

    var body: some View {
        let _ = editor.projectRevision
        let notes = mode.orderedNotes(in: editor.project)
        let name = RecordingNotes.recordingName(editor.project.media, key: mode.key)
        let active = notes.last { $0.seconds <= mode.seconds }?.id
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                pill("Notes mode")
                Text(name).lineLimit(1)
                Text("· \(notes.count) \(notes.count == 1 ? "note" : "notes")").foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("‹ Back to your edit") { editor.closeRecordingNotes() }.buttonStyle(.plain)
                Text("Esc").font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("You're in Notes mode").fontWeight(.semibold)
                Text("Claude reads these notes whenever you ask for an edit or run Claude mode.")
                    .foregroundStyle(.secondary)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(.purple.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(notes) { note in
                        HStack(spacing: 8) {
                            Button(RecordingNotes.time(note.seconds)) { mode.seek(note.seconds) }
                                .font(.body.monospacedDigit()).foregroundStyle(.purple)
                                .accessibilityLabel("Seek to \(RecordingNotes.time(note.seconds))")
                            if editing == note.id {
                                TextField("Edit note", text: $editedText).onSubmit {
                                    editor.updateRecordingNote(note.id, text: editedText)
                                    editing = nil
                                }
                            } else {
                                Button {
                                    mode.seek(note.seconds)
                                    editing = note.id; editedText = note.text
                                } label: { Text(note.text).multilineTextAlignment(.leading) }
                                .accessibilityHint("Edit note")
                            }
                            Spacer(minLength: 0)
                            Button { editor.removeRecordingNote(note.id) } label: { Image(systemName: "xmark") }
                                .accessibilityLabel("Delete note")
                        }
                        .buttonStyle(.plain).padding(8)
                        .background(.purple.opacity(active == note.id ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
            if let problem = mode.problem { Text(problem).foregroundStyle(.secondary) }
            pill("Note at \(RecordingNotes.time(mode.seconds)) · \(name)")
            HStack {
                TextField("Add a note…", text: $mode.draft)
                    .focused($composerFocused)
                    .onSubmit { editor.saveRecordingNote(mode.draft) }
                    .accessibilityIdentifier("voxclip.notes.composer")
                let reason = editor.spokenRecordingNoteDisabledReason
                Button { editor.toggleSpokenRecordingNote() } label: {
                    Image(systemName: mode.microphone.recording ? "stop.fill" : "mic")
                }
                .disabled(reason != nil || mode.transcribing)
                .help(reason ?? "Record a spoken note")
                .accessibilityLabel(mode.microphone.recording ? "Stop recording note" : "Record a spoken note")
                .accessibilityHint(reason ?? "")
            }
            if let reason = editor.spokenRecordingNoteDisabledReason { Text(reason).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(12)
        .onAppear { composerFocused = true }
        .onExitCommand { Self.handleEscape(editor: editor, editing: &editing) }
    }

    static func handleEscape(editor: EditorModel, editing: inout String?) {
        if editing != nil { editing = nil }
        else { editor.closeRecordingNotes() }
    }

    private func pill(_ title: String) -> some View {
        Label(title, systemImage: "pencil").font(.caption.weight(.semibold)).foregroundStyle(.purple)
            .padding(.horizontal, 8).padding(.vertical, 4).background(.purple.opacity(0.12), in: Capsule())
    }
}

@MainActor struct RecordingNotesStage: View {
    let editor: EditorModel
    let mode: RecordingNotesMode

    var body: some View {
        let _ = editor.projectRevision
        VStack(spacing: 0) {
            PlayerSurface(player: mode.player)
                .overlay(alignment: .top) {
                    if let note = mode.saved {
                        HStack(spacing: 6) {
                            Text("Saved as a note at \(RecordingNotes.time(note.seconds)) ·")
                            Button("Edit now instead") { Task { await editor.editRecordingNoteNow(note.id) } }
                                .disabled(editor.agentChat.disabledReason != nil)
                                .help(editor.agentChat.disabledReason ?? "Send this note to Claude instead")
                        }
                        .font(.caption).padding(8).background(.regularMaterial, in: Capsule()).padding(8)
                    }
                }
            HStack {
                Button { mode.togglePlayback() } label: { Image(systemName: mode.playing ? "pause.fill" : "play.fill") }
                    .disabled(mode.player.currentItem == nil).accessibilityLabel(mode.playing ? "Pause" : "Play")
                Text(RecordingNotes.time(mode.seconds)).font(.caption.monospacedDigit())
                VStack(spacing: 0) {
                    Slider(value: Binding(get: { mode.seconds }, set: { mode.seek($0) }), in: 0...max(mode.duration, 0.001))
                        .accessibilityLabel("Recording playhead")
                    GeometryReader { geometry in
                        ForEach(mode.orderedNotes(in: editor.project)) { note in
                            Button { mode.seek(note.seconds) } label: { Circle().fill(.purple).frame(width: 6, height: 6) }
                                .buttonStyle(.plain).accessibilityLabel("Note at \(RecordingNotes.time(note.seconds))")
                                .position(x: min(1, note.seconds / max(mode.duration, 0.001)) * geometry.size.width, y: 4)
                        }
                    }
                    .frame(height: 8)
                }
                Text(RecordingNotes.time(mode.duration)).font(.caption.monospacedDigit())
            }
            .padding(8)
        }
        .onExitCommand { editor.closeRecordingNotes() }
    }
}
