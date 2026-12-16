import SwiftUI
import UniformTypeIdentifiers
import VoxClipCore
import VoxClipMedia

struct RecordingFeedback: Equatable {
    let text: String
    let revision: Int
}

@MainActor struct RecordingEditToast: View {
    let editor: EditorModel

    var body: some View {
        if let feedback = editor.recordingFeedback, feedback.revision == editor.projectRevision {
            HStack {
                Text(feedback.text).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if editor.undoManager?.canUndo == true {
                    Button("Undo") { editor.recordingFeedback = nil; editor.undoEdit() }
                        .disabled(editor.undoReason != nil)
                        .help(editor.undoReason ?? "")
                        .accessibilityHint(editor.undoReason ?? "")
                }
                Button("Dismiss", systemImage: "xmark") { editor.recordingFeedback = nil }.labelStyle(.iconOnly)
            }
            .font(.system(size: 11)).padding(8).background(DesignValues.color("bg.muted"))
            .task(id: feedback.revision) {
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled, editor.recordingFeedback == feedback { editor.recordingFeedback = nil }
            }
        }
    }
}

@MainActor struct RecordingSwitcher: View {
    let editor: EditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ScrollView(.horizontal) {
                    recordingChips
                }
                .scrollIndicators(.hidden)
                AddRecordingMenu(editor: editor)
            }
            if let recording = editor.colorRecording, recording.video != nil {
                RecordingColorRow(editor: editor, recording: recording).id(recording.contentKey)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .dropDestination(for: URL.self) { urls, _ in
            guard editor.addRecordingReason == nil, let url = urls.first, url.isFileURL,
                  let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType, type.conforms(to: .movie) else { return false }
            editor.addRecording(at: url)
            return true
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Transcript recordings")
    }

    private var recordingChips: some View {
        HStack(spacing: 6) {
                if let clip = editor.activeClip, editor.hasSeveralRecordings {
                    chip(.playOrder) { Text("\(editor.scopeName(clip.id)) · play order") }
                }
                if editor.hasSeveralRecordings || editor.pendingRecording != nil {
                    ForEach(Array(editor.recordingRegions.enumerated()), id: \.element.key) { index, region in
                        chip(.recording(region.key)) {
                            HStack(spacing: 5) {
                                RecordingLabel(region: region)
                                Text("· \(storyTakeTime(Double(region.durationSamples) / Double(editor.recordingClock?.sampleRate ?? 48_000)))")
                                if region.gainDb != 0, let primary = editor.recordingRegions.first {
                                    let gain = region.gainDb
                                    Text("· \(gain < 0 ? "−" : "+")\(toFixed1(abs(gain))) dB to match \(primary.label)").foregroundStyle(.secondary)
                                } else {
                                    Text("· Transcribed").foregroundStyle(.secondary)
                                }
                            }
                        }
                        .accessibilityLabel("Recording \(region.label), \(index + 1) of \(editor.recordingRegions.count), transcribed")
                        .contextMenu { Button("Take notes on this recording") { editor.openRecordingNotes(region.key) } }
                    }
                }
                if editor.hasSeveralRecordings { chip(.all) { Text("All") } }
                if !editor.hasSeveralRecordings && editor.pendingRecording == nil {
                    Button("Take notes on this recording", systemImage: "pencil") { editor.openRecordingNotes() }
                        .labelStyle(.iconOnly)
                        .disabled(!editor.capabilities.writable)
                        .help(editor.capabilities.writable ? "Take notes on this recording" : "This version is read-only.")
                }
                ForEach(editor.recordingCompanions.filter { $0.contentKey != editor.pendingRecording?.reference.contentKey }, id: \.contentKey) { source in
                    HStack(spacing: 5) {
                        Text("\(ProjectClock.label(source)) · Not transcribed")
                        Button { editor.openRecordingNotes(source.contentKey) } label: { Image(systemName: "pencil") }
                            .accessibilityLabel("Take notes on this recording")
                        Button("Transcribe on this Mac") {
                            editor.addRecording(at: editor.recordingURL(source), companion: source, onThisMac: true)
                        }
                        .disabled(editor.addRecordingReason != nil)
                    }
                    .font(.system(size: 11))
                }
                if let pending = editor.pendingRecording {
                    Text("\(pending.label) · \(pending.state)").font(.system(size: 11))
                    Button { editor.openRecordingNotes(pending.reference.contentKey) } label: { Image(systemName: "pencil") }
                        .accessibilityLabel("Take notes on this recording")
                        .disabled(!editor.recordingCompanions.contains { $0.contentKey == pending.reference.contentKey })
                        .help("Save this recording to the project before taking notes.")
                    if pending.transcriber.isRunning {
                        Button("Cancel") { pending.transcriber.cancel() }
                    } else if !pending.transcriber.isVisible {
                        Button(pending.transcriber.paid ? "Transcribe with ElevenLabs" : "Transcribe on this Mac") {
                            Task { await pending.transcriber.open() }
                        }
                    }
                }
                if editor.recordingImportTask != nil && editor.pendingRecording == nil { Text("Reading recording…").font(.system(size: 11)) }
        }
    }

    private func chip<LabelContent: View>(_ choice: RecordingTranscriptChoice, @ViewBuilder label: () -> LabelContent) -> some View {
        let selected = choice == editor.transcriptRecordingScope
        return Button { editor.chooseRecordingTranscript(choice) } label: { label().font(.system(size: 11)) }
            .buttonStyle(.bordered)
            .tint(selected ? Color(nsColor: DesignValues.accentFill) : nil)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor private struct RecordingColorRow: View {
    let editor: EditorModel
    let recording: MediaReference
    @State private var detected: CameraLogProfile?
    @State private var importing = false
    @State private var useForDLogM = false
    @State private var error: String?

    private var library: ImportedLUTLibrary { ImportedLUTLibrary(dataDirectory: editor.app.locations.root) }
    private var choice: String? { editor.recordingLogChoice(for: recording.contentKey) }
    private var conversion: String {
        RecordingLogChoice.displayLabel(choice, detected: detected, dLogMLUT: library.dLogMDefault)
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("Shot in Log?")
            Picker("Shot in Log?", selection: Binding(get: { choice ?? "auto" }, set: {
                _ = editor.setRecordingLog($0 == "auto" ? nil : $0, for: recording.contentKey)
            })) {
                Text("Auto").tag("auto")
                Text("None").tag("none")
                Text("Apple Log").tag("apple-log")
                Text("D-Log M").tag("d-log-m")
                if let choice, ImportedLUTLibrary.isID(choice) { Text("LUT").tag(choice) }
            }
            .labelsHidden().pickerStyle(.segmented).fixedSize()
            Text(conversion).foregroundStyle(.secondary)
            Button(importing ? "Cancel LUT import" : "Use a LUT…") { importing.toggle(); error = nil }
                .disabled(!editor.capabilities.edit)
        }
        .controlSize(.small)
        if importing {
            HStack {
                Text("Drop a .cube conversion LUT here")
                    .padding(6).background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                    .dropDestination(for: URL.self) { urls, _ in
                        guard let url = urls.first, url.isFileURL else { return false }
                        do {
                            let entry = try library.importFile(at: url)
                            if useForDLogM { try library.setDLogMDefault(entry.id) }
                            if !editor.setRecordingLog(useForDLogM ? "d-log-m" : entry.id, for: recording.contentKey) {
                                editor.schedulePreviewUpdate(mediaChanged: false)
                            }
                            importing = false
                            return true
                        } catch let failure {
                            error = failure.localizedDescription
                            return false
                        }
                    }
                Toggle("Use for every D-Log M recording", isOn: $useForDLogM)
            }
        }
        if let error { Text(error).foregroundStyle(.secondary) }
        Color.clear.frame(height: 0).task(id: editor.recordingURL(recording)) {
            let profile = await AVMediaProbe.cameraLogProfile(at: editor.recordingURL(recording))
            if !Task.isCancelled { detected = profile }
        }
    }
}

extension EditorModel {
    var colorRecording: MediaReference? {
        if case let .recording(key) = transcriptRecordingScope, key != project.media.source.contentKey {
            return project.media.additionalSources.first { $0.contentKey == key }
        }
        return project.media.source
    }

    func recordingLogChoice(for key: String) -> String? { RecordingLogChoice.read(project.extensions)[key] }

    @discardableResult func setRecordingLog(_ choice: String?, for key: String) -> Bool {
        guard capabilities.edit, recordingLogChoice(for: key) != choice else { return false }
        var next = project
        let extensions = RecordingLogChoice.setting(choice, for: key, in: project.extensions)
        next.extensions = extensions.isEmpty ? nil : extensions
        return replace(next, name: "Change recording color") != nil
    }
}

@MainActor struct RecordingPartPicker: View {
    let editor: EditorModel
    let clip: ClipRange
    let region: ProjectClock.Region

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Select words in \(region.label) to add them to \(editor.scopeName(clip.id)) · \(editor.partPickAfter.map { "after part \($0)" } ?? "at the end")")
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Add as Part \(editor.recordingPartNumber)") { editor.addSelectionAsStoryPart() }
                    .disabled(editor.addStoryPartReason != nil)
                Button("Done") { editor.partPickKey = nil }
            }
            if let reason = editor.storyPartError ?? editor.addStoryPartReason {
                Text(reason).foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(DesignValues.color("bg.muted"))
        .onExitCommand { editor.partPickKey = nil }
    }
}
