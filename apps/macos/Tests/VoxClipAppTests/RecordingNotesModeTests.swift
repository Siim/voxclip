#if DEBUG
import Foundation
import Testing
import VoxClipTestSupport
@testable import VoxClip
@testable import VoxClipCore

@Suite(.serialized, .offlineFixtures) @MainActor struct RecordingNotesModeTests {
    @Test func notesCommandsCloseAndSendTheTimestampedRequest() async throws {
        let fixture = try SharedResources.locate().root.appendingPathComponent("fixtures/recordings/two-recordings.voxclip")
        let project = try ProjectJSON.decode(Data(contentsOf: fixture))
        let dataRoot = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-notes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dataRoot) }
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path]))
        let connector = ScriptedConnector(replies: [.object(["say": .string("Understood."), "done": .bool(true), "calls": .array([]), "next": .array([])])])
        app.connectorOverride = { _ in connector }
        let editor = try await PreviewFailureStageTests.editor(project, preview: PreviewFailureStageTests.FailingEngine(), app: app)
        let recording = try #require(project.media.additionalSources.first)
        editor.openRecordingNotes(recording.contentKey)
        editor.closeRecordingNotes()
        #expect(editor.recordingNotesMode == nil)
        editor.openRecordingNotes(recording.contentKey)
        var editing: String?
        RecordingNotesView.handleEscape(editor: editor, editing: &editing)
        #expect(editor.recordingNotesMode == nil)
        editor.openRecordingNotes(recording.contentKey)
        editor.saveRecordingNote("Use the lantern payoff.", at: 0.75)
        let note = try #require(editor.project.notes.first)
        app.set("llm.connector", .string("claude-code"))
        app.set("llm.model.claude-code", .string("fixture"))
        await editor.editRecordingNoteNow(note.id)
        let request = try #require(await connector.requests.first)
        #expect(request.instruction.contains("At 0:00 in DJI_0010.MOV: Use the lantern payoff."))
        let target = try RenderCallerInputs.timeline(project: project).mapTime(4.75)
        #expect(editor.project.agentThread?.turns.last?.request.aim == .moment(nil, seconds: target))
        #expect(!request.instruction.contains("The creator's notes on the recordings:"))
        #expect(editor.recordingNotesMode == nil && editor.project.notes.isEmpty)
    }

    @Test func notesModeKeepsAndEditsSourceLocalNotes() async throws {
        let fixture = try SharedResources.locate().root.appendingPathComponent("fixtures/recordings/two-recordings.voxclip")
        let project = try ProjectJSON.decode(Data(contentsOf: fixture))
        let dataRoot = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-notes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dataRoot) }
        let locations = DataLocations(environment: ["VOXCLIP_DATA_DIR": dataRoot.path])
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: locations)
        let editor = try await PreviewFailureStageTests.editor(project, preview: PreviewFailureStageTests.FailingEngine(), app: app)
        #expect(editor.app.locations.root == dataRoot)
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        let recording = try #require(project.media.additionalSources.first)
        editor.app.set("transcription.engineMode", .string("elevenlabs"))
        editor.previewStop = 1.5
        editor.playbackRate = 2
        editor.openRecordingNotes(recording.contentKey)
        #expect(editor.previewStop == 1.5)
        #expect(editor.playbackRate == 2)
        let mode = try #require(editor.recordingNotesMode)
        let word = try #require(editor.words.first)
        editor.select(word.id)
        let cuts = editor.cutWordIDs
        undo.beginUndoGrouping()
        editor.toggleSelectionCut()
        undo.endUndoGrouping()
        #expect(editor.cutWordIDs == cuts)
        #expect(editor.spokenRecordingNoteDisabledReason == "Spoken notes need an on-device engine")
        mode.seek(0.75)
        undo.beginUndoGrouping()
        editor.saveRecordingNote("The lantern payoff.")
        undo.endUndoGrouping()
        let saved = try #require(editor.project.notes.first)
        #expect(saved.recordingKey == recording.contentKey && saved.seconds == 0.75)
        #expect(mode.saved?.id == saved.id)
        undo.undo()
        #expect(editor.project.notes.isEmpty)
        #expect(mode.saved == nil)
        undo.redo()
        undo.beginUndoGrouping()
        editor.updateRecordingNote(saved.id, text: "Use the lantern payoff.")
        undo.endUndoGrouping()
        #expect(editor.project.notes.first?.text == "Use the lantern payoff.")
        undo.beginUndoGrouping()
        editor.removeRecordingNote(saved.id)
        undo.endUndoGrouping()
        #expect(editor.project.notes.isEmpty)
        undo.undo()
        #expect(editor.project.notes.first?.id == saved.id)
        let transcript = try #require(editor.project.transcript)
        #expect(editor.makeStoryRequest(transcript).notesBlock().contains("Use the lantern payoff."))
        let aimed = editor.recordingNoteRequest(saved.id)
        #expect(aimed?.text == "At 0:00 in DJI_0010.MOV: Use the lantern payoff.")
        #expect(editor.recordingNotesMode != nil && editor.project.notes.first?.id == saved.id)
        editor.openRecordingNotes(recording.contentKey)
        editor.closeRecordingNotes()
        #expect(editor.recordingNotesMode == nil)

        undo.groupsByEvent = true
        undo.beginUndoGrouping()
        undo.endUndoGrouping()
        #expect(undo.groupingLevel == 1)
        editor.beginUndoGroup("Make it postable")
        var cutProject = editor.project
        cutProject.edits.cutWordIds = [word.id]
        try #require(editor.replace(cutProject, name: "Cut words") != nil)
        editor.openRecordingNotes(recording.contentKey)
        editor.saveRecordingNote("Keep the lantern.")
        let groupedNote = try #require(editor.project.notes.first { $0.id != saved.id })
        editor.updateRecordingNote(groupedNote.id, text: "Use the lantern payoff.")
        editor.removeRecordingNote(groupedNote.id)
        let laterWord = try #require(transcript.words.first { $0.id != word.id })
        cutProject = editor.project
        cutProject.edits.cutWordIds.append(laterWord.id)
        try #require(editor.replace(cutProject, name: "Cut another word") != nil)
        editor.endUndoGroup()
        #expect(undo.groupsByEvent)
        try await Task.sleep(for: .milliseconds(10))
        #expect(undo.groupingLevel == 0)
        undo.undo()
        #expect(!editor.cutWordIDs.contains(laterWord.id))
        #expect(!editor.project.notes.contains { $0.id == groupedNote.id })
        undo.undo()
        #expect(editor.project.notes.first { $0.id == groupedNote.id }?.text == "Use the lantern payoff.")
        undo.undo()
        #expect(editor.project.notes.first { $0.id == groupedNote.id }?.text == "Keep the lantern.")
        undo.undo()
        #expect(!editor.project.notes.contains { $0.id == groupedNote.id })
        #expect(editor.cutWordIDs.contains(word.id))
        undo.undo()
        #expect(!editor.cutWordIDs.contains(word.id))
    }
}
#endif
