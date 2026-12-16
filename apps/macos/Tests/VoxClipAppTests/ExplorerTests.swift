#if DEBUG
import AppKit
import SwiftUI
import Testing
@testable import VoxClipCore
@testable import VoxClip

@MainActor private final class RelinkPreview: PreviewEngine {
    let events = AsyncStream<PreviewEvent> { _ in }
    private(set) var isPlaying = false
    let editedTime = 0.0
    private(set) var installedTimeline: RenderTimeline?
    private(set) var installedRecordings: [RenderRecording]?
    var recordings: [URL] { installedRecordings?.map(\.url) ?? [] }
    private(set) var playCount = 0
    var beforeNextLoad: (() async throws -> Void)?
    var afterNextInstall: (() async -> Void)?

    func load(_ request: RenderRequest) async throws {
        let beforeLoad = beforeNextLoad
        beforeNextLoad = nil
        let afterInstall = afterNextInstall
        afterNextInstall = nil
        try await beforeLoad?()
        try Task.checkCancellation()
        installedTimeline = request.timeline
        installedRecordings = request.recordings
        await afterInstall?()
    }
    func update(_ request: RenderRequest) async throws { try await load(request) }
    func seek(to editedTime: Double, exact: Bool) async throws {}
    func play() { playCount += 1; isPlaying = true }
    func pause() { isPlaying = false }
    func close() { installedTimeline = nil; installedRecordings = nil; isPlaying = false }
}

@Suite("Explorer", .serialized, .offlineFixtures)
@MainActor struct ExplorerTests {
    @Test func bestRecordingShortcutStartsBestVersions() async throws {
        let (_, editor) = try await openRecordingReference()
        defer { editor.close() }
        #expect(editor.app.set("llm.connector", .string("codex")))
        editor.app.connectorConsentOverride = { _, _, _ in false }
        editor.app.connectorOverride = { _ in ConsentFixtureConnector(id: .codex, readiness: .cliMissing) }
        editor.requestBestRecordingVersions()
        #expect(editor.lastFindRequest?.compareVersions == true)
        await editor.findTask?.value
    }

    @Test func recordingShortcutsMakeTheFivePartReferenceClipAndUndoExactly() async throws {
        let (shell, editor) = try await openRecordingReference()
        defer { editor.close() }
        let primary = try #require(editor.recordingRegions.first)
        let alternate = try #require(editor.recordingRegions.dropFirst().first)
        #expect(primary.label == "0007" && alternate.label == "0010")
        var actions = 0
        func perform(_ action: () -> Void) {
            actions += 1
            action()
        }
        func edit(_ name: String, action: () -> Void) throws {
            try checkRecordingEdit(editor, name) { perform(action) }
        }

        try edit("Start from recording") { editor.startFromRecording(primary) }
        #expect(editor.announcements.contains("Clip 1 made from 0007, 2 parts, 1 restart left out"))
        #expect(editor.transcriptRecordingScope == .playOrder)
        #expect(shell.outlineEntries.count == 2)
        let opening = try #require(editor.recordingLineWithVersions(at: "w1"))
        perform { editor.showRecordingLineVersions(opening) }
        #expect(editor.recordingOpenLineID == opening.id)
        let beforeAudition = try ProjectJSON.encode(editor.project)
        perform { editor.playRecordingLineVersion(opening, key: alternate.key) }
        #expect(try ProjectJSON.encode(editor.project) == beforeAudition)
        try edit("Use version") { editor.useRecordingLineVersion(opening, key: alternate.key) }
        #expect(editor.announcements.contains("Line 1 now uses 0010's version · part 1 split"))
        perform { editor.otherRecordingLinesExpanded = true }
        let solo = try #require(editor.otherRecordingLines.first { $0.startWordId == "r2.w18" })
        #expect(editor.recordingPlacement(solo) == "w23")
        let beforeInsertAudition = try ProjectJSON.encode(editor.project)
        perform { editor.playRecordingLineThere(solo) }
        #expect(try ProjectJSON.encode(editor.project) == beforeInsertAudition)
        try edit("Add part") { editor.insertRecordingLine(solo) }
        #expect(editor.announcements.contains("Part 4 added from 0010, after “…my personal time tracker”"))
        #expect(editor.activeClip?.playParts.map { [$0.startWordId, $0.endWordId] } == [
            ["r2.w1", "r2.w11"], ["w8", "w13"], ["w18", "w23"], ["r2.w18", "r2.w21"], ["w24", "w27"]
        ])
        #expect(shell.outlineEntries.count == 5 && actions == 7)
    }

    @Test func puttingBackTheLeftOutRestartJoinsBothPartsInOneUndoStep() async throws {
        let (_, editor) = try await openRecordingReference()
        defer { editor.close() }
        let primary = try #require(editor.recordingRegions.first)
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping(); editor.startFromRecording(primary); undo.endUndoGrouping()
        let restart = try #require(editor.recordingOmittedLines.first)
        #expect(restart.id == "w14")
        try checkRecordingEdit(editor, "Add part") { editor.putBackRecordingLine(restart) }
        #expect(editor.announcements.contains("Restart put back in Clip 1."))
        #expect(editor.activeClip?.playParts.count == 1 && editor.recordingOmittedLines.isEmpty)
    }

    @Test func auditionsPlayAnAlternateAndAnUninsertedLineWithoutEditing() async throws {
        let (_, editor) = try await openRecordingReference(withMedia: true)
        defer { editor.close() }
        let primary = try #require(editor.recordingRegions.first)
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping(); editor.startFromRecording(primary); undo.endUndoGrouping()
        let before = editor.project
        let opening = try #require(editor.recordingLineWithVersions(at: "w1"))
        let alternate = try #require(opening.alternatives.first)
        editor.playRecordingLineVersion(opening, key: alternate.key)
        try #require(editor.recordingAuditionTask != nil)
        await editor.recordingAuditionTask?.value
        #expect(editor.preview.isPlaying && editor.recordingAuditionEnd != nil)
        editor.stopRecordingAudition(restore: false)

        let solo = try #require(editor.otherRecordingLines.first { $0.startWordId == "r2.w18" })
        editor.playRecordingLineThere(solo)
        try #require(editor.recordingAuditionTask != nil)
        await editor.recordingAuditionTask?.value
        #expect(editor.preview.isPlaying && editor.recordingAuditionEnd != nil)
        #expect(editor.project == before)
    }

    @Test func timelineVersionsRevealPlayOrderFromARecordingChip() async throws {
        let (_, editor) = try await openRecordingReference()
        defer { editor.close() }
        let primary = try #require(editor.recordingRegions.first)
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping(); editor.startFromRecording(primary); undo.endUndoGrouping()
        let word = try #require(editor.words.first { $0.id == "w1" })
        editor.chooseRecordingTranscript(.recording(primary.key))
        editor.sourceTime = (word.start + word.end) / 2
        let canvas = TimelineCanvasView(model: editor)
        let line = try #require(AppDelegate.recordingLine(for: editor, responder: canvas))
        editor.showRecordingLineVersions(line)
        #expect(editor.transcriptRecordingScope == .playOrder)
        #expect(editor.recordingOpenLineID == line.id)
    }

    private func openRecordingReference(withMedia: Bool = false) async throws -> (WorkspaceShell, EditorModel) {
        let (shell, editor) = try await open(projectID: UUID().uuidString.lowercased())
        let fixtures = try SharedResources.locate().root.appendingPathComponent("fixtures")
        let url = fixtures.appendingPathComponent("recordings/reference-recordings.voxclip")
        var project = try JSONProjectStore.decode(Data(contentsOf: url))
        if withMedia {
            let primary = fixtures.appendingPathComponent("media/recording-0007.mp4")
            let other = fixtures.appendingPathComponent("media/recording-0010.mp4")
            project.media.source.absolutePath = primary.path
            project.media.source.contentKey = try await Task.detached { try JSONProjectStore.contentKey(for: primary) }.value
            project.media.source.sizeBytes = Int64(try #require(primary.resourceValues(forKeys: [.fileSizeKey]).fileSize))
            project.media.additionalSources[0].absolutePath = other.path
            project.media.additionalSources[0].contentKey = try JSONProjectStore.contentKey(for: other)
            let resources = try other.resourceValues(forKeys: [.fileSizeKey])
            let size = try #require(resources.fileSize)
            project.media.additionalSources[0].sizeBytes = Int64(size)
            project.media.spokenSources?[0].sourceKey = project.media.additionalSources[0].contentKey
        }
        project.id = editor.project.id
        project.edits.clips = []
        project.edits.activeClipId = nil
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping(); editor.replace(project, name: "Set up recordings"); undo.endUndoGrouping()
        undo.removeAllActions()
        return (shell, editor)
    }

    private func checkRecordingEdit(_ editor: EditorModel, _ name: String, action: () -> Void) throws {
        let undo = try #require(editor.undoManager)
        let before = try ProjectJSON.encode(editor.project), steps = editor.undoSteps
        undo.beginUndoGrouping(); action(); undo.endUndoGrouping()
        let after = try ProjectJSON.encode(editor.project)
        #expect(after != before && undo.undoActionName == name && editor.undoSteps == steps + 1)
        undo.undo(); #expect(try ProjectJSON.encode(editor.project) == before)
        undo.redo(); #expect(try ProjectJSON.encode(editor.project) == after)
    }

    @Test func recordingPartsFollowPlayOrderAndUndoExactly() async throws {
        let (shell, editor) = try await open(projectID: UUID().uuidString.lowercased())
        defer { editor.close() }
        let fixture = try SharedResources.locate().root.appendingPathComponent("fixtures/recordings/two-recordings.voxclip")
        var project = try JSONProjectStore.decode(Data(contentsOf: fixture))
        project.id = editor.project.id
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping(); editor.replace(project, name: "Set up recordings"); undo.endUndoGrouping()
        shell.choose(.clip("clip-main"))
        #expect(shell.outlineEntries.map(\.partID) == ["first", "second"])
        #expect(shell.outlineEntries.first?.words.lowerBound == editor.index("r2.w1"))
        let before = try ProjectJSON.encode(editor.project)
        undo.beginUndoGrouping(); editor.moveStoryPart("first", to: 1); undo.endUndoGrouping()
        #expect(shell.outlineEntries.map(\.partID) == ["second", "first"])
        #expect(undo.undoActionName == "Move part")
        let after = try ProjectJSON.encode(editor.project)
        undo.undo()
        #expect(try ProjectJSON.encode(editor.project) == before)
        undo.redo()
        #expect(try ProjectJSON.encode(editor.project) == after)
    }

    @Test func addingRemovingAndUsingARecordingVersionUndoExactly() async throws {
        let (shell, editor) = try await open(projectID: UUID().uuidString.lowercased())
        defer { editor.close() }
        let fixture = try SharedResources.locate().root.appendingPathComponent("fixtures/recordings/reference-recordings.voxclip")
        var project = try JSONProjectStore.decode(Data(contentsOf: fixture))
        project.id = editor.project.id
        let clip = ClipRange(id: "recording-story", startWordId: "w1", endWordId: "w13", parts: [
            .init(id: "opening", startWordId: "w1", endWordId: "w7"),
            .init(id: "notes", startWordId: "w8", endWordId: "w13")
        ])
        project.edits.clips = [clip]
        project.edits.activeClipId = clip.id
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping(); editor.replace(project, name: "Set up recordings"); undo.endUndoGrouping()
        shell.choose(.clip(clip.id))
        undo.removeAllActions()

        func checkEdit(_ name: String, action: () -> Void) throws {
            let before = try ProjectJSON.encode(editor.project), steps = editor.undoSteps
            undo.beginUndoGrouping(); action(); undo.endUndoGrouping()
            let after = try ProjectJSON.encode(editor.project)
            #expect(after != before && undo.undoActionName == name && editor.undoSteps == steps + 1)
            undo.undo(); #expect(try ProjectJSON.encode(editor.project) == before)
            undo.redo(); #expect(try ProjectJSON.encode(editor.project) == after)
        }

        let other = try #require(editor.recordingRegions.dropFirst().first)
        editor.pickPart(from: other)
        editor.selectedWordIDs = ["r2.w12", "r2.w13"]
        try checkEdit("Add part") { editor.addSelectionAsStoryPart() }
        let added = try #require(editor.activeClip?.playParts.last)
        #expect(added.startWordId == "r2.w12")
        try checkEdit("Remove part") { editor.removeStoryPart(added.id) }
        let opening = try #require(editor.activeClip?.playParts.first)
        let version = try #require(editor.recordingVersions(of: opening).first)
        try checkEdit("Use version") { editor.useRecordingVersion(version, partID: opening.id) }
        #expect(editor.activeClip?.playParts.first?.startWordId.hasPrefix("r2.") == true)
    }

    @Test(arguments: ["missing", "relative", "beside primary"]) func replacedRecordingUsesTheOriginalOrOffersLocate(location: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let oldDirectory = directory.appendingPathComponent("old", isDirectory: true)
        try FileManager.default.createDirectory(at: oldDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = oldDirectory.appendingPathComponent("0010.mp4")
        let relative = directory.appendingPathComponent("relative.mp4")
        let sibling = directory.appendingPathComponent(old.lastPathComponent)
        let replacement = location == "relative" ? relative : sibling
        let bytes = Data("original".utf8)
        try bytes.write(to: old)
        let key = try JSONProjectStore.contentKey(for: old)
        try Data("replaced".utf8).write(to: old, options: .atomic)
        try Data("replaced".utf8).write(to: relative)
        let relocated = location != "missing"
        if relocated { try bytes.write(to: replacement) }

        let root = try SharedResources.locate().root
        let fixture = root.appendingPathComponent("fixtures/recordings/reference-recordings.voxclip")
        var project = try JSONProjectStore.decode(Data(contentsOf: fixture))
        project.id = UUID().uuidString.lowercased()
        project.media.source.absolutePath = directory.appendingPathComponent("0007.mp4").path
        project.media.source.relativePath = nil
        project.media.additionalSources[0].absolutePath = old.path
        project.media.additionalSources[0].relativePath = relative.lastPathComponent
        project.media.additionalSources[0].contentKey = key
        project.media.additionalSources[0].sizeBytes = Int64(bytes.count)
        project.media.spokenSources?[0].sourceKey = key
        project = try await withOriginalPrimary(project)
        let (_, editor) = try await open(demo: false, project: project, projectURL: directory.appendingPathComponent("story.voxclip"))
        defer { editor.close() }
        let region = try #require(editor.recordingRegions.first { $0.key == key })
        #expect((editor.recordingLocateDisabledReason(region) == nil) == !relocated)
        #expect(editor.verifiedRecordingFiles.first { $0.key == key }?.url.path == (relocated ? replacement.path : nil))
        if relocated {
            #expect(editor.recordingMissingReason(region) == nil)
            #expect(editor.recordingURL(editor.project.media.additionalSources[0]).path == replacement.path)
            let request = try await editor.renderRequest(target: .fullEdit)
            #expect(request.recordings.first { $0.key == key }?.url.path == replacement.path)
        } else {
            #expect(editor.recordingIsMissing(key))
            #expect(editor.recordingMissingReason(region) == "0010 changed on disk. Locate the original to use its words.")
            await #expect(throws: VoxClipError.recordingMissing("0010")) { try await editor.renderRequest(target: .fullEdit) }
            #expect(await !editor.relinkRecording(region, to: old))
            #expect(editor.recordingImportError == "Choose the original file for 0010. Your edits are safe.")
            let undo = try #require(editor.undoManager)
            let edits = editor.project.edits
            let chosen = directory.appendingPathComponent("original.mp4")
            try bytes.write(to: chosen)
            undo.beginUndoGrouping()
            #expect(await editor.relinkRecording(region, to: chosen))
            undo.endUndoGrouping()
            #expect(editor.project.edits == edits)
            #expect(editor.recordingMissingReason(region) == nil)
            #expect(editor.recordingLocateDisabledReason(region) == "The original recording is available.")
            let request = try await editor.renderRequest(target: .fullEdit)
            #expect(request.recordings.first { $0.key == key }?.url.path == chosen.path)
            try Data("replaced".utf8).write(to: chosen, options: .atomic)
            await editor.refreshRecordingMedia()
            #expect(editor.recordingIsMissing(key))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func recordingRefreshReusesIdentityUntilFileMetadataChanges(changeSize: Bool, changePrimary: Bool) async throws {
        let (directory, companionURL, project) = try await recordingRefreshFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let reference = changePrimary ? project.media.source : project.media.additionalSources[0]
        let url = changePrimary ? URL(fileURLWithPath: reference.absolutePath) : companionURL
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        let (_, editor) = try await open(demo: false, project: project, projectURL: directory.appendingPathComponent("story.voxclip"))
        defer { editor.close() }
        let key = reference.contentKey
        let region = try #require(editor.recordingRegions.first { $0.key == key })
        let initial = await editor.refreshRecordingMedia()
        #expect(initial[key]?.url == url)
        let reused = await editor.refreshRecordingMedia { _, _ in .changed }
        #expect(reused[key]?.url == url)

        try Data(repeating: 0, count: Int(reference.sizeBytes) + (changeSize ? 1 : 0)).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: changeSize ? modified : modified.addingTimeInterval(2)], ofItemAtPath: url.path)
        await editor.refreshRecordingMedia()
        #expect(editor.recordingMissingReason(region) == "\(region.label) changed on disk. Locate the original to use its words.")
        #expect(editor.recordingLocateDisabledReason(region) == nil)
    }

    @Test(arguments: ["Play", "Export", "Make it postable", "Rewrite"], [false, true])
    func changedRecordingHoldsOnlyDependentActions(action: String, changePrimary: Bool) async throws {
        let (directory, companionURL, fixture) = try await recordingRefreshFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = fixture
        let primaryURL = URL(fileURLWithPath: project.media.source.absolutePath)
        let url = changePrimary ? primaryURL : companionURL
        let original = try Data(contentsOf: url)
        let primary = ClipRange(id: "primary", startWordId: "w1", endWordId: "w7")
        let companion = ClipRange(id: "companion", startWordId: "r2.w1", endWordId: "r2.w7")
        let held = changePrimary ? primary : companion
        let available = changePrimary ? companion : primary
        project.edits.clips = [primary, companion]
        let preview = RelinkPreview()
        let (shell, editor) = try await open(demo: false, project: project,
            projectURL: directory.appendingPathComponent("story.voxclip"), preview: preview)
        defer { editor.close() }
        shell.choose(.clip(held.id))
        await editor.waitForPendingPreviewForAudit()
        let label = changePrimary ? "0007" : "0010"
        let region = try #require(editor.recordingRegions.first { $0.label == label })
        let reason = "\(label) changed on disk. Locate the original to use its words."
        try #require(preview.recordings.contains(url))
        try #require(editor.canExport && editor.canMakeItPostable(held.id))
        let text = TranscriptNSTextView(usingTextLayoutManager: true)
        text.model = editor
        let playItem = NSMenuItem(title: "Play from here", action: NSSelectorFromString("playHere"), keyEquivalent: "")
        let playRow = MakeItRow(id: "decision", text: "Play", play: 0)

        try Data("replacement".utf8).write(to: url, options: .atomic)
        await editor.refreshRecordingMedia()
        try #require(editor.recordingMissingReason(region) == reason)
        #expect(editor.recordingLocateDisabledReason(region) == nil)
        #expect(editor.capabilities.edit)
        switch action {
        case "Play":
            let calls = preview.playCount
            for key in [" ", "l", "p"] { editor.transport(key) }
            editor.transport(" ", shift: true)
            editor.makeItPlay(playRow)
            #expect(!text.accessiblePlay())
            #expect(!text.validateUserInterfaceItem(playItem))
            #expect(playItem.toolTip == reason)
            #expect(preview.playCount == calls)
            await editor.waitForPendingPreviewForAudit()
            #expect(editor.previewError == reason)
            shell.choose(.clip(available.id))
            await editor.waitForPendingPreviewForAudit()
            #expect(editor.playbackRecordingHold == nil)
            editor.transport(" ")
            #expect(preview.playCount == calls + 1)
            shell.choose(.clip(held.id))
            await editor.waitForPendingPreviewForAudit()
        case "Export":
            #expect(!editor.canExport)
            #expect(editor.exportUnavailable == reason)
            #expect(shell.canExportExplorerClip(available.id))
            #expect(!shell.canExportExplorerClip(held.id))
            let request = try await editor.renderRequest(target: .clip(available.id))
            #expect(request.recordings.map(\.url) == [changePrimary ? companionURL : primaryURL])
            await #expect(throws: VoxClipError.recordingMissing(label)) { try await editor.renderRequest(target: .clip(held.id)) }
        case "Make it postable":
            #expect(!editor.canMakeItPostable(held.id))
            #expect(editor.canMakeItPostable(available.id))
            #expect(editor.makeItRecordingReason(held.id) == reason)
            editor.makeItPostable(held.id)
            #expect(editor.makeIt.run(for: held.id) == nil)
        default:
            #expect(editor.recordingVoiceReason(for: .clip(held.id)) == reason)
        }

        let located = directory.appendingPathComponent("original-\(label).mp4")
        try original.write(to: located)
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping()
        let didLocate = await editor.relinkRecording(region, to: located)
        undo.endUndoGrouping()
        try #require(didLocate)
        if changePrimary {
            #expect(editor.project.media.source.absolutePath == located.path)
            #expect(editor.project.media.additionalSources == project.media.additionalSources)
            #expect(editor.project.media.spokenSources == project.media.spokenSources)
        }
        await editor.waitForPendingPreviewForAudit()
        #expect(preview.recordings.contains(located))
        #expect(editor.previewError == nil)
        if action == "Play" {
            #expect(text.validateUserInterfaceItem(playItem))
            #expect(playItem.toolTip == nil)
        }
        let calls = preview.playCount
        editor.transport(" ")
        #expect(preview.playCount == calls + 1)
        #expect(editor.canExport && editor.canMakeItPostable(held.id))
        if changePrimary { #expect(editor.recordingVoiceReason(for: .clip(held.id)) == nil) }
        else { #expect(editor.recordingVoiceReason(for: .clip(held.id))?.contains("Open 0010") == true) }
    }

    private enum PrimaryLocateCompanions: CaseIterable { case none, listed, spoken }

    @Test(arguments: PrimaryLocateCompanions.allCases)
    private func primaryLocateOnlyOffersDifferentMediaForSingleRecording(companions: PrimaryLocateCompanions) async throws {
        let (directory, _, fixture) = try await recordingRefreshFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = fixture
        if companions != .spoken { project.media.spokenSources = nil }
        if companions == .none { project.media.additionalSources = [] }
        let (_, editor) = try await open(demo: false, project: project, projectURL: directory.appendingPathComponent("story.voxclip"))
        defer { editor.close() }
        let primaryURL = URL(fileURLWithPath: project.media.source.absolutePath)
        try Data("replacement".utf8).write(to: primaryURL, options: .atomic)
        let resolutions = await editor.refreshRecordingMedia()
        if companions == .none {
            #expect(resolutions.isEmpty)
            #expect(!editor.recordingIsMissing(project.media.source.contentKey))
        }
        let replacement = directory.appendingPathComponent("different.mp4")
        try Data("different media".utf8).write(to: replacement)
        let probe = MediaProbeResult(durationSeconds: project.media.source.durationSeconds, isPlayable: true)
        await editor.prepareMediaRelink(url: replacement, probe: probe)
        #expect((editor.mediaRelinkCandidate != nil) == (companions == .none))
        #expect(editor.project.media == project.media)
        if companions != .none {
            #expect(editor.recordingImportError == "Choose the original file for 0007. Your edits are safe.")
        }
    }

    @Test(arguments: [false, true]) func failedPreviewBindHoldsThePrimaryScope(replaced: Bool) async throws {
        let (directory, companionURL, fixture) = try await recordingRefreshFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let primaryURL = URL(fileURLWithPath: fixture.media.source.absolutePath)
        let primary = ClipRange(id: "primary", startWordId: "w1", endWordId: "w7")
        let companion = ClipRange(id: "companion", startWordId: "r2.w1", endWordId: "r2.w7")
        var project = fixture
        project.edits.clips = [primary, companion]
        let preview = RelinkPreview()
        let projectURL = directory.appendingPathComponent("story.voxclip")
        let (shell, editor) = try await open(demo: false, project: project, projectURL: projectURL, preview: preview)
        defer { editor.close() }
        shell.choose(.clip(primary.id))
        await editor.waitForPendingPreviewForAudit()
        try #require(preview.recordings == [primaryURL])

        preview.beforeNextLoad = {
            try #require(!editor.recordingIsMissing(project.media.source.contentKey))
            if replaced { try Data("replacement".utf8).write(to: primaryURL, options: .atomic) }
            else { try FileManager.default.removeItem(at: primaryURL) }
            throw VoxClipError.exportFailed("Could not bind recording")
        }
        await editor.updatePreview(load: false)

        let reason = replaced ? "0007 changed on disk. Locate the original to use its words."
            : "0007 is missing. Locate it to use its words."
        #expect(preview.recordings == [primaryURL])
        #expect(editor.playbackRecordingHold == reason)
        #expect(editor.capabilities.edit)
        let canExport = editor.canExport
        #expect(!canExport)
        editor.transport(" ")
        #expect(preview.playCount == 0)

        shell.choose(.clip(companion.id))
        await editor.waitForPendingPreviewForAudit()
        #expect(preview.recordings == [companionURL])
        #expect(editor.playbackRecordingHold == nil)
        editor.transport(" ")
        #expect(preview.playCount == 1)
    }

    @Test func restoringPrimaryAtSamePathRebindsBeforePlayback() async throws {
        let (directory, companionURL, project) = try await recordingRefreshFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let primaryURL = URL(fileURLWithPath: project.media.source.absolutePath)
        let preview = RelinkPreview()
        let projectURL = directory.appendingPathComponent("story.voxclip")
        let (_, editor) = try await open(demo: false, project: project, projectURL: projectURL, preview: preview)
        defer { preview.beforeNextLoad = nil; editor.close() }
        await editor.reloadPreview()
        let originalBindings = [primaryURL, companionURL]
        try #require(preview.recordings == originalBindings)

        let parkedPrimary = directory.appendingPathComponent("parked-primary.mp4")
        try FileManager.default.moveItem(at: primaryURL, to: parkedPrimary)
        await editor.refreshRecordingMedia()
        await editor.waitForPendingPreviewForAudit()
        try #require(editor.playbackRecordingHold != nil)
        try #require(preview.recordings == originalBindings)

        try FileManager.default.moveItem(at: parkedPrimary, to: primaryURL)
        preview.beforeNextLoad = {
            #expect(editor.recordingRenderReason() == nil)
            #expect(editor.playbackRecordingHold != nil)
            editor.transport(" ")
            #expect(preview.playCount == 0)
        }
        await editor.refreshRecordingMedia()
        await editor.waitForPendingPreviewForAudit()

        #expect(preview.beforeNextLoad == nil)
        #expect(editor.playbackRecordingHold == nil)
        editor.transport(" ")
        #expect(preview.playCount == 1)
    }

    @Test(arguments: [false, true]) func retriesRecoveryAfterUnchangedRecordingRefresh(retryFails: Bool) async throws {
        let (directory, companionURL, project) = try await recordingRefreshFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let primaryURL = URL(fileURLWithPath: project.media.source.absolutePath)
        let expectedBindings = [primaryURL, companionURL]
        let preview = RelinkPreview()
        let projectURL = directory.appendingPathComponent("story.voxclip")
        let (_, editor) = try await open(demo: false, project: project, projectURL: projectURL, preview: preview)
        defer { preview.beforeNextLoad = nil; editor.close() }
        await editor.reloadPreview()
        try #require(preview.recordings == expectedBindings)

        let parkedPrimary = directory.appendingPathComponent("parked-primary.mp4")
        try FileManager.default.moveItem(at: primaryURL, to: parkedPrimary)
        await editor.refreshRecordingMedia()
        await editor.waitForPendingPreviewForAudit()
        try #require(editor.playbackRecordingHold != nil)
        try FileManager.default.moveItem(at: parkedPrimary, to: primaryURL)

        let (started, signal) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        preview.beforeNextLoad = {
            try FileManager.default.moveItem(at: primaryURL, to: parkedPrimary)
            signal.yield(())
            for await _ in release { break }
            throw VoxClipError.exportFailed("Could not bind recording")
        }
        let recovery = Task {
            await editor.refreshRecordingMedia()
            await editor.waitForPendingPreviewForAudit()
            signal.finish()
        }
        var events = started.makeAsyncIterator()
        let startedBind = await events.next()
        try #require(startedBind != nil)
        try FileManager.default.moveItem(at: parkedPrimary, to: primaryURL)
        let refreshed = await editor.refreshRecordingMedia()
        let primaryKey = project.media.source.contentKey
        #expect(refreshed[primaryKey] == .found(primaryURL))
        #expect(editor.playbackRecordingHold != nil)

        preview.beforeNextLoad = {
            #expect(editor.playbackRecordingHold != nil)
            editor.transport(" ")
            #expect(preview.playCount == 0)
            if retryFails { throw VoxClipError.exportFailed("Could not bind recording") }
        }
        resume.yield(())
        await recovery.value

        #expect(preview.beforeNextLoad == nil)
        #expect(preview.recordings == expectedBindings)
        let isHeld = editor.playbackRecordingHold != nil
        #expect(isHeld == retryFails)
        editor.transport(" ")
        let expectedPlayCount = retryFails ? 0 : 1
        #expect(preview.playCount == expectedPlayCount)
    }

    @Test func chatEffectPlaybackDoesNotSeekOrPlayUntilLocate() async throws {
        let (url, shell, editor, preview) = try await openRecordingActionFixture()
        defer { editor.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        shell.choose(.clip("companion"))
        await editor.waitForPendingPreviewForAudit()
        let word = try #require(editor.words.first { $0.id == "r2.w1" })
        let effect = ClipEffect(id: "fx-companion-title", clipId: "companion", kind: .title,
                                start: word.start, end: max(word.end, word.start + 0.5), text: "Companion", position: .top)
        let before = editor.project
        let after = try ClipEffects.adding([effect], to: before)
        let change = try #require(try AgentTurns.change(from: before, to: after, id: "chg-companion-effect", label: "Overlay text", undoName: "Add title"))
        let turn = AgentTurn(
            id: "turn-companion-effect",
            createdAt: Date(timeIntervalSince1970: 0),
            request: .init(text: "Add a title", context: [.init(kind: .clip, clipId: "companion")]),
            connector: "claude-code",
            model: "fixture",
            summary: "Added title.",
            state: .pending,
            changes: [change])
        let project = try AgentTurns.record(turn, in: after, threadId: "thread-companion")
        editor.undoManager?.beginUndoGrouping()
        editor.replace(project, name: "Propose companion title", fromAgentChat: true)
        editor.undoManager?.endUndoGrouping()
        let card = try #require(editor.agentChat.effectCards(for: turn).first)

        let region = try await holdCompanionRecording(url, editor: editor)
        #expect(editor.playbackRecordingHold == editor.recordingMissingReason(region))
        let plays = preview.playCount
        editor.previewStop = 1
        editor.agentChat.playEffect(card, in: shell)
        await Task.yield()
        #expect(preview.playCount == plays && editor.previewStop == 1)

        try await locateOriginalRecording(url, region: region, editor: editor)
        try #require(editor.playbackRecordingHold == nil)
        let restoredPlays = preview.playCount
        editor.agentChat.playEffect(card, in: shell)
        #expect(await TestDeadline.until { preview.playCount == restoredPlays + 1 })
    }

    @Test func heldRewriteAsDoesNotKeepTheSuggestionOrSwitchTabs() async throws {
        let (url, shell, editor, _) = try await openRecordingActionFixture(suggested: true)
        defer { editor.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        shell.choose(.clip("primary"))
        let region = try await holdCompanionRecording(url, editor: editor)
        try #require(shell.canRewriteExplorerClip("primary") && editor.isSuggestion("companion"))
        #expect(editor.storyRewriteReason(for: .clip("companion")) == editor.recordingMissingReason(region))
        #expect(!shell.canRewriteExplorerClip("companion"))
        editor.selectedWordIDs = ["w2"]
        let tone = RewriteStripItem(id: "short", title: "Short", instruction: "Make it shorter", detail: "", kind: .tone)
        let before = editor.project
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping()
        shell.rewriteExplorerClip("companion", as: tone)
        undo.endUndoGrouping()
        #expect(editor.project == before && editor.isSuggestion("companion"))
        #expect(shell.tabs.active == .clip("primary") && editor.selectedWordIDs == ["w2"])
        #expect(editor.rewriteOpenTask == nil)

        try await locateOriginalRecording(url, region: region, editor: editor)
        #expect(editor.recordingVoiceReason(for: .clip("companion"))?.contains("Open 0010 on its own") == true)
    }

    @Test func heldToneReplanningPreservesTheRunButAsSaidStillUndoes() async throws {
        let (url, shell, editor, _) = try await openRecordingActionFixture()
        defer { editor.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        shell.choose(.clip("companion"))
        let word = try #require(editor.words.first { $0.id == "r2.w1" })
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping()
        let applied = editor.apply([.correct(id: word.id, text: "Reworded")], name: "Reword")
        undo.endUndoGrouping()
        try #require(applied)
        let run = MakeItRun(clipID: "companion", cap: nil)
        run.phase = .ready
        run.rows = [.init(id: EditorModel.makeItToneRowID, text: "Tone", change: .tone), .init(id: "rewrite-1", text: "Reworded")]
        run.inverses["rewrite-1"] = .edits([.correct(id: word.id, text: word.text)])
        run.openChoice = EditorModel.makeItToneRowID
        editor.makeIt.insert(run)
        let region = try await holdCompanionRecording(url, editor: editor)
        #expect(editor.makeItRecordingReason(run.clipID) == editor.recordingMissingReason(region))
        let before = editor.project
        editor.makeItChooseTone("punchy-reel", run: run)
        #expect(editor.project == before && editor.makeIt.run(for: run.clipID) === run)
        #expect(run.openChoice == EditorModel.makeItToneRowID && !run.rows[1].undone && editor.makeIt.toneOverride == nil)

        editor.makeItChooseTone(EditorModel.makeItAsSaidID, run: run)
        #expect(run.rows[1].undone && editor.makeIt.run(for: run.clipID) === run)
        try await locateOriginalRecording(url, region: region, editor: editor)
        #expect(editor.canMakeItPostable(run.clipID))
    }

    @Test func toneReplanningPreflightsTheCompanionPartRestoredByUndo() async throws {
        let (url, shell, editor, _) = try await openRecordingActionFixture()
        defer { editor.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        shell.choose(.clip("primary"))
        let primary = try #require(editor.activeClip?.playParts.first)
        let companion = ClipPart(id: "second", startWordId: "r2.w1", endWordId: "r2.w7")
        let word = try #require(editor.words.first { $0.id == "w1" })
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping()
        let applied = editor.apply([.correct(id: word.id, text: "Reworded")], name: "Reword")
        undo.endUndoGrouping()
        try #require(applied)

        let run = MakeItRun(clipID: "primary", cap: nil)
        run.phase = .ready
        run.rows = [.init(id: EditorModel.makeItToneRowID, text: "Tone", change: .tone),
                    .init(id: "trim", text: "Trimmed the story"), .init(id: "rewrite-1", text: "Reworded")]
        run.inverses["trim"] = .edits([.setClipParts(id: run.clipID, parts: [primary, companion], kind: .story)])
        run.inverses["rewrite-1"] = .edits([.correct(id: word.id, text: word.text)])
        run.openChoice = EditorModel.makeItToneRowID
        editor.makeIt.insert(run)
        let heldRegion = try await holdCompanionRecording(url, editor: editor)
        try #require(editor.canMakeItPostable(run.clipID))
        let availability = editor.makeItToneReplanAvailability(run)
        #expect(!availability.enabled)
        #expect(availability.recordingReason == editor.recordingMissingReason(heldRegion))

        let before = editor.project
        let undoSteps = editor.undoSteps
        editor.makeItChooseTone("punchy-reel", run: run)
        #expect(editor.project == before)
        #expect(editor.makeIt.run(for: run.clipID) === run)
        #expect(editor.undoSteps == undoSteps)
        #expect(run.openChoice == EditorModel.makeItToneRowID)
        #expect(editor.makeIt.toneOverride == nil)

        editor.makeItChooseTone(EditorModel.makeItAsSaidID, run: run)
        #expect(run.rows[2].undone)
        #expect(editor.activeClip?.playParts == [primary])
    }

    @Test func playPauseMenuCanStopAnAuditionWhileStoryPlaybackIsHeld() async throws {
        let (url, shell, editor, preview) = try await openRecordingActionFixture()
        defer { editor.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let controller = MainWindowController(shell: shell)
        defer { controller.window?.close() }
        shell.app.shell = shell
        let delegate = AppDelegate(model: shell.app)
        delegate.commandWindowForTesting = controller.window
        let action = NSSelectorFromString("performEditorCommand:")
        let item = NSMenuItem(title: "Play/Pause", action: action, keyEquivalent: " ")
        item.keyEquivalentModifierMask = []
        item.tag = 21

        shell.choose(.clip("companion"))
        _ = try await holdCompanionRecording(url, editor: editor)
        #expect(!delegate.validateMenuItem(item))
        #expect(item.toolTip == editor.playbackRecordingHold)
        let alternate = editor.project.scoped(to: "primary")
        editor.auditionRecordingWords(from: "w1", to: "w7", in: alternate)
        let audition = try #require(editor.recordingAuditionTask)
        await audition.value
        try #require(preview.isPlaying)
        try #require(editor.playbackRecordingHold != nil)

        #expect(delegate.validateMenuItem(item))
        #expect(item.toolTip == nil)
        _ = delegate.perform(action, with: item)
        #expect(!preview.isPlaying)
        #expect(editor.recordingAuditionEnd == nil)
        #expect(!delegate.validateMenuItem(item))
    }

    @Test(arguments: [false, true])
    func exportHistoryDoesNotOpenAJobForAHeldTarget(retry: Bool) async throws {
        let (url, shell, editor, _) = try await openRecordingActionFixture()
        let directory = url.deletingLastPathComponent()
        defer { editor.close(); try? FileManager.default.removeItem(at: directory) }
        shell.choose(.clip("primary"))
        let region = try await holdCompanionRecording(url, editor: editor)
        try #require(editor.canExport)
        let record = ExportRecord(projectID: editor.project.id, targetID: "companion", exportedAt: Date(),
            planFingerprint: "earlier", styleId: editor.project.captions.styleId, aspect: .square,
            outputPath: directory.appendingPathComponent("clip.mp4").path, failed: retry, retryFolder: directory.path)
        let row = try #require(ExportsListModel(project: editor.project, records: [record]).rows.first)
        try #require(row.targetExists)
        #expect(!editor.canPresentExport(row, retry: retry))
        let aspect = editor.project.export.aspect
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping()
        editor.presentExport(row, retry: retry)
        undo.endUndoGrouping()
        #expect(!editor.exportJob.isOpen && editor.project.export.aspect == aspect)
        editor.finishExportJob()

        try await locateOriginalRecording(url, region: region, editor: editor)
        #expect(editor.canPresentExport(row, retry: retry))
        undo.beginUndoGrouping()
        editor.presentExport(row, retry: retry)
        undo.endUndoGrouping()
        #expect(editor.exportJob.isOpen && editor.exportJob.requestedIDs == ["companion"])
        #expect(editor.project.export.aspect == .square && editor.exportJob.folderOverride?.path == directory.path)
    }

    private func openRecordingActionFixture(suggested: Bool = false) async throws -> (URL, WorkspaceShell, EditorModel, RelinkPreview) {
        let (directory, url, fixture) = try await recordingRefreshFixture()
        var project = fixture
        project.edits.clips = [
            ClipRange(id: "primary", startWordId: "w1", endWordId: "w7"),
            ClipRange(id: "companion", startWordId: "r2.w1", endWordId: "r2.w7", origin: suggested ? .ai : .manual, selected: !suggested)
        ]
        let preview = RelinkPreview()
        let (shell, editor) = try await open(demo: false, project: project,
            projectURL: directory.appendingPathComponent("story.voxclip"), preview: preview)
        return (url, shell, editor, preview)
    }

    private func holdCompanionRecording(_ url: URL, editor: EditorModel) async throws -> ProjectClock.Region {
        try Data("replacement".utf8).write(to: url, options: .atomic)
        await editor.refreshRecordingMedia(usingLatest: true)
        let region = try #require(editor.recordingRegions.first { $0.label == "0010" })
        try #require(editor.recordingMissingReason(region) == "0010 changed on disk. Locate the original to use its words.")
        return region
    }

    private func locateOriginalRecording(_ url: URL, region: ProjectClock.Region, editor: EditorModel) async throws {
        try Data("original".utf8).write(to: url, options: .atomic)
        let located = await editor.relinkRecording(region, to: url)
        try #require(located)
        await editor.waitForPendingPreviewForAudit()
    }

    @Test func batchMakeItPostableSkipsTheSuggestionThatCannotRender() async throws {
        let (directory, url, fixture) = try await recordingRefreshFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = fixture
        let primary = ClipRange(id: "primary", startWordId: "w1", endWordId: "w7", origin: .ai, selected: false)
        let companion = ClipRange(id: "companion", startWordId: "r2.w1", endWordId: "r2.w7", origin: .ai, selected: false)
        project.edits.clips = [companion, primary]
        let (_, editor) = try await open(demo: false, project: project, projectURL: directory.appendingPathComponent("story.voxclip"))
        defer { editor.close() }
        try #require(Set(editor.makeTopEligibleClips.map(\.id)) == [primary.id, companion.id])

        try Data("replacement".utf8).write(to: url, options: .atomic)
        await editor.refreshRecordingMedia()

        #expect(editor.makeTopEligibleClips.map(\.id) == [primary.id])
        #expect(editor.makeTopRecordingReason == nil)
        editor.makeTopPostable(3, budget: nil, only: [companion.id])
        #expect(editor.makeIt.run(for: companion.id) == nil)
        #expect(editor.makeIt.running.isEmpty)
    }

    @Test func invalidatingAnInstalledItemBeforeItsUpdateReturnsHoldsPlay() async throws {
        let (url, shell, editor, preview) = try await openRecordingActionFixture()
        defer { editor.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        shell.choose(.clip("primary"))
        await editor.waitForPendingPreviewForAudit()
        try #require(!preview.recordings.contains(url))

        let installed = AsyncStream<Void>.makeStream()
        let finishSeek = AsyncStream<Void>.makeStream()
        defer { finishSeek.continuation.finish() }
        preview.afterNextInstall = {
            installed.continuation.finish()
            for await _ in finishSeek.stream { break }
        }
        shell.choose(.clip("companion"))
        for await _ in installed.stream { break }
        try #require(preview.recordings.contains(url))

        let region = try await holdCompanionRecording(url, editor: editor)
        let finishReplacement = AsyncStream<Void>.makeStream()
        defer { finishReplacement.continuation.finish() }
        preview.beforeNextLoad = { for await _ in finishReplacement.stream { break } }
        shell.choose(.clip("primary"))
        finishSeek.continuation.finish()

        #expect(editor.playbackRecordingHold == editor.recordingMissingReason(region))
        let plays = preview.playCount
        editor.transport(" ")
        #expect(preview.playCount == plays)

        finishReplacement.continuation.finish()
        await editor.waitForPendingPreviewForAudit()
        #expect(!preview.recordings.contains(url))
        #expect(editor.playbackRecordingHold == nil)
        let reboundPlays = preview.playCount
        editor.transport(" ")
        #expect(preview.playCount == reboundPlays + 1)
    }

    @Test func anInstalledPrimaryItemDoesNotHoldPlayForThePreviousCompanion() async throws {
        let (url, shell, editor, preview) = try await openRecordingActionFixture()
        defer { editor.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        shell.choose(.clip("companion"))
        await editor.waitForPendingPreviewForAudit()
        try #require(preview.recordings.contains(url))

        let installed = AsyncStream<Void>.makeStream()
        let finishSeek = AsyncStream<Void>.makeStream()
        defer { finishSeek.continuation.finish() }
        preview.afterNextInstall = {
            installed.continuation.finish()
            for await _ in finishSeek.stream { break }
        }
        shell.choose(.clip("primary"))
        for await _ in installed.stream { break }
        try #require(!preview.recordings.contains(url))

        _ = try await holdCompanionRecording(url, editor: editor)
        #expect(editor.playbackRecordingHold == nil)
        let plays = preview.playCount
        editor.transport(" ")
        #expect(preview.playCount == plays + 1)
    }

    @Test func switchingScopeDuringVerificationHoldsTheStillBoundRecording() async throws {
        let (directory, url, fixture) = try await recordingRefreshFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = fixture
        let primary = ClipRange(id: "primary", startWordId: "w1", endWordId: "w7")
        let companion = ClipRange(id: "companion", startWordId: "r2.w1", endWordId: "r2.w7")
        project.edits.clips = [primary, companion]
        let preview = RelinkPreview()
        let (shell, editor) = try await open(demo: false, project: project,
            projectURL: directory.appendingPathComponent("story.voxclip"), preview: preview)
        defer { editor.close() }
        shell.choose(.clip(companion.id))
        await editor.waitForPendingPreviewForAudit()
        try #require(preview.recordings.contains(url))
        let region = try #require(editor.recordingRegions.first { $0.label == "0010" })

        try Data("replacement".utf8).write(to: url, options: .atomic)
        let verification = AsyncStream<Void>.makeStream()
        let finishVerification = DispatchSemaphore(value: 0)
        let refresh = Task {
            await editor.refreshRecordingMedia { candidate, reference in
                verification.continuation.yield(())
                _ = finishVerification.wait(timeout: .now() + 5)
                return JSONProjectStore.recordingIdentity(at: candidate, matching: reference)
            }
        }
        for await _ in verification.stream { break }
        shell.choose(.clip(primary.id))
        editor.cancelPendingPreviewUpdate()
        await editor.waitForPendingPreviewForAudit()
        #expect(preview.recordings.contains(url))
        #expect(editor.recordingMissingReason(region) == nil)
        let finishBinding = AsyncStream<Void>.makeStream()
        defer { finishBinding.continuation.finish() }
        preview.beforeNextLoad = { for await _ in finishBinding.stream { break } }
        verification.continuation.finish()
        finishVerification.signal()
        await refresh.value

        try #require(editor.recordingMissingReason(region) != nil && editor.recordingRenderReason() == nil)
        try #require(preview.recordings.contains(url))
        #expect(editor.playbackRecordingHold == editor.recordingMissingReason(region))
        let plays = preview.playCount
        editor.transport(" ")
        #expect(preview.playCount == plays)

        finishBinding.continuation.finish()
        await editor.waitForPendingPreviewForAudit()
        #expect(!preview.recordings.contains(url) && editor.playbackRecordingHold == nil)
        let reboundPlays = preview.playCount
        editor.transport(" ")
        #expect(preview.playCount == reboundPlays + 1)
    }

    @Test(arguments: [false, true])
    func previewDoesNotUseSupersededRecordingVerification(newerFinishesFirst: Bool) async throws {
        let (url, shell, editor, preview) = try await openRecordingActionFixture()
        defer { editor.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        shell.choose(.clip("companion"))
        editor.cancelPendingPreviewUpdate()
        await editor.waitForPendingPreviewForAudit()
        preview.close()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: url.path)

        let olderReady = AsyncStream<Void>.makeStream()
        let newerReady = AsyncStream<Void>.makeStream()
        let finishOlder = DispatchSemaphore(value: 0)
        let finishNewer = DispatchSemaphore(value: 0)
        defer { finishOlder.signal(); finishNewer.signal() }
        let older = Task {
            defer { olderReady.continuation.finish() }
            return try await editor.renderRequest { candidate, reference in
                let resolution = JSONProjectStore.recordingIdentity(at: candidate, matching: reference)
                olderReady.continuation.yield()
                finishOlder.wait()
                return resolution
            }
        }
        var olderStart = olderReady.stream.makeAsyncIterator()
        try #require(await olderStart.next() != nil)
        let olderCheck = try #require(editor.recordingMediaCheck)
        try Data("replacement".utf8).write(to: url, options: .atomic)

        let newer = Task {
            defer { newerReady.continuation.finish() }
            return await editor.refreshRecordingMedia { candidate, reference in
                let resolution = JSONProjectStore.recordingIdentity(at: candidate, matching: reference)
                newerReady.continuation.yield()
                finishNewer.wait()
                return resolution
            }
        }
        var newerStart = newerReady.stream.makeAsyncIterator()
        try #require(await newerStart.next() != nil)
        if newerFinishesFirst {
            finishNewer.signal()
            _ = await newer.value
            finishOlder.signal()
        } else {
            finishOlder.signal()
            _ = await olderCheck.value
            finishNewer.signal()
            _ = await newer.value
        }

        var missingLabel: String?
        do { _ = try await older.value } catch VoxClipError.recordingMissing(let label) { missingLabel = label }
        #expect(missingLabel == "0010")
        #expect(editor.playbackRecordingHold == "0010 changed on disk. Locate the original to use its words.")
    }

    @Test(arguments: [false, true])
    func matchingFallbackPathRebindsPlaybackBeforeItCanStart(requiresManualReload: Bool) async throws {
        let (directory, saved, fixture) = try await recordingRefreshFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fallback = directory.appendingPathComponent("fallback-0010.mp4")
        var project = fixture
        project.media.additionalSources[0].relativePath = fallback.lastPathComponent
        let preview = RelinkPreview()
        let (_, editor) = try await open(demo: false, project: project,
            projectURL: directory.appendingPathComponent("story.voxclip"), preview: preview)
        defer { preview.beforeNextLoad = nil; editor.close() }
        await editor.reloadPreview()
        try #require(preview.recordings.contains(saved))

        try FileManager.default.copyItem(at: saved, to: fallback)
        try Data("replacement".utf8).write(to: saved, options: .atomic)
        if requiresManualReload {
            preview.beforeNextLoad = {
                preview.beforeNextLoad = { throw CocoaError(.fileReadCorruptFile) }
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        await editor.refreshRecordingMedia()
        let calls = preview.playCount
        editor.transport(" ")
        #expect(preview.playCount == calls)
        #expect(editor.playbackRecordingHold != nil)
        await editor.waitForPendingPreviewForAudit()
        if requiresManualReload {
            try #require(editor.previewError != nil)
            #expect(editor.playbackRecordingHold == editor.previewError)
            editor.transport(" ")
            #expect(preview.playCount == calls)
            await editor.reloadPreview()
        }
        #expect(editor.playbackRecordingHold == nil)
        #expect(preview.recordings.contains(fallback))
        #expect(!preview.recordings.contains(saved))
        editor.transport(" ")
        #expect(preview.playCount == calls + 1)
    }

    @Test func locatingOriginalAtItsSavedPathSupersedesAnOlderCheck() async throws {
        let (directory, url, project) = try await recordingRefreshFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let projectURL = directory.appendingPathComponent("story.voxclip")
        let key = project.media.additionalSources[0].contentKey
        try Data("replaced".utf8).write(to: url)
        let (_, editor) = try await open(demo: false, project: project, projectURL: projectURL)
        defer { editor.close() }
        let region = try #require(editor.recordingRegions.first { $0.key == key })
        let inputs = editor.recordingMediaInputs
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: url.path)
        let (checked, signal) = AsyncStream<Void>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        let older = Task {
            await editor.refreshRecordingMedia { candidate, reference in
                let resolution = JSONProjectStore.recordingIdentity(at: candidate, matching: reference)
                if candidate.path == url.path {
                    signal.yield()
                    resume.wait()
                }
                return resolution
            }
        }
        for await _ in checked { break }
        try Data("original".utf8).write(to: url)
        #expect(await editor.relinkRecording(region, to: url))
        #expect(editor.recordingMediaInputs == inputs)
        resume.signal()
        let stale = await older.value
        #expect(stale[key] == .changed)
        #expect(editor.recordingMissingReason(region) == nil)
    }

    @Test func locatingOriginalAtItsSavedPathKeepsPreviewBoundAfterStaleFailure() async throws {
        let (directory, url, project) = try await recordingRefreshFixture()
        defer { try? FileManager.default.removeItem(at: directory) }
        let preview = RelinkPreview()
        let projectURL = directory.appendingPathComponent("story.voxclip")
        let (_, editor) = try await open(demo: false, project: project, projectURL: projectURL, preview: preview)
        defer { editor.close() }
        let key = project.media.additionalSources[0].contentKey
        let region = try #require(editor.recordingRegions.first { $0.key == key })
        await editor.reloadPreview()
        try #require(preview.recordings.contains(url))

        let (checked, signal) = AsyncStream<String>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        preview.beforeNextLoad = {
            try Data("replacement".utf8).write(to: url, options: .atomic)
            do {
                _ = try await editor.renderRequest()
            } catch VoxClipError.recordingMissing(let label) {
                signal.yield(label)
                for await _ in release { break }
                throw VoxClipError.recordingMissing(label)
            }
        }
        let stalePreview = Task {
            defer { signal.finish() }
            await editor.reloadPreview()
        }
        var result = checked.makeAsyncIterator()
        try #require(await result.next() == "0010")

        let beforeLocate = editor.project
        try Data("original".utf8).write(to: url, options: .atomic)
        try #require(await editor.relinkRecording(region, to: url))
        #expect(editor.project == beforeLocate)
        resume.finish()
        await stalePreview.value
        await editor.waitForPendingPreviewForAudit()
        #expect(preview.recordings.contains(url))
    }

    private func withOriginalPrimary(_ project: Project) async throws -> Project {
        let source = try SharedResources.locate().root.appendingPathComponent("fixtures/media/recording-0007.mp4")
        let target = URL(fileURLWithPath: project.media.source.absolutePath)
        let (key, size) = try await Task.detached {
            try FileManager.default.copyItem(at: source, to: target)
            let size = try #require(target.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            return (try JSONProjectStore.contentKey(for: target), Int64(size))
        }.value
        var result = project
        result.media.source.contentKey = key
        result.media.source.sizeBytes = size
        return result
    }

    private func recordingRefreshFixture() async throws -> (URL, URL, Project) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("0010.mp4")
        let bytes = Data("original".utf8)
        try bytes.write(to: url)
        let root = try SharedResources.locate().root
        let fixture = root.appendingPathComponent("fixtures/recordings/reference-recordings.voxclip")
        var project = try JSONProjectStore.decode(Data(contentsOf: fixture))
        project.id = UUID().uuidString.lowercased()
        project.media.source.absolutePath = directory.appendingPathComponent("0007.mp4").path
        project.media.source.relativePath = nil
        project.media.additionalSources[0].absolutePath = url.path
        project.media.additionalSources[0].relativePath = JSONProjectStore.relativePath(source: url, projectURL: directory.appendingPathComponent("story.voxclip"))
        project.media.additionalSources[0].contentKey = try await Task.detached { try JSONProjectStore.contentKey(for: url) }.value
        project.media.additionalSources[0].sizeBytes = Int64(bytes.count)
        project.media.spokenSources?[0].sourceKey = project.media.additionalSources[0].contentKey
        return (directory, url, try await withOriginalPrimary(project))
    }

    @Test func addingCachedRecordingNeedsOneUndoAndNeverStartsTranscription() async throws {
        let root = try SharedResources.locate().root
        let primary = root.appendingPathComponent("fixtures/media/recording-0007.mp4")
        let movie = root.appendingPathComponent("fixtures/media/recording-0010.mp4")
        let key = try JSONProjectStore.contentKey(for: movie)
        let fixture = root.appendingPathComponent("fixtures/recordings/reference-recordings.voxclip")
        var project = try JSONProjectStore.decode(Data(contentsOf: fixture))
        let transcript = try #require(project.media.spokenSources?.first?.transcript)
        project.media.source.absolutePath = primary.path
        project.media.source.contentKey = try JSONProjectStore.contentKey(for: primary)
        let resources = try primary.resourceValues(forKeys: [.fileSizeKey])
        project.media.source.sizeBytes = Int64(try #require(resources.fileSize))
        project.schemaVersion = 6
        project.media.spokenSources = nil
        project.media.additionalSources = []
        let (_, editor) = try await open(projectID: UUID().uuidString.lowercased(), project: project)
        defer { editor.close() }
        RecordingTranscriptCache.write(transcript, key: key, cache: editor.app.locations.cache)
        let undo = try #require(editor.undoManager)
        let before = try ProjectJSON.encode(editor.project)
        undo.beginUndoGrouping()
        editor.addRecording(at: movie)
        try #require(editor.recordingImportTask != nil)
        await editor.recordingImportTask?.value
        undo.endUndoGrouping()
        #expect(editor.pendingRecording == nil && editor.recordingImportError == nil)
        #expect(editor.project.media.spokenSources?.first?.transcript == transcript)
        #expect(undo.undoActionName == "Add recording" && editor.undoSteps == 1)
        let after = try ProjectJSON.encode(editor.project)
        let gain = try #require(editor.project.media.spokenSources?.first?.gainDb)
        #expect(gain != 0)
        undo.undo(); #expect(try ProjectJSON.encode(editor.project) == before)
        #expect(RecordingTranscriptCache.read(key, cache: editor.app.locations.cache, recent: []) == transcript)
        undo.redo(); #expect(try ProjectJSON.encode(editor.project) == after)
        let region = try #require(editor.recordingRegions.last)
        undo.beginUndoGrouping(); editor.resetRecordingLevel(region); undo.endUndoGrouping()
        #expect(editor.project.media.spokenSources?.first?.gainDb == 0)
        undo.undo(); #expect(try ProjectJSON.encode(editor.project) == after)
    }

    private func open(demo: Bool = true, story: Bool = false, projectID: String? = nil, project initialProject: Project? = nil,
                      projectURL: URL? = nil, preview: (any PreviewEngine)? = nil) async throws -> (WorkspaceShell, EditorModel) {
        _ = NSApplication.shared
        let shell = WorkspaceShell(app: AppModel(settingsStore: RegressionSettingsStore()))
        var project: Project
        if let initialProject {
            project = initialProject
        } else {
            let shared = try SharedResources.locate()
            let base = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
            project = try story ? DebugCreativeProposals.suggestedStory(from: base) : DebugExplorer.fiveQuestions(from: base)
        }
        if let projectID { project.id = projectID }
        let document = VoxClipDocument(project: project, demo: demo)
        if let projectURL { document.fileURL = projectURL }
        await shell.attachForTesting(document, selection: .fullTake, preview: preview)
        let editor = try #require(shell.editor)
        editor.mediaResolved = true
        editor.refresh()
        let undo = try #require(editor.document.undoManager)
        undo.groupsByEvent = false
        editor.undoManager = undo
        return (shell, editor)
    }

    @Test func suggestedStoryShowsItsOwnPartsAndSeparatesMissingMaterialFromTheReason() async throws {
        let (_, editor) = try await open(story: true)
        defer { editor.close() }
        let clip = try #require(editor.suggestedClips.first { $0.id == DebugCreativeProposals.suggestedID })
        let details = try #require(editor.suggestedCardDetails(clip))
        #expect(details.badge == "Story · 3 parts")
        #expect(details.parts.map(\.start) == [editor.words[29].start, editor.words[9].start, editor.words[0].start])
        #expect(details.reason == "The outcome first, then the steps that led to it.")
        #expect(details.missing == "Not in this take: You don't say “set me free”.")
    }

    @Test func headlessDebugChecksUseTheProductionOutlineAndMetrics() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let checks = DebugExplorer.explorerChecks(shell: shell)
        #expect(checks.count == 6)
        #expect(checks.allSatisfy { $0.passed })
    }

    @Test func storyOutlineFollowsPlayOrderAndPartEditsUndo() async throws {
        let (shell, editor) = try await open(projectID: UUID().uuidString.lowercased())
        defer { editor.close() }
        let parts = [ClipPart(id: "late", startWordId: "w12", endWordId: "w14"),
                     ClipPart(id: "early", startWordId: "w2", endWordId: "w4")]
        var project = editor.project
        try project.applyEditing(.addClip(ClipRange(id: "story", startWordId: "w2", endWordId: "w14", parts: parts, kind: .story)))
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping(); editor.replace(project, name: "Set up story"); undo.endUndoGrouping()
        shell.choose(.clip("story"))
        #expect(shell.outlineEntries.map(\.words) == [11..<14, 1..<4])
        #expect(shell.outlineEntries.allSatisfy { $0.time.contains("–") })
        undo.beginUndoGrouping(); editor.moveStoryPart("late", to: 1); undo.endUndoGrouping()
        #expect(shell.outlineEntries.map(\.words) == [1..<4, 11..<14])
        #expect(editor.lastAnnouncement == "Part 1 moved to 2 of 2")
        #expect(undo.undoActionName == "Move part")
        undo.undo()
        #expect(shell.outlineEntries.map(\.words) == [11..<14, 1..<4])

        editor.selectedStoryPartID = "late"
        editor.select("w13")
        #expect(editor.timelineTrimBounds == 11...13 && editor.timelineTrimTitle == "Trim part 1")
        undo.beginUndoGrouping(); editor.setClipEdge(start: true); undo.endUndoGrouping()
        #expect(editor.activeClip?.playParts.first?.startWordId == "w13")
        #expect(undo.undoActionName == "Trim part")

        #expect(editor.addStoryPartReason == "Select words outside the clip's parts to add them.")
        editor.select("w7")
        undo.beginUndoGrouping(); editor.addSelectionAsStoryPart(); undo.endUndoGrouping()
        #expect(editor.activeClip?.playParts.map(\.startWordId) == ["w13", "w2", "w7"])
        #expect(undo.undoActionName == "Add part")
        let added = try #require(editor.activeClip?.playParts.last?.id)
        undo.beginUndoGrouping(); editor.removeStoryPart(added); undo.endUndoGrouping()
        #expect(editor.activeClip?.playParts.count == 2)
        #expect(undo.undoActionName == "Remove part")

        undo.beginUndoGrouping(); editor.makeClipsOfStoryParts(parts.map(\.id)); undo.endUndoGrouping()
        let ordinary = Array(editor.project.edits.clips.suffix(2))
        #expect(ordinary.allSatisfy { $0.parts == nil })
        #expect(ordinary.map(\.startWordId) == ["w13", "w2"])
        #expect(undo.undoActionName == "Make clips of parts")
    }

    @Test(arguments: ["selected", "focused", "hovered", "idle", "suggested", "suggestedIdle"], [176.0, 196.0, 200.0, 224.0])
    func clipRowActionsReplaceDurationOnSelectedHoveredOrFocusedRows(_ state: String, width: Double) async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let suggested = state.hasPrefix("suggested")
        var clip = try #require(suggested ? editor.suggestedClips.first : editor.keptClips.first)
        clip.title = "A long clip title that must truncate before the trailing row actions"
        if state == "selected" || state == "suggested" { shell.choose(.clip(clip.id)) }
        let row = NSHostingView(rootView: ClipRow(shell: shell, editor: editor, clip: clip, suggested: suggested,
                                                selectedFocused: state == "focused", hovering: state == "hovered").frame(width: width))
        row.frame = NSRect(x: 0, y: 0, width: width, height: 28)
        row.layoutSubtreeIfNeeded()
        let markers = DebugRightColumn.markers(in: row)
        let showsActions = state != "idle" && state != "suggestedIdle"
        #expect((markers["explorer.clipActions"] != nil) == showsActions)
        #expect((markers["explorer.clipDuration"] != nil) == !showsActions)
        #expect(row.fittingSize.height == 28)
        if let actions = markers["explorer.clipActions"] {
            #expect(actions.minX >= 0 && actions.maxX <= width)
            let title = try #require(markers["explorer.clipTitle"])
            #expect(title.width > 0 && title.maxX <= actions.minX)
            #expect(markers["explorer.clipMakeIt"]?.size == CGSize(width: 22, height: 20))
            #expect(markers["explorer.clipMore"]?.size == CGSize(width: 22, height: 20))
        }
    }

    /// The user never saw the row actions: the selected suggestion always shows ✦ and ⋯, and so does a hovered or
    /// focused one; an idle, unselected suggestion keeps its duration.
    @Test func suggestedRowsShowActionsWhileSelectedHoveredOrFocused() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let clip = try #require(editor.suggestedClips.first)
        #expect(!ClipRow(shell: shell, editor: editor, clip: clip, suggested: true).showsActions)
        #expect(ClipRow(shell: shell, editor: editor, clip: clip, suggested: true, hovering: true).showsActions)
        #expect(ClipRow(shell: shell, editor: editor, clip: clip, suggested: true, focused: true).showsActions)
        shell.choose(.clip(clip.id))
        #expect(ClipRow(shell: shell, editor: editor, clip: clip, suggested: true).showsActions)
        #expect(shell.canRewriteExplorerClip(clip.id))
        let host = NSHostingView(rootView: ClipRow(shell: shell, editor: editor, clip: clip, suggested: true).frame(width: 196))
        host.frame = NSRect(x: 0, y: 0, width: 196, height: 28)
        host.layoutSubtreeIfNeeded()
        let markers = DebugRightColumn.markers(in: host)
        #expect(markers["explorer.clipMakeIt"]?.size == CGSize(width: 22, height: 20))
        #expect(markers["explorer.clipMore"]?.size == CGSize(width: 22, height: 20))
        #expect(host.fittingSize.height == 28)
    }

    /// The user: suggested clips "should also have the same option for the rewrite". Rewrite on a suggestion keeps it
    /// first, as one undo step with no prompt, then opens Rewrite on that clip exactly as on a kept clip.
    @Test func rewriteFromASuggestedRowKeepsItThenOpensRewriteOnTheClip() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        editor.app.settings.values["voiceLab.enabled"] = .bool(false)
        editor.app.settings.values["llm.connector"] = .string("ollama")
        editor.app.connectorOverride = { _ in ConsentFixtureConnector(id: .ollama) }
        editor.waveform = WaveformData(fine: Array(repeating: 0.01, count: 100_000))
        #expect(editor.isSuggestion("five-5"))
        let undo = try #require(editor.undoManager)
        let steps = editor.undoSteps
        undo.beginUndoGrouping(); shell.rewriteExplorerClip("five-5"); undo.endUndoGrouping()
        await editor.rewriteOpenTask?.value
        #expect(!editor.isSuggestion("five-5") && editor.keptClips.contains { $0.id == "five-5" })
        #expect(editor.undoSteps == steps + 1 && undo.undoActionName == "Keep clip")
        #expect(!editor.sendConfirmation.isPresented)
        let session = try #require(editor.openRewrite)
        #expect(session.rewriteScope == .clip("five-5") && session.scope == .clip("five-5"))
        #expect(editor.project.edits.activeClipId == "five-5" && shell.tabs.active == .clip("five-5") && shell.tabs.preview == nil)
        editor.closeRewrite(returnFocus: false)
        undo.undo()
        #expect(editor.isSuggestion("five-5"))
    }

    /// Export on a suggestion keeps it the same way, then opens the Export job on that clip.
    @Test func exportFromASuggestedRowKeepsItThenOpensExportOnTheClip() async throws {
        let (shell, editor) = try await open(demo: false)
        defer { editor.close() }
        #expect(shell.canExportExplorerClip("five-5"))
        let undo = try #require(editor.undoManager)
        let steps = editor.undoSteps
        undo.beginUndoGrouping(); shell.exportExplorerClip("five-5"); undo.endUndoGrouping()
        #expect(!editor.isSuggestion("five-5") && editor.undoSteps == steps + 1 && undo.undoActionName == "Keep clip")
        #expect(editor.exportJob.isOpen && editor.exportJob.requestedIDs == ["five-5"] && editor.exportJob.scope == .thisClip)
        // A kept row exports without another undo step.
        let kept = editor.undoSteps
        shell.exportExplorerClip("five-1")
        #expect(editor.undoSteps == kept && editor.exportJob.requestedIDs == ["five-1"])
    }

    /// ⋯'s Captions shows the Captions job on that clip; Find More Clips opens Find Clips with no AI chosen and is off
    /// while a search runs. Neither is an undo step.
    @Test func moreMenuCaptionsAndFindMoreClipsAct() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let steps = editor.undoSteps
        shell.captionExplorerClip("five-5")
        #expect(shell.selection == .clip("five-5") && shell.panelJob(for: editor) == .captions)
        #expect(editor.isSuggestion("five-5"))
        editor.app.settings.values["llm.connector"] = .string("")
        #expect(shell.canFindMoreClips)
        shell.findMoreClips()
        #expect(await DebugRightColumn.findClipsFormVisible(for: editor, in: shell))
        editor.finding = true
        #expect(!shell.canFindMoreClips)
        editor.finding = false
        #expect(editor.undoSteps == steps && !editor.document.isDocumentEdited)
    }

    @Test func unavailableRewriteLeavesMoreVisibleWithoutAddingAnAction() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let clip = try #require(editor.keptClips.first)
        shell.choose(.clip(clip.id))
        editor.isLeaving = true
        let host = NSHostingView(rootView: ClipRow(shell: shell, editor: editor, clip: clip, suggested: false).frame(width: 196))
        host.frame = NSRect(x: 0, y: 0, width: 196, height: 28)
        host.layoutSubtreeIfNeeded()
        let markers = DebugRightColumn.markers(in: host)
        #expect(markers["explorer.clipMakeIt"] == nil && markers["explorer.clipDuration"] == nil)
        #expect(markers["explorer.clipMore"]?.size == CGSize(width: 22, height: 20))
    }

    @Test func clipRowActionsShareRewriteMenuAndAccessibilityWithoutKeyboardStops() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/VoxClip/ExplorerView.swift"), encoding: .utf8)
        let row = try #require(source.components(separatedBy: "@MainActor struct ClipRow: View").last?.components(separatedBy: "@MainActor private struct ExplorerClipMenu").first)
        #expect(row.contains(".onHover"))
        #expect(row.contains("shell.canRewriteExplorerClip(clip.id)"))
        #expect(row.contains("shell.rewriteExplorerClip(clip.id)"))
        // ✦ is Make it postable (design.md §6.7); Rewrite stays in ⋯, the context menu and the accessibility actions.
        #expect(row.contains("MakeItRowButton(model: editor, clipID: clip.id) { editor.makeItPostable(clip.id) }"))
        #expect(row.components(separatedBy: "ExplorerClipMenu(shell:").count == 3)
        #expect(row.contains(".focusable(false)"))
        let actions = try #require(row.components(separatedBy: ".accessibilityActions {").last)
        #expect(actions.contains("Button(\"Rewrite Clip \\(number)\")"))
        #expect(actions.contains("Button(\"Export Clip\") { shell.exportExplorerClip(clip.id) }"))
        for name in ["Captions", "Find More Clips", "Keep", "Dismiss"] { #expect(actions.contains("Button(\"\(name)\")")) }
        // ⋯ and the context menu: the shared actions for every row, then Keep and Dismiss for a suggestion.
        let menu = try #require(source.components(separatedBy: "@MainActor private struct ExplorerClipMenu").last?.components(separatedBy: "private var clipText").first)
        let shared = try #require(menu.components(separatedBy: "if suggested {").first)
        for name in ["Rewrite Clip \\(", "Captions", "Find More Clips", "Export Clip…"] { #expect(shared.contains("Button(\"\(name)")) }
        #expect(shared.components(separatedBy: "\"Rewrite As\"").count == 2)
        #expect(menu.contains("Button(\"Keep Clip\")") && menu.contains("Button(\"Dismiss\")"))
        #expect(row.contains(".accessibilityElement(children: shell.renaming == clip.id ? .contain : .combine)"))
    }

    @Test func outlineUsesTakeParagraphsAndFiltersWithoutReflowing() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let paragraphs = TranscriptParagraphs.split(words: editor.words)
        #expect(shell.outlineEntries.map(\.words) == paragraphs)
        #expect(shell.outlineEntries.map(\.id) == Array(paragraphs.indices))
        let first = try #require(shell.outlineEntries.first)
        #expect(first.time == TranscriptGutter.timecode(editor.words[first.words.lowerBound].start))
        #expect(first.title == editor.words[first.words.prefix(6)].map { editor.text($0) }.joined(separator: " "))
        let take = shell.outlineEntries
        shell.choose(.clip("five-2"))
        let scope = try #require(editor.scopeBounds)
        let expected = take.filter { $0.words.overlaps(scope.lowerBound..<(scope.upperBound + 1)) }
        #expect(!expected.isEmpty && shell.outlineEntries == expected)
        editor.showsCuts.toggle()
        #expect(shell.outlineEntries == expected)
        shell.choose(.fullTake)
        #expect(shell.outlineEntries == take)
        shell.choose(.home)
        #expect(shell.outlineEntries.isEmpty)
    }

    @Test func outlineClickRequestsScrollWithoutChangingScopeSelectionOrDocument() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        shell.choose(.clip("five-2"))
        let entry = try #require(shell.outlineEntries.last)
        let scope = editor.project.edits.activeClipId
        editor.selectedWordIDs = [editor.words[entry.words.lowerBound].id]
        let selected = editor.selectedWordIDs, steps = editor.undoSteps, revision = editor.scopeScrollRevision
        shell.choose(.outline(entry.id), byClick: false)
        #expect(shell.selection == .outline(entry.id) && shell.tabs.active == .clip("five-2"))
        #expect(editor.project.edits.activeClipId == scope && editor.selectedWordIDs == selected)
        #expect(editor.scopeScrollRevision == revision + 1 && editor.outlineScrollWordID == editor.words[entry.words.lowerBound].id)
        shell.choose(.outline(entry.id), byClick: false)
        #expect(editor.scopeScrollRevision == revision + 2)
        #expect(editor.undoSteps == steps && !editor.document.isDocumentEdited && !editor.document.hasUnautosavedChanges)
        shell.selectTab(.fullTake)
        #expect(editor.outlineScrollWordID == nil && shell.selection == .fullTake)
    }

    @Test func outlineScrollUsesTheTranscriptScrollAPI() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let coordinator = TranscriptTextView.Coordinator(model: editor)
        let scroll = TranscriptTextView.makeScrollView(model: editor, coordinator: coordinator, width: 652, height: 120)
        let text = try #require(scroll.documentView as? TranscriptNSTextView)
        TranscriptTextView.render(editor, coordinator: coordinator)
        let entry = try #require(shell.outlineEntries.last)
        shell.choose(.outline(entry.id))
        TranscriptTextView.scrollIfRequested(editor, coordinator: coordinator, in: text)
        #expect(coordinator.scopeScrollRevision == editor.scopeScrollRevision)
        #expect(scroll.contentView.bounds.minY > 0)
        let target = try #require(text.map.span(id: editor.words[entry.words.lowerBound].id))
        let line = try #require(text.lineBox(atCharacter: target.range.location))
        #expect(text.visibleRect.intersects(line))
    }

    @Test func singleClickPreviewsKeptClipsAndDoubleClickPins() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let steps = editor.undoSteps
        shell.choose(.clip("five-1"), byClick: true)
        #expect(shell.tabs.preview == .clip("five-1") && shell.tabs.open == [.fullTake, .clip("five-1")])
        shell.syncTabs()
        #expect(shell.tabs.preview == .clip("five-1"))
        shell.choose(.clip("five-2"), byClick: true)
        #expect(shell.tabs.preview == .clip("five-2") && !shell.tabs.open.contains(.clip("five-1")))
        shell.pinExplorerRows([.clip("five-2")])
        #expect(shell.tabs.preview == nil && shell.tabs.open == [.clip("five-2"), .fullTake])
        shell.choose(.clip("five-3"), byClick: true)
        #expect(shell.tabs.open == [.clip("five-2"), .fullTake, .clip("five-3")])
        shell.choose(.clip("five-2"), byClick: true)
        #expect(shell.tabs.preview == .clip("five-3") && shell.tabs.active == .clip("five-2"))
        #expect(editor.undoSteps == steps && !editor.document.isDocumentEdited && !editor.document.hasUnautosavedChanges)
    }

    @Test func rewriteOnAPreviewPinsBeforeTheNextExplorerChoice() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        editor.app.settings.values["llm.connector"] = .string("ollama")
        editor.app.connectorOverride = { _ in ConsentFixtureConnector(id: .ollama) }
        editor.waveform = WaveformData(fine: Array(repeating: 0.01, count: 100_000))
        shell.choose(.clip("five-1"))
        let clip = try #require(editor.activeClip)
        let lower = try #require(editor.index(clip.startWordId))
        editor.selectedWordIDs = Set(editor.words[lower...(lower + 2)].map(\.id))
        editor.runRewrite()
        await editor.rewriteOpenTask?.value
        let session = try #require(editor.openRewrite)
        #expect(session.rewriteScope == .selection(lower...(lower + 2)))
        #expect(shell.tabs.preview == nil && shell.tabs.clipTabs.contains(.clip("five-1")))
        shell.choose(.clip("five-2"))
        #expect(session.isOpen && editor.openRewrite === session && session.current)
        #expect(shell.tabs.clipTabs.contains(.clip("five-1")) && shell.tabs.preview == .clip("five-2"))
        shell.selectTab(.clip("five-1"))
        #expect(editor.rewrite === session)
    }

    @Test func previewReplacementAlsoGuardsAnExistingSession() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        shell.choose(.clip("five-1"))
        // Exercise the replacement guard independently of the eager open notification.
        editor.onRewriteSessionOpen = nil
        let lower = try #require(editor.activeClip.flatMap { editor.index($0.startWordId) })
        let session = RewriteSession(editor: editor, scope: .selection(lower...(lower + 2)), envelope: nil, connector: nil)
        editor.openRewrite = session
        #expect(shell.tabs.preview == .clip("five-1"))
        shell.choose(.clip("five-1"))
        #expect(shell.tabs.open == [.clip("five-1"), .fullTake] && shell.tabs.preview == nil)
        shell.choose(.clip("five-2"))
        #expect(shell.tabs.clipTabs.contains(.clip("five-1")) && session.isOpen && editor.openRewrite === session)
        #expect(shell.tabs.preview == .clip("five-2"))
    }

    @Test func dirtyPreviewPinsImmediatelyAndSurvivesTheNextChoice() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        shell.choose(.clip("five-1"))
        shell.tabs.dirty.insert(.clip("five-1"))
        #expect(shell.tabs.preview == nil && shell.tabs.clipTabs.contains(.clip("five-1")))
        shell.choose(.clip("five-2"))
        #expect(shell.tabs.open.contains(.clip("five-1")) && shell.dirtyTabs.contains(.clip("five-1")))
        #expect(shell.tabs.preview == .clip("five-2"))
    }

    @Test func suggestionsShareThePreviewSlotAndKeepStillConvertsThem() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        shell.choose(.clip("five-1"))
        shell.choose(.clip("five-5"))
        #expect(shell.tabs.preview == .suggestion("five-5") && !shell.tabs.open.contains(.clip("five-1")))
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping(); editor.keep("five-5"); undo.endUndoGrouping()
        #expect(editor.suggestedClips.isEmpty && shell.tabs.open.contains(.clip("five-5")))
        #expect(shell.tabs.preview == nil)
        undo.undo()
        #expect(editor.suggestedClips.map(\.id) == ["five-5"])
    }

    /// V13's entry rule: AI editing and a clip that keeps a word; text Rewrite needs no Voice Lab.
    @Test func rowRewriteNeedsAIEditingAndKeptWordsButNoVoiceLab() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        editor.app.settings.values["voiceLab.enabled"] = .bool(false)
        #expect(shell.canRewriteExplorerClip("five-1"))
        #expect(!shell.canRewriteExplorerClip("missing-clip"))
        editor.isLeaving = true
        #expect(!shell.canRewriteExplorerClip("five-1"))
        editor.isLeaving = false
        var project = editor.project
        let clip = try #require(editor.keptClips.first { $0.id == "five-1" })
        let lower = try #require(editor.index(clip.startWordId)), upper = try #require(editor.index(clip.endWordId))
        project.edits.cutWordIds = Array(Set(project.edits.cutWordIds).union(editor.words[lower...upper].map(\.id)))
        editor.document.replaceProject(project); editor.refresh()
        #expect(!shell.canRewriteExplorerClip("five-1"))
    }

    /// "Rewrite Clip {n}" runs V13's Rewrite on the clip itself with the clip bar's field text, from a selection
    /// elsewhere and with Voice Lab off, and pins the clip's tab.
    @Test func rewriteFromARowPinsAndRunsOnTheClip() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        editor.app.settings.values["voiceLab.enabled"] = .bool(false)
        editor.app.settings.values["llm.connector"] = .string("ollama")
        editor.app.connectorOverride = { _ in ConsentFixtureConnector(id: .ollama) }
        editor.waveform = WaveformData(fine: Array(repeating: 0.01, count: 100_000))
        editor.rewriteInstruction = "Make it shorter"
        editor.selectedWordIDs = Set(editor.words.prefix(3).map(\.id))
        shell.rewriteExplorerClip("five-2")
        await editor.rewriteOpenTask?.value
        let session = try #require(editor.openRewrite)
        #expect(session.rewriteScope == .clip("five-2") && session.scope == .clip("five-2") && session.instruction == "Make it shorter")
        #expect(editor.selectedWordIDs.isEmpty && editor.rewriteScopeNow == .clip("five-2") && editor.rewriteMenuTitle == "Rewrite Clip 2")
        #expect(shell.tabs.active == .clip("five-2") && shell.tabs.preview == nil)
        #expect(!editor.document.isDocumentEdited)
        // The row's Rewrite on the open clip again sends the same session again in place.
        shell.rewriteExplorerClip("five-2")
        #expect(editor.openRewrite === session)
        editor.closeRewrite(returnFocus: false)
    }

    @Test func pendingHunkSeamMarksOnlyItsParagraphAndSpeaksItsMeaning() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let entry = try #require(shell.outlineEntries.last)
        shell.outlineHasPendingHunk = { $0 == entry.words }
        #expect(shell.outlineEntries.filter(\.pendingHunk).map(\.id) == [entry.id])
        #expect(shell.outlineEntries.last?.accessibilityLabel.contains("pending change") == true)
        shell.outlineHasPendingHunk = nil
        #expect(shell.outlineEntries.allSatisfy { !$0.pendingHunk })
    }

    /// The Outline's green dots follow the transcript's proposal on the open tab (V14): a paragraph with a change that
    /// waits, until it is kept or undone; ⌘Z of a Keep brings the dot back. An insertion marks the word it follows.
    @Test func outlineDotsFollowTheProposalsPendingChanges() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let entries = shell.outlineEntries
        try #require(entries.count >= 3)
        #expect(entries.allSatisfy { !$0.pendingHunk })
        let first = try #require(editor.words[entries[0].words].first { !editor.cutWordIDs.contains($0.id) && $0.kind == .word })
        let last = try #require(editor.words[entries[2].words].last { !editor.cutWordIDs.contains($0.id) && $0.kind == .word })
        editor.proposal = TranscriptProposal(clipID: nil, title: "Rewrite full take", changes: [
            TranscriptChange(ordinal: 1, parts: [.init(kind: .cut, sourceWordIDs: [first.id])]),
            TranscriptChange(ordinal: 2, parts: [.init(kind: .voice, sourceWordIDs: [], newTokens: ["really"])], anchor: .after(last.id)),
        ])
        func dots() -> [Int] { shell.outlineEntries.filter(\.pendingHunk).map(\.id) }
        #expect(dots() == [entries[0].id, entries[2].id])
        #expect(editor.excludeChange(2))
        #expect(dots() == [entries[0].id], "an undone change needs no review")
        let undo = try #require(editor.undoManager)
        undo.beginUndoGrouping(); #expect(editor.keepChange(1)); undo.endUndoGrouping()
        #expect(dots().isEmpty, "a kept change needs no review")
        undo.undo()
        #expect(dots() == [entries[0].id], "⌘Z of the Keep brings its change back")
        // A proposal on another tab marks nothing on this one.
        editor.proposal?.clipID = "five-1"
        #expect(dots().isEmpty)
        editor.proposal = nil
    }

    @Test func outlineKeepsBareRowKeysWhileTheKeepAlternateStillActsOnTheTab() throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        let item = NSMenuItem(title: "Keep Suggestion", action: nil, keyEquivalent: "\r")
        item.tag = 40; item.keyEquivalentModifierMask = []
        #expect(!AppDelegate.clipRowKeyEnabled(item, event: event, pane: .sidebar, renaming: false, responder: nil, row: .outline(0)))
        item.keyEquivalentModifierMask = [.command, .shift]
        #expect(AppDelegate.clipRowKeyEnabled(item, event: event, pane: .sidebar, renaming: false, responder: nil, row: .outline(0)))
        #expect(!AppDelegate.clipRowKeyEnabled(item, event: event, pane: .sidebar, renaming: true, responder: nil, row: .outline(0)))
    }

    @Test func aiVoiceDotsFollowEnabledSpeechOverlappingEachParagraph() async throws {
        _ = NSApplication.shared
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/passage-render-v3.voxclip")))
        project.edits.activeClipId = nil
        let shell = WorkspaceShell(app: AppModel(settingsStore: RegressionSettingsStore()))
        await shell.attachForTesting(VoxClipDocument(project: project, demo: true), selection: .fullTake)
        let editor = try #require(shell.editor)
        defer { editor.close() }
        #expect(shell.outlineEntries.contains { $0.aiVoice })
        for entry in shell.outlineEntries {
            let start = editor.words[entry.words.lowerBound].start, end = editor.words[entry.words.upperBound - 1].end
            let overlaps = project.voiceLab.segments.contains { $0.enabled && editor.sourceGrid.overlaps(start, end, start: $0.replace.start, end: $0.replace.end) }
            #expect(entry.aiVoice == overlaps)
            if entry.aiVoice { #expect(entry.accessibilityLabel.contains("AI voice")) }
        }
    }

    @Test func disclosuresAreSharedViewPreferencesAndLeaveTheDocumentClean() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let other = WorkspaceShell(app: shell.app)
        for section in ExplorerSection.allCases {
            // Voices, Exports and Import history (#150) start collapsed.
            #expect(shell.explorerExpanded(section) == ![.voices, .exports, .history].contains(section))
            shell.setExplorerExpanded(section, false)
            #expect(!other.explorerExpanded(section) && shell.app.settings.values[section.key] == .bool(false))
            shell.setExplorerExpanded(section, true)
            #expect(other.explorerExpanded(section))
        }
        #expect(editor.undoSteps == 0 && !editor.document.isDocumentEdited)
    }

    @Test func projectHeadingKeepsItsNameAndOutlineShowsTheOpenScope() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        func header(_ section: ExplorerSection, count: Int) -> [String: String] {
            let host = NSHostingView(rootView: ExplorerHeader(shell: shell, section: section, count: count).frame(width: 224))
            host.frame = NSRect(x: 0, y: 0, width: 224, height: 28)
            host.layoutSubtreeIfNeeded()
            return DebugRightColumn.texts(in: host)
        }
        let take = header(.take, count: 1)
        #expect(take["explorer.header.take"] == "\(shell.projectTitle), 1 item")
        #expect(take["explorer.header.title.take"] == shell.projectTitle.uppercased())
        #expect(take["explorer.header.trailing.take"] == nil)
        #expect(header(.outline, count: shell.outlineEntries.count)["explorer.header.trailing.outline"] == "Full Take")
        shell.choose(.clip("five-2"))
        #expect(header(.outline, count: shell.outlineEntries.count)["explorer.header.trailing.outline"] == "Clip 2")
    }

    @Test func findingAndFocusExpandTheSectionThatOwnsTheRow() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        shell.setExplorerExpanded(.suggested, false)
        editor.finding = true
        #expect(shell.explorerExpanded(.suggested))
        editor.finding = false
        shell.setExplorerExpanded(.suggested, false)
        editor.focusedSuggestion = "five-5"
        #expect(shell.explorerExpanded(.suggested))
        shell.setExplorerExpanded(.clips, false)
        shell.choose(.clip("five-2"))
        #expect(shell.selection == .clip("five-2") && shell.explorerExpanded(.clips))
        shell.selectTab(.fullTake)
        shell.setExplorerExpanded(.clips, false)
        shell.selectTab(.clip("five-2"))
        #expect(shell.selection == .clip("five-2") && shell.explorerExpanded(.clips))
        shell.setExplorerExpanded(.suggested, false)
        shell.choose(.clip("five-5"))
        #expect(shell.explorerExpanded(.suggested))
        #expect(!editor.document.isDocumentEdited)
    }

    @Test(arguments: [false, true])
    func findClipsAndHookExpandSuggestedEvenWhenNoClipsArrive(hook: Bool) async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let fake = ConsentFixtureConnector(id: try #require(ConnectorID(rawValue: "claude-code")), authMethod: "claude.ai")
        editor.app.connectorOverride = { _ in fake }
        editor.app.set("llm.connector", .string("claude-code"))
        editor.app.set("llm.cloudConsent.claude-code", .bool(true))
        shell.setExplorerExpanded(.suggested, false)
        let bar = ClipBarView(model: editor, shell: shell)
        defer { bar.tearDown() }
        if hook { bar.hook.performClick(nil) } else { editor.findClips() }
        await editor.findTask?.value
        #expect(await fake.sends == 1)
        #expect(editor.focusedSuggestion == nil && shell.explorerExpanded(.suggested))
        #expect(editor.lastFindRequest?.compareVersions == false)
        if hook { #expect(editor.lastFindRequest?.instruction == "Hooks only") }
    }

    @Test func exportWarningsMoveFromClipsToTheExportsSection() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-explorer-exports-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        editor.app.exportLedger = ExportLedger(file: folder.appendingPathComponent("exports.json"))
        let clip = try #require(editor.keptClips.first)
        func warning() -> String? {
            let host = NSHostingView(rootView: ClipRow(shell: shell, editor: editor, clip: clip, suggested: false).frame(width: 224))
            host.frame = NSRect(x: 0, y: 0, width: 224, height: 28)
            host.layoutSubtreeIfNeeded()
            return DebugRightColumn.texts(in: host)["explorer.exportWarning"]
        }
        #expect(editor.exportRowStatus(clip.id) == .none && warning() == nil)
        let fingerprint = try ExportFingerprint.value(editor.project, target: .clip(clip.id), labelPosition: editor.app.voiceLabLabelPosition)
        func record(_ fingerprint: String, failed: Bool = false) throws {
            try editor.app.exportLedger.record(ExportRecord(projectID: editor.project.id, targetID: clip.id, exportedAt: Date(),
                planFingerprint: fingerprint, styleId: editor.project.captions.styleId, aspect: editor.project.export.aspect,
                outputPath: folder.appendingPathComponent("clip.mp4").path, failed: failed))
        }
        func exportWarning() throws -> String? {
            let row = try #require(editor.exportsList.rows.first)
            let host = NSHostingView(rootView: ExplorerExportRow(editor: editor, row: row).frame(width: 224))
            host.frame = NSRect(x: 0, y: 0, width: 224, height: 28)
            host.layoutSubtreeIfNeeded()
            let marker = DebugRightColumn.markers(in: host)["explorer.export"]
            #expect(marker?.height == ExplorerMetrics.libraryRowHeight)
            return DebugRightColumn.texts(in: host)["explorer.exportWarning"]
        }
        try record(fingerprint)
        #expect(editor.exportRowStatus(clip.id) == .exported && warning() == nil)
        #expect(try exportWarning() == nil)
        try record("older-export")
        #expect(editor.exportRowStatus(clip.id) == .changed && warning() == nil)
        #expect(try exportWarning() == "Edited since export")
        try record("older-export", failed: true)
        #expect(editor.exportRowStatus(clip.id) == .failed && warning() == nil)
        #expect(try exportWarning() == "Export failed")
    }

    @Test func clipTwelveKeepsItsNumberOnOneLine() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        var project = editor.project
        let template = try #require(editor.keptClips.last)
        for index in 5...12 {
            var clip = template
            clip.id = "two-digit-\(index)"
            project.edits.clips.append(clip)
        }
        editor.document.replaceProject(project); editor.refresh()
        let clip = try #require(editor.keptClips.first { editor.clipNumber($0.id) == 12 })
        let row = NSHostingView(rootView: ClipRow(shell: shell, editor: editor, clip: clip, suggested: false).frame(width: 224))
        row.frame = NSRect(x: 0, y: 0, width: 224, height: 28); row.layoutSubtreeIfNeeded()
        let number = try #require(DebugRightColumn.markers(in: row)["explorer.clipNumber"])
        let natural = NSHostingView(rootView: Text("12").font(DesignValues.mono(10)).fixedSize()).fittingSize
        #expect(DebugRightColumn.texts(in: row)["explorer.clipNumber"] == "12")
        #expect(number.width >= natural.width && number.height <= natural.height)
        #expect(row.fittingSize.height == 28)
    }

    @Test func rowsUseV2GeometryAndHeadersSpeakCounts() async throws {
        let (shell, editor) = try await open()
        defer { editor.close() }
        let clip = try #require(editor.keptClips.first)
        let full = NSHostingView(rootView: FullTakeRow(editor: editor).frame(width: 200).environment(shell.app))
        let row = NSHostingView(rootView: ClipRow(shell: shell, editor: editor, clip: clip, suggested: false).frame(width: 200).environment(shell.app))
        let entry = try #require(shell.outlineEntries.first)
        let outline = NSHostingView(rootView: ExplorerOutlineRow(entry: entry).frame(width: 200))
        #expect(full.fittingSize.height == ExplorerMetrics.libraryRowHeight && row.fittingSize.height == 28 && outline.fittingSize.height == 24)
        row.frame = NSRect(x: 0, y: 0, width: 200, height: 28)
        row.layoutSubtreeIfNeeded()
        #expect(DebugRightColumn.markers(in: row)["explorer.thumbnail"]?.size == CGSize(width: 36, height: 20))
        #expect(ExplorerSection.clips.accessibilityLabel(count: 4) == "Clips, 4 items")
        #expect(ExplorerSection.take.accessibilityLabel(count: 1) == "Take, 1 item")
        for section in ExplorerSection.allCases {
            let header = NSHostingView(rootView: ExplorerHeader(shell: shell, section: section, count: 4).frame(width: 200))
            #expect(header.fittingSize.height >= EditorAccessibilityPolicy.minimumTarget)
            header.frame = NSRect(x: 0, y: 0, width: 200, height: 28)
            header.layoutSubtreeIfNeeded()
            #expect(DebugRightColumn.texts(in: header)["explorer.header.\(section.rawValue)"] == section.accessibilityLabel(count: 4, title: section == .take ? shell.projectTitle : nil))
        }
    }
}
#endif
