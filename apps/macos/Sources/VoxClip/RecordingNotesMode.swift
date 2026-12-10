import AVFoundation
import SwiftUI
import VoxClipCore
import VoxClipMedia

@MainActor @Observable final class RecordingNotesMode {
    let key: String
    let duration: Double
    let player = AVPlayer()
    let microphone = VoiceMicrophoneRecorder()
    var seconds: Double
    var draft = ""
    var problem: String?
    var saved: RecordingNote?
    var transcribing = false
    var playing = false
    @ObservationIgnored var playbackObserver: Any?
    @ObservationIgnored var noticeTask: Task<Void, Never>?
    @ObservationIgnored var speechTask: Task<Void, Never>?
    @ObservationIgnored var spokenAt: Double?

    init(key: String, duration: Double, seconds: Double) {
        self.key = key
        self.duration = max(0, duration)
        self.seconds = max(0, min(seconds, duration))
    }

    func load(_ url: URL) {
        player.replaceCurrentItem(with: AVPlayerItem(url: url))
        seek(seconds)
        playbackObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                if time.seconds.isFinite { self?.seconds = time.seconds }
                if let self { self.playing = self.player.rate != 0 }
            }
        }
    }

    func seek(_ seconds: Double) {
        self.seconds = max(0, min(seconds, duration))
        player.seek(to: CMTime(seconds: self.seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func togglePlayback() {
        guard player.currentItem != nil else { return }
        if playing { player.pause() }
        else {
            if seconds >= duration { seek(0) }
            player.play()
        }
        playing.toggle()
    }

    func orderedNotes(in project: Project) -> [RecordingNote] {
        project.notes.filter { $0.recordingKey == key }.sorted { ($0.seconds, $0.createdAt, $0.id) < ($1.seconds, $1.createdAt, $1.id) }
    }

    func showSaved(_ note: RecordingNote) {
        noticeTask?.cancel()
        saved = note
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.saved = nil }
        }
    }

    func close() {
        speechTask?.cancel()
        noticeTask?.cancel()
        microphone.discard()
        player.pause()
        if let playbackObserver { player.removeTimeObserver(playbackObserver); self.playbackObserver = nil }
        player.replaceCurrentItem(with: nil)
    }

    isolated deinit { close() }
}

@MainActor extension EditorModel {
    var notesRecordingKey: String {
        if case .recording(let key) = recordingTranscriptChoice { return key }
        return recordingClock?.localTime(playhead)?.key ?? project.media.source.contentKey
    }

    func openRecordingNotes(_ key: String? = nil) {
        let key = key ?? notesRecordingKey
        guard capabilities.writable, let source = ([project.media.source] + project.media.additionalSources).first(where: { $0.contentKey == key }) else { return }
        let local = recordingClock?.localTime(playhead)
        let initial = local?.key == key ? local?.localSeconds ?? 0 : key == project.media.source.contentKey && local == nil ? playhead : 0
        pauseForRecordingNotes()
        closeRecordingNotes()
        let mode = RecordingNotesMode(key: key, duration: source.durationSeconds, seconds: initial)
        recordingNotesMode = mode
        let url = source.contentKey == project.media.source.contentKey ? sourceURL : recordingURL(source)
        if FileManager.default.fileExists(atPath: url.path) { mode.load(url) }
        else { mode.problem = "This recording is missing. Your notes and edits are safe." }
    }

    func closeRecordingNotes() {
        recordingNotesMode?.close()
        recordingNotesMode = nil
    }

    func saveRecordingNote(_ text: String, spoken: Bool = false, at seconds: Double? = nil) {
        guard let mode = recordingNotesMode else { return }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let note = RecordingNote(id: UUID().uuidString.lowercased(), recordingKey: mode.key, seconds: seconds ?? mode.seconds,
                                 text: text, spoken: spoken, createdAt: Date())
        var next = project
        next.notes.append(note)
        guard replace(next, name: "Add recording note") != nil else { return }
        if !spoken { mode.draft = "" }
        mode.showSaved(note)
    }

    func updateRecordingNote(_ id: String, text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let index = project.notes.firstIndex(where: { $0.id == id }), project.notes[index].text != text else { return }
        var next = project
        next.notes[index].text = text
        _ = replace(next, name: "Edit recording note")
    }

    @discardableResult func removeRecordingNote(_ id: String) -> Bool {
        guard project.notes.contains(where: { $0.id == id }) else { return false }
        var next = project
        next.notes.removeAll { $0.id == id }
        guard replace(next, name: "Delete recording note") != nil else { return false }
        if recordingNotesMode?.saved?.id == id { recordingNotesMode?.saved = nil }
        return true
    }

    func editRecordingNoteNow(_ id: String) async {
        guard let request = recordingNoteRequest(id) else { return }
        await agentChat.send(request.text, aim: request.aim, startsNewTurn: true) {
            if removeRecordingNote(id) { closeRecordingNotes() }
        }
    }

    func recordingNoteRequest(_ id: String) -> AgentTurn.Request? {
        guard let note = project.notes.first(where: { $0.id == id }) else { return nil }
        let name = RecordingNotes.recordingName(project.media, key: note.recordingKey)
        let text = "At \(RecordingNotes.time(note.seconds)) in \(name): \(note.text)"
        let aim: AgentAim? = if let sourceTime = ProjectClock.build(project).clockTime(key: note.recordingKey, localSeconds: note.seconds),
                              let timeline = try? RenderCallerInputs.timeline(project: project) {
            .moment(nil, seconds: timeline.mapTime(sourceTime))
        } else { nil }
        return .init(text: text, aim: aim)
    }

    var spokenRecordingNoteDisabledReason: String? {
        app.string("transcription.engineMode", fallback: "local") == "elevenlabs" ? "Spoken notes need an on-device engine" : nil
    }

    func toggleSpokenRecordingNote() {
        guard let mode = recordingNotesMode, spokenRecordingNoteDisabledReason == nil, !mode.transcribing else { return }
        if mode.microphone.recording {
            mode.microphone.stop()
            return
        }
        guard mode.speechTask == nil else { return }
        mode.player.pause()
        mode.spokenAt = mode.seconds
        mode.problem = nil
        mode.microphone.onStopped = { [weak self, weak mode] in
            guard let self, let mode, self.recordingNotesMode === mode else { return }
            let samples = mode.microphone.samples
            if samples.isEmpty { mode.problem = "No speech was captured."; return }
            mode.transcribing = true
            mode.speechTask = Task { [weak self, weak mode] in
                guard let self, let mode else { return }
                defer { mode.speechTask = nil; mode.transcribing = false; mode.microphone.discard() }
                do {
                    let words = try await self.transcribeRecordingNote(samples)
                    guard !Task.isCancelled, self.recordingNotesMode === mode else { return }
                    if words.isEmpty { mode.problem = "No speech was recognized." }
                    else { self.saveRecordingNote(words, spoken: true, at: mode.spokenAt) }
                } catch {
                    if !Task.isCancelled { mode.problem = "Couldn't transcribe this note on this Mac." }
                }
            }
        }
        mode.speechTask = Task { [weak mode] in
            guard let mode else { return }
            do { try await mode.microphone.start(maximumSeconds: 30) }
            catch { if !Task.isCancelled { mode.problem = "Couldn't start the microphone." } }
            if Task.isCancelled { mode.microphone.discard() }
            mode.speechTask = nil
        }
    }

    private func transcribeRecordingNote(_ samples: [Float]) async throws -> String {
        let chosen = app.string("transcription.engineMode", fallback: "local")
        let language = project.transcript?.language ?? app.string("transcription.language", fallback: "auto")
        let engine: any Transcriber
        let plan: TranscriptionPlan
        if chosen == "apple" || (chosen == "local" && language == "en") {
            engine = AppleSpeechTranscriber(locations: app.locations)
            plan = TranscriptionPlan(engine: .appleSpeech)
        } else {
            guard chosen != "elevenlabs", let shared = app.shared else { throw MicrophoneTakeError.transcriptionUnavailable }
            let catalog = BundledModelCatalog(shared: shared)
            let model = try await app.modelLibrary.localModel(language: language)
            engine = WhisperCppTranscriber(catalog: catalog, locations: app.locations)
            plan = TranscriptionPlan(engine: .whispercpp, model: model.id)
        }
        guard let local = OnDeviceTakeTranscriber(engine: engine, plan: plan) else { throw MicrophoneTakeError.transcriptionUnavailable }
        let spoken = try await local.words(samples, language: chosen == "apple" && language == "auto" ? "en" : language)
        return spoken.words.map(\.text).joined(separator: " ")
    }
}
