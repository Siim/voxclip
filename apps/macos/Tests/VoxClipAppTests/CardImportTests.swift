#if DEBUG
import AppKit
import Foundation
import Observation
import Testing
import VoxClipCore
import VoxClipMedia
@testable import VoxClip

private actor CardConnectorSpy: LLMConnector {
    nonisolated let id = ConnectorID.openai
    private(set) var requests = 0
    private(set) var frameLabels: [String] = []

    func status() -> ConnectorStatus { .ready }
    func models(refresh: Bool) -> [LLMModel] { [] }
    func contextTokens(model: String) -> Int? { 128_000 }
    func supportsImages() -> Bool { true }

    func send(_ request: LLMRequest, model: String) -> RawCompletion {
        requests += 1
        frameLabels = request.images.map(\.label)
        return RawCompletion(text: """
        {"clips":[{"title":"Superscribe","reason":"The origin and payoff.","score":9,"parts":[
          {"start_line":1,"end_line":1,"take_reason":"0010 says “a dictation tool that supports time tracking”"},
          {"start_line":5,"end_line":5},{"start_line":7,"end_line":7},
          {"start_line":3,"end_line":3,"take_reason":"Only 0010 says “It’s a reporting tool”"},
          {"start_line":8,"end_line":8}],"not_in_take":""}]}
        """, model: model, stop: .complete)
    }
}

private struct CardTestKeys: ProviderKeyStore {
    func hasKey(for provider: String) async -> Bool { false }
    func save(_ value: String, for provider: String) async throws { }
}

private actor CardPreviewTranscriber: Transcriber {
    nonisolated let engine = TranscriptEngine.whispercpp
    private(set) var sourceKey: String?
    private(set) var requestedAt: ContinuousClock.Instant?

    nonisolated func capabilities(model: String?) -> TranscriberCapabilities {
        .init(timing: .native, verbatim: true, autoLanguage: true, onDevice: true)
    }
    func supports(_ language: LanguageChoice, model: String?) -> Bool { true }
    func readiness(for plan: TranscriptionPlan) -> Readiness { .ready }
    func prepare(for plan: TranscriptionPlan, progress: @escaping @Sendable (Double) -> Void) throws { }
    func transcribe(_ request: TranscriptionRequest, progress: @escaping @Sendable (TranscriptionProgress) -> Void) throws -> RawTranscript {
        sourceKey = request.contentKey
        requestedAt = .now
        #expect(request.audio.sampleCount > 16_000)
        #expect(try Data(contentsOf: request.audio.wav16k).starts(with: Data("RIFF".utf8)))
        return .init(engine: .init(id: engine, engineVersion: "fixture"), grouping: .init(end: .lastToken, conf: .single, bracketEvents: false),
                     tokens: [.init(text: "Proxy.", start: 0.2, end: 0.5), .init(text: "Cut", start: 0.6, end: 0.8),
                              .init(text: "this.", start: 0.9, end: 1.1)], language: "en", verbatim: true, timing: .native)
    }
}

@MainActor @Suite(.serialized) struct CardImportTests {
    @Test func folderWithDJIProxyTranscribesItButKeepsTheOriginalAsProjectMedia() async throws {
        _ = NSApplication.shared
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("voxclip-proxy-\(UUID())", isDirectory: true)
        defer { try? files.removeItem(at: root) }
        let card = root.appendingPathComponent("Card")
        let library = root.appendingPathComponent("Library")
        try files.createDirectory(at: card, withIntermediateDirectories: true)
        let fixture = try SharedResources.locate().root.appendingPathComponent("fixtures/dji-lrf")
        for path in ["DJI_0001.MP4", "matching/DJI_0001.LRF"] {
            let source = fixture.appendingPathComponent(path)
            try files.copyItem(at: source, to: card.appendingPathComponent(source.lastPathComponent))
        }
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.appendingPathComponent("Data").path]))
        let transcriber = CardPreviewTranscriber()
        let importer = CardImport(library: library, previewTranscriber: transcriber)
        defer { cleanUp(app, importer) }
        app.connectorOverride = { _ in CardConnectorSpy() }
        app.providerKeyStoreOverride = CardTestKeys()
        app.voiceRecoveryForTests = { }
        #expect(app.set("update.autoCheck", .bool(false)))
        #expect(app.set("llm.connector", .string("openai")))
        await app.start()
        let offeredAt = ContinuousClock.now
        importer.offer(card)
        try await waitUntil { !importer.selected.isEmpty }
        let listedAt = ContinuousClock.now
        #expect(importer.selected.map { $0.media.video?.width } == [160])
        let startedAt = ContinuousClock.now
        importer.start(app)
        try await waitUntil { importer.copied == 1 }
        let copiedAt = ContinuousClock.now
        try await waitUntil { importer.rows.first?.model?.sendConfirmation.isPresented == true || !importer.running }
        importer.rows.first?.model?.sendConfirmation.cancel()
        try await waitUntil { !importer.running }
        let row = try #require(importer.rows.first)
        let projectURL = try #require(row.url)
        let project = try await JSONProjectStore().load(from: projectURL)
        let model = try #require(row.model)
        let original = fixture.appendingPathComponent("DJI_0001.MP4")
        #expect(project.media.source.video?.width == 640)
        let words = try #require(project.transcript).words.filter { $0.kind == .word }
        #expect(words.map(\.text) == ["Proxy.", "Cut", "this."])
        #expect(Set(project.edits.cutWordIds) == Set(words.suffix(2).map(\.id)))
        #expect(model.spokenRetakeReview?.commandCount == 1)
        let sidecar = card.appendingPathComponent("DJI_0001.LRF")
        let previewKey = try JSONProjectStore.contentKey(for: sidecar)
        #expect(await transcriber.sourceKey == previewKey)
        #expect(model.cardFramePreviews[model.sourceURL]?.resolvingSymlinksInPath() == sidecar.resolvingSymlinksInPath())
        let requestedAt = try #require(await transcriber.requestedAt)
        #expect(model.sourceURL.pathExtension == "mp4")
        #expect(try Data(contentsOf: model.sourceURL) == Data(contentsOf: original))
        #expect(try await JSONProjectStore().resolveSource(for: project, projectURL: projectURL) == model.sourceURL)
        print("drop-to-post card ingest · list=\(offeredAt.duration(to: listedAt)) · transcription input=\(startedAt.duration(to: requestedAt)) · original saved=\(startedAt.duration(to: copiedAt))")
    }

    @Test(.timeLimit(.minutes(3))) func bestVersionsIgnoresRecordingsDeduplicatedAfterStart() async throws {
        let (app, importer, spy) = try await openThreeRecordings(connector: true)
        defer { cleanUp(app, importer) }
        let folder = try #require(importer.folder)
        let library = folder.deletingLastPathComponent().appendingPathComponent("Library")
        let fixture = try SharedResources.locate().root.appendingPathComponent("fixtures/dji-lrf")
        let original = folder.appendingPathComponent("DJI_0001.MP4")
        let files = FileManager.default
        try files.copyItem(at: fixture.appendingPathComponent("DJI_0001.MP4"), to: original)
        let recordings = try await RecordingFolder.scan(folder, library: library)
        let duplicate = try #require(recordings.first { $0.url.lastPathComponent == original.lastPathComponent })
        let local = try await RecordingFolder.copy(duplicate, to: library)
        try Data().write(to: local.deletingPathExtension().appendingPathExtension("voxclip"))
        try files.copyItem(at: fixture.appendingPathComponent("matching/DJI_0001.LRF"),
                           to: folder.appendingPathComponent("DJI_0001.LRF"))

        importer.offer(folder)
        await withCheckedContinuation { continuation in
            withObservationTracking { _ = importer.chosen } onChange: { continuation.resume() }
        }
        try #require(importer.scanRunning && importer.selected.count == 4)
        importer.start(app, mode: .bestVersions)
        try await waitUntil { importer.combinedEditor?.sendConfirmation.isPresented == true || !importer.running }
        #expect(importer.copied == 3)
        #expect(importer.rows.first { $0.id == duplicate.id }?.status == "Skipped")
        #expect(importer.combinedEditor?.recordingRegions.count == 3)
        #expect(importer.combinedEditor?.sendConfirmation.isPresented == true, Comment(rawValue: importer.notice ?? "No approval"))
        #expect(await spy.requests == 0)
        importer.combinedEditor?.sendConfirmation.cancel()
        try await waitUntil { !importer.running }
    }

    @Test(.timeLimit(.minutes(3))) func bestVersionsSavesAllProjectsAndShowsFivePartsAfterInlineApproval() async throws {
        let (app, importer, spy) = try await openThreeRecordings(connector: true)
        defer { cleanUp(app, importer) }
        importer.start(app, mode: .bestVersions)
        try await waitUntil { importer.combinedEditor?.sendConfirmation.isPresented == true || !importer.running }
        let editor = try #require(importer.combinedEditor, Comment(rawValue: importer.notice ?? "No combined project"))
        let url = try #require(importer.combinedURL)
        let prompt = try #require(editor.sendConfirmation.prompt, Comment(rawValue: editor.clipError ?? "No approval"))
        #expect(prompt.billed)
        #expect(await spy.requests == 0)
        try await verifySavedProjects(importer)
        let before = try await JSONProjectStore().load(from: url)
        #expect(before.edits.clips.isEmpty)
        #expect(ProjectClock.label(before.media.source) == "0010")
        editor.sendConfirmation.approve()
        try await waitUntil { !importer.running }
        #expect(importer.notice == nil)
        #expect(await spy.requests == 1)
        #expect(await spy.frameLabels == ["Recording 0010", "Recording 0007", "Recording 0006"])
        let result = try #require(importer.combinedEditor)
        let clip = try #require(result.suggestedClips.first, Comment(rawValue: importer.notice ?? "No proposal"))
        let details = try #require(result.suggestedCardDetails(clip))
        #expect(details.parts.count == 5)
        #expect(details.parts.compactMap(\.recording) == ["0010", "0010"])
        let after = try await JSONProjectStore().load(from: url)
        #expect(after.edits.clips.first?.parts?.count == 5)
        let clock = ProjectClock.build(after)
        #expect(clock.regions.map(\.label) == ["0007", "0010", "0006"])
        let partLabels = after.edits.clips.first?.playParts.compactMap { clock.region(of: $0.startWordId)?.label }
        #expect(partLabels == ["0010", "0007", "0007", "0010", "0007"])
        #expect(importer.budget?.cap == 1 && importer.budget?.spent == 0)
        #expect((importer.budget?.plannerSpent ?? 0) > 0)
        #expect(after.voiceLab.segments.isEmpty && after.voiceLab.videoAssets?.isEmpty == true)
        result.keep(clip.id)
        let kept = try await JSONProjectStore().load(from: url)
        #expect(kept.edits.clips.first?.selected == true)
    }

    @Test(.timeLimit(.minutes(3))) func zeroCardCapSavesProjectsWithoutSendingAMeteredPlan() async throws {
        let (app, importer, spy) = try await openThreeRecordings(connector: true)
        defer { cleanUp(app, importer) }
        #expect(app.set(ClipsMode.capKey, .number(0)))
        importer.start(app, mode: .bestVersions)
        try await waitUntil { importer.combinedEditor?.sendConfirmation.isPresented == true || !importer.running }
        importer.combinedEditor?.sendConfirmation.approve()
        try await waitUntil { !importer.running }
        try await verifySavedProjects(importer)
        let url = try #require(importer.combinedURL)
        let saved = try await JSONProjectStore().load(from: url)
        #expect(saved.edits.clips.isEmpty)
        #expect(await spy.requests == 0)
        #expect(importer.notice?.contains("card's AI cap") == true)
    }

    @Test(.timeLimit(.minutes(3))) func stopAtInlineApprovalKeepsEveryProjectWithoutSending() async throws {
        let (app, importer, spy) = try await openThreeRecordings(connector: true)
        defer { cleanUp(app, importer) }
        importer.start(app, mode: .bestVersions)
        try await waitUntil { importer.combinedEditor?.sendConfirmation.isPresented == true || !importer.running }
        let editor = try #require(importer.combinedEditor)
        try #require(editor.sendConfirmation.isPresented)
        importer.stop()
        try await waitUntil { !importer.running }
        #expect(!editor.sendConfirmation.isPresented)
        #expect(await spy.requests == 0)
        try await verifySavedProjects(importer)
        let url = try #require(importer.combinedURL)
        let saved = try await JSONProjectStore().load(from: url)
        #expect(saved.edits.clips.isEmpty)
        #expect(ProjectClock.build(saved).regions.count == 3)
        #expect(importer.budget?.spent == 0)
    }

    @Test(.timeLimit(.minutes(3))) func noConnectorOffersFreeCombinedProjectAndOneRecordingExplainsWhyNot() async throws {
        let (app, importer, spy) = try await openThreeRecordings(connector: false)
        defer { cleanUp(app, importer) }
        #expect(importer.combinedBlock(app, findClip: true) == "Choose an AI connector in Settings › AI.")
        let deselected = Array(importer.selected.dropFirst())
        for file in deselected { importer.toggle(file.id) }
        #expect(importer.combinedBlock(app, findClip: true) == "Select two or more recordings to make one clip from them.")
        for file in deselected { importer.toggle(file.id) }
        #expect(importer.combinedBlock(app, findClip: false) == nil)
        importer.start(app, mode: .combinedProject)
        try await waitUntil { !importer.running }
        try await verifySavedProjects(importer)
        let url = try #require(importer.combinedURL)
        let saved = try await JSONProjectStore().load(from: url)
        #expect(ProjectClock.build(saved).regions.map(\.label) == ["0010", "0007", "0006"])
        #expect(saved.edits.clips.isEmpty && importer.budget == nil)
        #expect(await spy.requests == 0)
    }

    @Test(.timeLimit(.minutes(3)), arguments: [false, true])
    func firstSaveReservesCardPathsAndReleasesFailures(failCombined: Bool) async throws {
        let (app, importer, _) = try await openThreeRecordings(connector: false)
        defer { cleanUp(app, importer) }
        let files = FileManager.default
        let aliasFolder = app.locations.root.deletingLastPathComponent().appendingPathComponent("finder-folder")
        var attempts: [URL] = []
        importer.writeFirstSnapshot = { [unowned importer] project, url in
            if let failed = attempts.first { #expect(!importer.owns(failed)) }
            else { try files.createSymbolicLink(at: aliasFolder, withDestinationURL: url.deletingLastPathComponent()) }
            attempts.append(url)
            let alias = aliasFolder.appendingPathComponent(url.lastPathComponent)
            let link = url.appendingPathExtension("link")
            try files.createSymbolicLink(atPath: link.path, withDestinationPath: url.lastPathComponent)
            #expect(!files.fileExists(atPath: url.path))
            #expect(importer.owns(url))
            #expect(importer.owns(alias))
            #expect(importer.owns(link))
            let volume = try url.deletingLastPathComponent().resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            let caseSensitive = try #require(volume.volumeSupportsCaseSensitiveNames as Bool?)
            let alternate = url.deletingPathExtension().appendingPathExtension("VOXCLIP")
            #expect(importer.owns(alternate) == !caseSensitive)
            if attempts.count == 1 || (failCombined && !project.media.additionalSources.isEmpty) {
                throw CocoaError(.fileWriteNoPermission)
            }
            let bytes = try await JSONProjectStore().saveSnapshot(project, to: url)
            #expect(importer.owns(link))
            return bytes
        }
        importer.start(app, mode: .combinedProject)
        await waitFor { importer.stage == .done }
        try #require(attempts.count == 4)
        #expect(importer.rows.count(where: { $0.url != nil }) == 2)
        #expect(importer.combinedURL == (failCombined ? nil : attempts.last))
        #expect(attempts.allSatisfy { !importer.owns($0) })
    }

    @Test(.timeLimit(.minutes(3)), arguments: [ClipsMode.pick, .claude])
    func cachedFolderRetakesFollowEachRecordingAcrossPrimaryChange(_ mode: ClipsMode) async throws {
        let (app, importer, spy) = try await openThreeRecordings(connector: true, withRetakes: true)
        defer { cleanUp(app, importer) }
        #expect(app.set(ClipsMode.key, .string(mode.rawValue)))
        importer.start(app, mode: .bestVersions)
        await waitFor { importer.combinedEditor?.sendConfirmation.isPresented == true || importer.stage == .done }
        let editor = try #require(importer.combinedEditor)
        try #require(editor.sendConfirmation.isPresented)
        let nativeURL = try #require(importer.combinedURL)
        let alias = nativeURL.deletingLastPathComponent().appendingPathComponent("finder-link.voxclip")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: nativeURL)
        let nativeShell = WorkspaceShell(app: app, cardImport: importer)
        let previous = VoxClipDocument(project: try #require(importer.rows.first?.model?.project), demo: true)
        await nativeShell.attachForTesting(previous, selection: .home)
        let previousEditor = try #require(nativeShell.editor)
        let volume = try nativeURL.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        let caseSensitive = try #require(volume.volumeSupportsCaseSensitiveNames as Bool?)
        let finderURL = caseSensitive ? nativeURL : nativeURL.deletingPathExtension().appendingPathExtension("VOXCLIP")
        let pending = try nativeDocument(at: finderURL)
        let anotherPending = try nativeDocument(at: alias)
        let openedBeforeApproval = await nativeShell.replaceProject(with: try nativeDocument(at: alias))
        defer { nativeShell.editor?.close() }
        #expect(!openedBeforeApproval)
        #expect(nativeShell.editor === previousEditor)
        #expect(nativeShell.notice == "This recording is still being worked on. Open it once the card finishes.")
        for row in importer.rows {
            let model = try #require(row.model)
            let label = ProjectClock.label(model.project.media.source)
            let ids = label == "0010" ? ["w22", "w23"] : label == "0006" ? ["w28", "w29"] : []
            #expect(model.project.edits.cutWordIds == ids)
            #expect(model.spokenRetakeReview?.commandCount == (mode == .pick && !ids.isEmpty ? 1 : nil))
        }
        #expect(Set(editor.project.edits.cutWordIds) == ["w22", "w23", "r3.w28", "r3.w29"])
        editor.sendConfirmation.approve()
        await waitFor { importer.stage == .done }
        #expect(await spy.requests == 1)
        let saved = try await JSONProjectStore().load(from: #require(importer.combinedURL))
        #expect(ProjectClock.label(saved.media.source) == "0007")
        #expect(Set(saved.edits.cutWordIds) == ["r2.w22", "r2.w23", "r3.w28", "r3.w29"])
        let combinedURL = try #require(importer.combinedURL)
        let row = try #require(importer.rows.first { $0.model?.project.edits.cutWordIds.isEmpty == false })
        let rowURL = try #require(row.url)
        let replacedURL = try #require(importer.rows.last { $0 !== row && $0.model?.project.edits.cutWordIds.isEmpty == false }?.url)
        importer.dismiss()
        #expect(!(await nativeShell.replaceProject(with: pending)))
        #expect(nativeShell.document === previous && nativeShell.editor === previousEditor && nativeShell.selection == .home)
        #expect(nativeShell.notice == "The project changed before it opened. Open it again to load the saved version.")
        let replacementShell = WorkspaceShell(app: app, cardImport: importer)
        let original = try Data(contentsOf: replacedURL)
        var changed = try JSONProjectStore.decode(original)
        changed.title = "Replacement with the same transcript"
        try JSONProjectStore.encode(changed).write(to: replacedURL, options: .atomic)
        let replacement = try nativeDocument(at: replacedURL)
        try #require(await replacementShell.replaceProject(with: replacement))
        await replacementShell.started?.value
        #expect(replacementShell.editor?.spokenRetakeReview?.commandCount == (mode == .pick ? 1 : nil))
        #expect(replacement.undoManager?.canUndo == false)
        replacementShell.editor?.close()
        try original.write(to: replacedURL, options: .atomic)
        for (url, count) in [(combinedURL, 2), (rowURL, 1), (replacedURL, 1)] {
            let shell = url == combinedURL ? nativeShell : WorkspaceShell(app: app, cardImport: importer)
            let data = try Data(contentsOf: url)
            let document = try nativeDocument(at: url == combinedURL ? finderURL : url)
            document.undoManager?.groupsByEvent = false
            try #require(await shell.replaceProject(with: document))
            await shell.started?.value
            let visible = try #require(shell.editor)
            defer { visible.close() }
            #expect(visible.spokenRetakeReview?.commandCount == (mode == .pick ? count : nil))
            try #require(document.undoManager?.undoActionName == "Cut spoken retakes")
            #expect(!document.isDocumentEdited)
            if url == combinedURL {
                #expect(!(await shell.replaceProject(with: anotherPending)))
                #expect(shell.editor === visible)
            }
            let cuts = visible.project.edits.cutWordIds
            document.undoManager?.undo()
            #expect(visible.project.edits.cutWordIds.isEmpty)
            #expect(document.isDocumentEdited)
            #expect(document.undoManager?.canUndo == false)
            document.undoManager?.redo()
            #expect(visible.project.edits.cutWordIds == cuts)
            #expect(!document.isDocumentEdited)
            if mode == .pick {
                document.undoManager?.beginUndoGrouping()
                var change = visible.project
                change.edits.cutWordIds.append("w1")
                visible.replace(change, name: "Cut another word")
                visible.undoSpokenRetakes()
                document.undoManager?.endUndoGrouping()
                #expect(Set(visible.project.edits.cutWordIds) == Set(cuts).union(["w1"]))
                #expect(visible.spokenRetakeUndoReason == "These cuts have already been undone.")
            }
            let reopened = try VoxClipDocument(data: data)
            reopened.fileURL = url
            await shell.attachForTesting(reopened)
            #expect(shell.editor?.spokenRetakeReview?.commandCount == (mode == .pick ? count : nil))
            #expect(reopened.undoManager?.canUndo == false)
            if mode == .pick {
                let reopenedEditor = try #require(shell.editor)
                #expect(reopenedEditor.spokenRetakeUndoReason == nil)
                reopenedEditor.undoSpokenRetakes()
                #expect(reopenedEditor.project.edits.cutWordIds.isEmpty)
                #expect(reopenedEditor.project.pendingSpokenRetakes == nil)
            }
            shell.editor?.close()
        }
    }

    @Test func rankingTextExcludesInteriorCutWords() async throws {
        let (app, importer, _) = try await openThreeRecordings(connector: false)
        defer { cleanUp(app, importer) }
        importer.start(app, mode: .combinedProject)
        try await waitUntil { !importer.running }
        let row = try #require(importer.rows.first)
        let model = try #require(row.model)
        var project = model.project
        let words = Array(try #require(project.transcript).words.filter { $0.kind == .word }.prefix(3))
        try #require(words.count == 3)
        project.edits.cutWordIds = [words[1].id]
        model.document.replaceProject(project)
        let clip = ClipRange(id: "ranking", startWordId: words[0].id, endWordId: words[2].id)
        #expect(importer.moment(clip, recording: row, model: model)?.text == "\(words[0].text) \(words[2].text)")
    }

    @Test(arguments: [false, true])
    func localFolderRetakesWaitForConfirmationAndDoNotRepeat(_ openInWorkspace: Bool) async throws {
        let (app, importer, _) = try await openThreeRecordings(connector: false, withRetakes: true)
        defer { cleanUp(app, importer) }
        #expect(app.set(ClipsMode.key, .string(ClipsMode.pick.rawValue)))
        importer.start(app, copyOnly: true)
        try await waitUntil { !importer.running }
        let row = try #require(importer.rows.first { $0.model.map { ProjectClock.label($0.project.media.source) == "0010" } == true })
        let shell = WorkspaceShell(app: app, cardImport: importer)
        defer { shell.editor?.close() }
        if openInWorkspace {
            let url = try #require(row.url)
            importer.dismiss()
            await shell.attachForTesting(try nativeDocument(at: url), preview: DemoPreviewEngine())
        }
        let model = try #require(openInWorkspace ? shell.editor : row.model)
        let transcript = try #require(RecordingTranscriptCache.read(model.project.media.source.contentKey, cache: app.locations.cache))
        let local = model.transcription
        local.readinessOverride = { _ in .ready }
        local.runOverride = { _ in throw CancellationError() }
        try #require(await local.startLocalForRecordingFolder())
        await model.workTask?.value
        #expect(model.project.transcript == nil && model.project.edits.cutWordIds.isEmpty)
        #expect(model.project.needsFirstTranscription)
        local.runOverride = { _ in transcript }
        try #require(await local.startLocalForRecordingFolder())
        await model.workTask?.value
        #expect(model.project.transcript == transcript)
        #expect(!model.project.needsFirstTranscription)
        #expect(model.project.edits.cutWordIds == ["w22", "w23"])
        #expect(model.spokenRetakeReview?.commandCount == 1)
        model.undoSpokenRetakes()
        var repeatTranscript = transcript
        repeatTranscript.words[0].text = "Second take."
        model.replaceTranscript(repeatTranscript)
        #expect(model.project.transcript == repeatTranscript)
        #expect(model.project.edits.cutWordIds.isEmpty && model.spokenRetakeReview == nil)
    }

    private func openThreeRecordings(connector: Bool, withRetakes: Bool = false) async throws -> (AppModel, CardImport, CardConnectorSpy) {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-card-\(UUID())", isDirectory: true)
        let folder = root.appendingPathComponent("Card")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let shared = try SharedResources.locate()
        let reference = try await JSONProjectStore().load(from: shared.root.appendingPathComponent("fixtures/recordings/reference-recordings.voxclip"))
        let primary = try #require(reference.transcript)
        let other = try #require(reference.media.spokenSources?.first?.transcript)
        let locations = DataLocations(environment: ["VOXCLIP_DATA_DIR": root.appendingPathComponent("Data").path])
        let takes = [("0010", "0010", other), ("0007", "0007", primary), ("0006", "0007", primary)]
        for (index, take) in takes.enumerated() {
            let (label, fixture, original) = take
            var transcript = original
            if withRetakes && label != "0007" {
                let count = transcript.words.count, start = transcript.durationSeconds
                let timingScale = (start - 1.1) / start
                for index in transcript.words.indices {
                    transcript.words[index].start *= timingScale
                    transcript.words[index].end *= timingScale
                }
                transcript.words[count - 1].text.removeLast()
                transcript.words += [TimedWord(id: "w\(count + 1)", text: "Cut", start: start, end: start + 0.2),
                                     TimedWord(id: "w\(count + 2)", text: "this.", start: start + 0.2, end: start + 0.4)]
                transcript.durationSeconds = start + 0.4
            }
            let url = folder.appendingPathComponent("recording-\(label).mp4")
            var media = try Data(contentsOf: shared.root.appendingPathComponent("fixtures/media/recording-\(fixture).mp4"))
            if label != fixture { media.append(contentsOf: [0, 0, 0, 8, 102, 114, 101, 101]) }
            try media.write(to: url)
            let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 60)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
            RecordingTranscriptCache.write(transcript, key: try JSONProjectStore.contentKey(for: url), cache: locations.cache)
        }
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: locations)
        let spy = CardConnectorSpy()
        app.connectorOverride = { _ in spy }
        app.providerKeyStoreOverride = CardTestKeys()
        app.voiceRecoveryForTests = { }
        #expect(app.set("update.autoCheck", .bool(false)))
        #expect(app.set("llm.connector", .string(connector ? "openai" : "")))
        #expect(app.set(ClipsMode.capKey, .number(1)))
        await app.start()
        let importer = CardImport(library: root.appendingPathComponent("Library"))
        importer.offer(folder)
        await waitFor { !importer.scanRunning }
        try #require(importer.selected.count == 3)
        return (app, importer, spy)
    }

    private func verifySavedProjects(_ importer: CardImport) async throws {
        let urls = importer.rows.compactMap(\.url)
        #expect(importer.copied == 3 && importer.transcribed == 3)
        try #require(urls.count == 3)
        for url in urls {
            let project = try await JSONProjectStore().load(from: url)
            #expect(project.transcript != nil)
            #expect(project.media.additionalSources.count == 2)
            #expect(project.edits.clips.isEmpty)
        }
    }

    private func cleanUp(_ app: AppModel, _ importer: CardImport) {
        importer.stop()
        importer.combinedEditor?.close()
        for row in importer.rows { row.model?.close() }
        try? FileManager.default.removeItem(at: app.locations.root.deletingLastPathComponent())
    }

    private func nativeDocument(at url: URL) throws -> VoxClipDocument {
        let document = VoxClipDocument()
        try document.read(from: url, ofType: "com.voxconvo.voxclip.project")
        document.fileURL = url
        return document
    }

    private func waitFor(_ condition: @escaping @MainActor () -> Bool) async {
        for await ready in Observations({ condition() }) where ready { return }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(condition())
    }

    @Test(.timeLimit(.minutes(3))) func copyOnlySavesOneProjectPerRecordingWithCompanionMedia() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-card-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("Card/DCIM", isDirectory: true)
        let library = root.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        let shared = try SharedResources.locate()
        for name in ["counter-1080p.mp4", "bars-1080p.mp4"] {
            try FileManager.default.copyItem(at: shared.root.appendingPathComponent("fixtures/media/\(name)"), to: card.appendingPathComponent(name))
        }
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.appendingPathComponent("Data").path]))
        app.providerKeyStoreOverride = CardTestKeys()
        app.voiceRecoveryForTests = { }
        #expect(app.set("update.autoCheck", .bool(false)))
        #expect(app.set("llm.connector", .string("codex")))
        #expect(app.set(ClipsMode.capKey, .number(1)))
        await app.start()
        let importer = CardImport(library: library)
        importer.offer(card.deletingLastPathComponent())
        for _ in 0..<200 where importer.scanRunning { try await Task.sleep(for: .milliseconds(25)) }
        #expect(importer.selected.count == 2)
        #expect(importer.blocked(app) == nil)
        let batch = CardImport(library: library)
        batch.offer(card.deletingLastPathComponent())
        for _ in 0..<200 where batch.scanRunning { try await Task.sleep(for: .milliseconds(25)) }
        batch.start(app)
        #expect(batch.budget?.cap == 1)
        batch.stop()
        for _ in 0..<200 where batch.running { try await Task.sleep(for: .milliseconds(25)) }
        importer.start(app, copyOnly: true)
        for _ in 0..<400 where importer.running { try await Task.sleep(for: .milliseconds(25)) }
        #expect(importer.stage == .done)
        #expect(importer.copied == 2)
        #expect(importer.transcribed == 0 && importer.budget == nil)
        let projects = importer.rows.compactMap(\.url)
        #expect(projects.count == 2)
        let cards = Set(importer.files.compactMap(\.fingerprint))
        for url in projects {
            let project = try await JSONProjectStore().load(from: url)
            let sources = [project.media.source] + project.media.additionalSources
            #expect(project.schemaVersion == 8)
            #expect(sources.count == 2)
            #expect(Set(sources.compactMap(\.recordingHash)) == cards)
            #expect(sources.allSatisfy { FileManager.default.fileExists(atPath: $0.absolutePath) })
        }
        importer.offer(card.deletingLastPathComponent())
        for _ in 0..<200 where importer.scanRunning { try await Task.sleep(for: .milliseconds(25)) }
        #expect(importer.files.count == 2 && importer.newFiles.isEmpty)
    }

    /// Dismissing a finished card closes its saved, idle editors and its combined editor, each removing only its own
    /// open-project entry, and lets go of them (memory Finding 5, review 2b B5): an editor still held elsewhere has let go
    /// of its cache lease. A window's editor on one of the same projects keeps its entry and its lease.
    @Test(.timeLimit(.minutes(3))) func dismissingTheCardClosesItsEditorsAndNotTheWindows() async throws {
        let (app, importer, _) = try await openThreeRecordings(connector: false)
        defer { cleanUp(app, importer) }
        importer.start(app, mode: .combinedProject)
        try await waitUntil { !importer.running }
        try #require(importer.rows.count == 3 && importer.rows.allSatisfy { $0.model != nil && $0.url != nil && !$0.saveFailed })
        let first = try #require(importer.rows[0].model), second = try #require(importer.rows[1].model)
        let combined = try #require(importer.combinedEditor)
        for editor in [first, second, combined] {
            #expect(editor.cacheLeaseKey != nil && app.openProjectKeys[editor.project.id] != nil, "a resolved card editor holds its media")
        }
        // The second recording's project, opened in the window: its own editor, started there.
        await app.shell.attachForTesting(try nativeDocument(at: try #require(importer.rows[1].url)), preview: DemoPreviewEngine())
        let window = try #require(app.shell.editor)
        try #require(window !== second && window.project.id == second.project.id)
        defer { window.close() }

        importer.dismiss()
        #expect(importer.combinedEditor == nil && importer.rows.isEmpty)
        for (name, editor) in [("first", first), ("second", second), ("combined", combined)] {
            #expect(editor.cacheLeaseKey == nil, "the card's \(name) editor was closed")
        }
        #expect(app.openProjectKeys[first.project.id] == nil && app.openProjectKeys[combined.project.id] == nil)
        #expect(app.openProjectKeys[second.project.id] == window.project.media.source.contentKey, "the window's entry stays")
        #expect(window.cacheLeaseKey != nil, "the window's editor is untouched")
    }

    /// Closing one editor of a project removes only that editor's entry in `openProjectKeys`; another editor of the same
    /// project keeps its own.
    @Test(.timeLimit(.minutes(3))) func closingOneEditorKeepsAnotherEditorsEntry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-card-close-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(settingsStore: RegressionSettingsStore(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.voiceRecoveryForTests = { }
        let project = try JSONProjectStore.decode(Data(contentsOf: SharedResources.locate().root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        await app.shell.attachForTesting(VoxClipDocument(project: project, demo: true), preview: DemoPreviewEngine())
        let window = try #require(app.shell.editor)
        defer { window.close() }
        let card = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        await card.start()
        #expect(app.openProjectKeys[project.id] == project.media.source.contentKey)
        #expect(CardImport.canLetGo(card, saved: true), "another editor of the project no longer keeps the card's")
        #expect(!CardImport.canLetGo(card, saved: false), "a project whose last save failed keeps its editor")
        card.exporting = true
        #expect(!CardImport.canLetGo(card, saved: true), "running work keeps it")
        card.exporting = false
        card.close()
        #expect(app.openProjectKeys[project.id] == project.media.source.contentKey, "the window's entry stays")
        window.close()
        #expect(app.openProjectKeys[project.id] == nil)
    }

    /// Dismissing, a new offer and a new import first save again what failed to save; while it still can't be saved the
    /// card stays, with its editors, and says why. Once the folder takes writes again, dismissing saves and lets go.
    @Test(.timeLimit(.minutes(3))) func aFailedSaveKeepsTheCardUntilItSaves() async throws {
        let (app, importer, _) = try await openThreeRecordings(connector: false)
        defer { cleanUp(app, importer) }
        importer.start(app, mode: .combinedProject)
        try await waitUntil { !importer.running }
        let combined = try #require(importer.combinedEditor), url = try #require(importer.combinedURL)
        let row = try #require(importer.rows.first), rowModel = try #require(row.model), rowURL = try #require(row.url)
        let folder = url.deletingLastPathComponent()
        try #require(rowURL.deletingLastPathComponent() == folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        func restyled(_ project: Project) -> Project {
            var project = project
            project.captions.styleId = project.captions.styleId == "off" ? "vox-bold" : "off"
            return project
        }
        let decision = restyled(combined.project), rowEdit = restyled(rowModel.project)
        combined.replace(decision, name: "Style")
        rowModel.replace(rowEdit, name: "Style")
        #expect(importer.notice == "Couldn't save the combined project." && row.saveFailed)

        let unsaved = "Couldn't save this card's projects. Your edits are still open. Check the folder and free space, then try again."
        importer.dismiss()
        #expect(importer.combinedEditor === combined && importer.rows.first === row && importer.rows.count == 3, "the card stays")
        #expect(importer.notice == unsaved)
        #expect(combined.cacheLeaseKey != nil && rowModel.cacheLeaseKey != nil, "nothing was closed")
        importer.offer(folder)
        #expect(importer.combinedEditor === combined && importer.notice == unsaved, "a new offer waits too")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        importer.dismiss()
        #expect(importer.combinedEditor == nil && importer.rows.isEmpty)
        #expect(try JSONProjectStore.decode(Data(contentsOf: url)).captions.styleId == decision.captions.styleId, "the decision was saved")
        #expect(try JSONProjectStore.decode(Data(contentsOf: rowURL)).captions.styleId == rowEdit.captions.styleId)
        #expect(combined.cacheLeaseKey == nil && rowModel.cacheLeaseKey == nil)
    }

    @Test func previewsTranscribeOneAtATimeOnMacsWith16GBOrLess() {
        #expect(CardImport.previewLanes(physicalMemory: 8 << 30) == 1)
        #expect(CardImport.previewLanes(physicalMemory: 16 << 30) == 1)
        #expect(CardImport.previewLanes(physicalMemory: 18 << 30) == 2)
        #expect(CardImport.previewLanes(physicalMemory: 64 << 30) == 2)
    }

    /// The real preview loop: with the first preview held, at most one runs at once on a 16 GB Mac and two on a larger
    /// one, whatever the mix of recordings with and without proxies; when it is let go, the rest run and finish.
    @Test(arguments: [(UInt64(16) << 30, 1), (UInt64(32) << 30, 2)])
    func previewsRunOneLaneAtATime(_ memory: UInt64, _ lanes: Int) async throws {
        @MainActor final class Counts { var running = 0, peak = 0, started = 0, finished = 0; var hold: CheckedContinuation<Void, Never>?; var held = false }
        let counts = Counts()
        func job(_ first: Bool) -> @MainActor @Sendable () async -> Transcript? {
            {
                counts.started += 1; counts.running += 1; counts.peak = max(counts.peak, counts.running)
                if first { await withCheckedContinuation { counts.hold = $0; counts.held = true } } else { await Task.yield() }
                counts.running -= 1; counts.finished += 1
                return nil
            }
        }
        // Recordings 1 and 4 have no proxy, so no preview.
        let jobs: [(@MainActor @Sendable () async -> Transcript?)?] = [job(true), nil, job(false), job(false), nil, job(false), job(false)]
        let tasks = CardImport.schedulePreviews(jobs, physicalMemory: memory)
        #expect(tasks.keys.sorted() == [0, 2, 3, 5, 6])
        try await waitUntil { counts.held }
        for _ in 0..<50 { await Task.yield() }
        #expect(counts.peak == lanes, "\(counts.peak) previews at once with \(lanes) lane(s)")
        #expect(counts.started == (lanes == 1 ? 1 : 3), "while the first is held only the other lane moves: \(counts.started) started")
        counts.hold?.resume()
        for task in tasks.values { _ = await task.value }
        #expect(counts.finished == 5 && counts.peak == lanes)
    }
}
#endif
