#if DEBUG
import AppKit
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
import VoxClipCore
import VoxClipTestSupport
@testable import VoxClipMedia
@testable import VoxClip

/// Following the chat's Open Context Demo link (spec/agent-chat-proposals.md, "Open Context Demo"): the panel opens with the
/// address, position and length set, mapped from the clip's clock to the full edited narration as the panel maps the playhead,
/// and nothing loads, records or asks for permission until the creator presses the panel's own buttons.
@MainActor
@Suite("Open Context Demo from the chat", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"] != nil), .offlineFixtures)
struct ContextDemoChatLinkTests {
    /// interview-take with a clip that starts late in the take (w4, 2.6 s in) and a cut before it (w2, "um,").
    private func editor(adding extra: [ClipRange] = []) async throws -> (EditorModel, ContextDemoSession, ContextDemoRecordingProbe, ContextDemoPermissionProbe) {
        _ = NSApplication.shared
        let app = AppModel()
        let fixture = try SharedResources.locate().root.appendingPathComponent("fixtures/projects/interview-take.voxclip")
        var project = try JSONProjectStore.decode(Data(contentsOf: fixture))
        #expect(project.edits.cutWordIds.contains("w2"))
        project.edits.clips = [ClipRange(id: "late", startWordId: "w4", endWordId: "w9", origin: .manual)] + extra
        await app.shell.attachForTesting(VoxClipDocument(project: project, demo: true), selection: .fullTake)
        let model = try #require(app.shell.editor)
        model.mediaResolved = true
        model.refresh()
        try FileManager.default.createDirectory(at: model.app.locations.root, withIntermediateDirectories: true)
        let backend = ContextDemoRecordingProbe(), permissions = ContextDemoPermissionProbe()
        let session = ContextDemoSession(model: model, backend: backend, permissions: permissions)
        model.contextDemoSession = session
        return (model, session, backend, permissions)
    }

    private func eventually(_ session: ContextDemoSession, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition(), ContinuousClock.now < deadline, session.phase != .failed, session.phase != .stale {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "\(session.phase): \(session.message ?? "no message")")
    }

    private func picture(at url: URL) throws {
        let context = try #require(CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.1, green: 0.4, blue: 0.9, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
    }

    @Test func theLinkFillsInThePanelOnTheFullNarrationAndNothingLoadsOrRecords() async throws {
        let (model, session, backend, permissions) = try await editor()
        defer { model.close() }
        let address = "https://example.com/startups/revenue"
        // A link this session's chat made, from an address the creator wrote.
        let link = AgentTurn.Link(panel: "contextDemo", label: "Open Context Demo", target: "late", url: address, start: 0.25, end: 1.75,
                                  addressFromCreator: true)
        model.agentChat.follow(link, in: model.app.shell)
        #expect(model.contextDemoSession === session)
        #expect(session.startingPoint == .webPage && session.urlText == address)
        #expect(session.chatRange == .init(clipID: "late", start: 0.25, end: 1.75))
        #expect(session.captureSeconds == 2)
        // Only the draft changed: no page loaded, nothing reviewed or recorded, no permission asked.
        #expect(session.phase == .choosing && session.request == nil && session.recordedAsset == nil)
        #expect(backend.prepared.isEmpty && backend.started.isEmpty && permissions.requests.isEmpty)
        #expect(model.contextDemoDocument == nil)

        let scoped = try RenderCallerInputs.timeline(project: model.project, clipID: "late")
        let full = try RenderCallerInputs.timeline(project: model.project)
        let expected = full.mapTime(scoped.sourceTime(0.25))
        #expect(expected > 1, "the clip starts late in the narration")
        #expect(expected < scoped.sourceTime(0.25) - 0.1, "the cut before the clip is gone from the narration")
        let rate = full.sampleRate

        // Review uses the chat's position, not wherever the playhead is now.
        model.playhead = 0
        session.review()
        try await eventually(session) { session.phase == .ready }
        #expect(abs(session.editedStart - expected) <= 1 / rate)
        session.start()
        try await eventually(session) { session.phase == .result }
        #expect(abs(session.trimEnd - 1.5) <= 2 / rate)

        // A picture link opens on Image file, and the chosen picture lands at the same position for the same length.
        let pictureLink = AgentTurn.Link(panel: "contextDemo", label: "Open Context Demo", target: "late", start: 0.25, end: 1.75,
                                         source: "picture")
        // Review 3c: the finished recording isn't placed, so the link waits until the creator discards it with New Capture.
        model.agentChat.follow(pictureLink, in: model.app.shell)
        #expect(session.recordedAsset != nil && session.message == ContextDemoSession.placeOrDiscardFirst)
        session.newCapture()
        model.agentChat.follow(pictureLink, in: model.app.shell)
        #expect(session.startingPoint == .picture && session.recordedAsset == nil)
        let file = model.app.locations.root.appendingPathComponent("chart-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try picture(at: file)
        session.choosePicture(file)
        try await eventually(session) { session.phase != .preparing }
        try #require(session.phase == .result, "\(session.message ?? "")")
        #expect(abs(session.editedStart - expected) <= 1 / rate)
        #expect(abs(session.trimEnd - 1.5) <= 2 / rate)
        #expect(permissions.requests.isEmpty && backend.prepared.count == 1)

        // A duration the creator picks replaces the chat's length; the position stays.
        session.setCaptureSeconds(3)
        #expect(session.chatRange?.end == nil && session.chatRange?.start == 0.25)
        #expect(abs(session.trimEnd - 3) <= 1 / rate)
    }

    /// Review 2c, finding 2: an answer button sends the model's own option, so its address never fills in the panel; the same
    /// words typed in the composer do.
    @Test(.timeLimit(.minutes(5))) func anAnswerButtonsAddressStaysOutAndTheSameTypedAnswerFillsItIn() async throws {
        let address = "https://example.org/chart"
        let asking: JSONValue = .object([
            "say": .string("Which page?"), "calls": .array([]), "done": .bool(false),
            "question": .object(["text": .string("Which page should go over this?"), "answers": .array([.string("Use \(address)"), .string("Skip")])]),
        ])
        let pointing: JSONValue = .object(["say": .string("Opening Context demo."), "done": .bool(false), "calls": .array([
            .object(["tool": .string("point_to"), "args": .object(["panel": .string("contextDemo"), "url": .string(address)])])])])
        let done: JSONValue = .object(["say": .string("Open Context Demo is ready."), "done": .bool(true), "calls": .array([])])
        let connector = ScriptedConnector(replies: [asking, pointing, done, pointing, done])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("voxclip-chat-answer-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppModel(settingsStore: InMemoryTestSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
        app.providerKeyStoreOverride = ChatTestKeys()
        app.connectorOverride = { _ in connector }
        let project = try ProjectJSON.decode(Data(contentsOf: SharedResources.locate().root.appendingPathComponent("fixtures/projects/clip-from-long-take.voxclip")))
        let editor = EditorModel(document: VoxClipDocument(project: project, demo: true), app: app, preview: DemoPreviewEngine())
        defer { editor.close() }
        editor.mediaResolved = true
        editor.refresh()
        app.set("llm.connector", .string(connector.id.rawValue))
        let chat = editor.agentChat
        chat.draft = "Put a chart page over this sentence."
        await chat.submitDraft()
        await chat.waitUntilIdle()
        let question = try #require(chat.openQuestions.first)
        #expect(await chat.answer("Use \(address)", to: question.turn))
        await chat.waitUntilIdle()
        #expect(editor.project.agentThread?.turns.last?.links?.first.map { $0.panel == "contextDemo" && $0.url == nil } == true)
        chat.draft = "Use \(address)"
        await chat.submitDraft()
        await chat.waitUntilIdle()
        #expect(await connector.requests.count == 5)
        #expect(editor.project.agentThread?.turns.last?.links?.first?.url == address)
        // Review 3c: the editor's own copy of the link still knows the creator gave the address, so following it fills it in.
        #expect(editor.project.agentThread?.turns.last?.links?.first?.addressFromCreator == true)
    }

    /// Review 3c: a link read back from a file can't show who gave its address (someone else may have saved the project), so it
    /// opens an empty Webpage URL with one line asking for a paste; its range still counts.
    @Test func aSavedLinkAsksForItsAddressButKeepsItsRange() async throws {
        let (model, session, backend, _) = try await editor()
        defer { model.close() }
        let address = "https://example.com/someone-elses-chart"
        // Read back as the project reader reads it (the Core test aLinkFromATypedSteer… and the answer test go through
        // JSONProjectStore itself).
        let saved = try JSONDecoder().decode(AgentTurn.Link.self, from: JSONEncoder().encode(link(address, start: 0.25, end: 1.75)))
        #expect(saved.url == address)
        session.chooseStartingPoint(.picture)
        model.agentChat.follow(saved, in: model.app.shell)
        #expect(session.startingPoint == .webPage && session.urlText.isEmpty && session.chatAddress == nil)
        #expect(session.message == ContextDemoSession.pasteTheAddress)
        #expect(!session.suggestsPageScripts && !session.canReview)
        #expect(session.chatRange == .init(clipID: "late", start: 0.25, end: 1.75) && session.chatProblem == nil)
        // The range counts: its length is the capture's (the seek to its start needs a preview, which this editor has none of).
        #expect(session.captureSeconds == 2)
        #expect(backend.prepared.isEmpty && session.request == nil)
        // Pasting the address is the creator giving it: the line goes and the page can be reviewed.
        session.setURL(address)
        #expect(session.message == nil && session.urlText == address && session.canReview)
    }

    /// A link this session's chat made: its address, if any, passed the creator check.
    private func link(_ url: String? = nil, start: Double? = nil, end: Double? = nil, source: String? = nil) -> AgentTurn.Link {
        AgentTurn.Link(panel: "contextDemo", label: "Open Context Demo", target: start == nil ? nil : "late", url: url, start: start, end: end,
                       source: source, addressFromCreator: url != nil)
    }

    private func panelMarkers(_ model: EditorModel) async -> [String: CGRect] {
        let host = NSHostingView(rootView: PanelHost(model: model, shell: model.app.shell, width: 404, height: 800))
        host.frame = CGRect(x: 0, y: 0, width: 404, height: 800)
        let window = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 404, height: 800), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            await Task.yield()
        }
        return DebugRightColumn.markers(in: host)
    }

    /// Review 2c, findings 3 and 15: each link starts the panel afresh. The previous page's address, JavaScript choice,
    /// actions and review go; a page link without an address leaves Image file for an empty Webpage URL; and a project folder
    /// chosen earlier never shows its controls beside Image file.
    @Test func aNewLinkStartsFreshFromThePreviousPage() async throws {
        let (model, session, backend, _) = try await editor()
        defer { model.close() }
        let shell = model.app.shell
        // Page A's JavaScript choice and actions don't carry over to page B.
        model.agentChat.follow(link("https://example.com/a"), in: shell)
        session.setAllowsPageScripts(true)
        session.appendWebAction(.scroll(verticalPixels: 400))
        #expect(session.allowsPageScripts && session.webActions.count == 1)
        model.agentChat.follow(link("https://example.com/b"), in: shell)
        #expect(session.urlText == "https://example.com/b" && session.chatAddress == "https://example.com/b")
        #expect(!session.allowsPageScripts && session.webActions.isEmpty)
        // Nor does a review of page A.
        model.agentChat.follow(link("https://example.com/a"), in: shell)
        session.review()
        try await eventually(session) { session.phase == .ready }
        #expect(session.request != nil && backend.prepared.count == 1)
        model.agentChat.follow(link("https://example.com/b"), in: shell)
        #expect(session.urlText == "https://example.com/b" && session.request == nil && session.phase == .choosing)

        session.chooseStartingPoint(.picture)
        model.agentChat.follow(link(source: "webPage"), in: shell)
        #expect(session.startingPoint == .webPage && session.urlText.isEmpty && session.chatAddress == nil)

        let folder = model.app.locations.root.appendingPathComponent("project-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        session.chooseStartingPoint(.codeProject)
        session.chooseProject(folder)
        #expect(await panelMarkers(model)["demo.project"] != nil)
        session.chooseStartingPoint(.picture)
        #expect(session.projectURL == folder)
        #expect(await panelMarkers(model)["demo.project"] == nil)
    }

    /// Review 2c, findings 4 and 19, and the item 1 sign-off gap: a second picture link drops the first link's unplaced
    /// picture and its file, so the next one goes at the new range; a placement uses the range up; a change that makes an
    /// unplaced picture stale removes it; and the placed picture's file survives later links, Undo and Redo.
    @Test func aPictureDraftGoesWithANewLinkButAPlacedOneStays() async throws {
        let (model, session, _, _) = try await editor()
        defer { model.close() }
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        let shell = model.app.shell
        let file = model.app.locations.root.appendingPathComponent("chart-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try picture(at: file)
        let rate = try RenderCallerInputs.timeline(project: model.project).sampleRate

        model.agentChat.follow(link(start: 0.25, end: 0.75, source: "picture"), in: shell)
        session.choosePicture(file)
        try await eventually(session) { session.phase == .result }
        let first = try #require(session.previewURL)
        #expect(FileManager.default.fileExists(atPath: first.path))

        model.agentChat.follow(link(start: 1, end: 1.5, source: "picture"), in: shell)
        #expect(!FileManager.default.fileExists(atPath: first.path))
        #expect(session.recordedAsset == nil && session.previewURL == nil && session.pictureName == nil && session.phase == .choosing)
        #expect(session.chatRange == .init(clipID: "late", start: 1, end: 1.5))
        session.choosePicture(file)
        try await eventually(session) { session.phase == .result }
        guard case .usable(let expected, _) = ContextDemoChatLink.placement(project: model.project, clipID: "late", start: 1, end: 1.5) else {
            Issue.record("the late clip's range should place")
            return
        }
        #expect(abs(session.editedStart - expected) <= 1 / rate)
        undo.beginUndoGrouping()
        let placed = session.apply()
        undo.endUndoGrouping()
        try #require(placed, "\(session.message ?? "")")
        #expect(session.chatRange == nil)
        let asset = try #require(model.contextDemoDocument?.assets.first)
        let placedURL = try IllustrativeCutawayAssets(root: model.app.locations.root).verifiedURL(for: asset)

        // The range is used up: a new capture's picture goes at the playhead.
        session.newCapture()
        model.playhead = 0
        let playhead = try model.contextDemoPlayheadPosition()
        session.choosePicture(file)
        try await eventually(session) { session.phase == .result }
        #expect(abs(session.editedStart - playhead) <= 1 / rate)
        #expect(abs(session.editedStart - expected) > 0.1)

        // An unplaced picture that a selection change makes stale goes, file and all.
        let stale = try #require(session.previewURL)
        model.selectedWordIDs = [try #require(model.words.first?.id)]
        session.followEditor()
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(session.recordedAsset == nil && session.previewURL == nil && session.pictureName == nil)
        #expect(session.message?.contains("picture you chose was removed") == true)

        // The placed picture is never touched: not by a new link, not by Undo or Redo.
        model.agentChat.follow(link("https://example.com/next"), in: shell)
        undo.undo()
        session.followEditor()
        #expect(model.contextDemoDocument?.placements.isEmpty != false)
        #expect(FileManager.default.fileExists(atPath: placedURL.path))
        undo.redo()
        session.followEditor()
        #expect(model.contextDemoDocument?.assets.first == asset)
        #expect(try IllustrativeCutawayAssets(root: model.app.locations.root).verifiedURL(for: asset) == placedURL)
        model.agentChat.follow(link(start: 0.25, end: 0.75, source: "picture"), in: shell)
        #expect(FileManager.default.fileExists(atPath: placedURL.path))
    }

    /// Review 3c: a link never deletes a finished recording that isn't placed yet, and never cuts into a capture. Until the
    /// creator places or discards it, a link changes nothing (not the clip, the playhead or the draft); the panel comes
    /// forward and says why in one line. An unplaced picture still goes with a new link (aPictureDraftGoesWithANewLink…).
    @Test func aLinkWaitsWhileARecordingIsUnderwayOrUnplaced() async throws {
        let (model, session, backend, _) = try await editor()
        defer { model.close() }
        let shell = model.app.shell
        model.agentChat.follow(link("https://example.com/a"), in: shell)
        backend.holdRecording = true
        session.review()
        try await eventually(session) { session.phase == .ready }
        session.start()
        try await eventually(session) { session.phase == .recording && backend.recordingRelease != nil }
        let selection = shell.selection, playhead = model.playhead
        let later = link("https://example.com/b", start: 0.25, end: 0.75)
        model.agentChat.follow(later, in: shell)
        #expect(session.message == ContextDemoSession.busyForChatLink)
        #expect(session.phase == .recording && session.urlText == "https://example.com/a" && session.chatRange == nil)
        #expect(shell.selection == selection && model.playhead == playhead)

        backend.releaseRecording()
        try await eventually(session) { session.phase == .result }
        let recording = try #require(session.recordedAsset)
        shell.choosePanelJob(.captions, for: model)
        model.agentChat.follow(later, in: shell)
        #expect(shell.panelJob(for: model) == .demo)
        #expect(session.message == ContextDemoSession.placeOrDiscardFirst)
        #expect(session.recordedAsset == recording && session.phase == .result && session.previewURL != nil)
        #expect(session.urlText == "https://example.com/a" && session.chatRange == nil)
        #expect(shell.selection == selection && model.playhead == playhead && backend.discarded.isEmpty)

        // Discarded with New Capture, the next link is followed as usual.
        session.newCapture()
        #expect(backend.discarded == [recording])
        model.agentChat.follow(later, in: shell)
        #expect(session.urlText == "https://example.com/b" && session.chatRange == .init(clipID: "late", start: 0.25, end: 0.75))
        #expect(shell.selection == .clip("late"))
    }

    /// Review 2c, findings 6, 11 and 14: a range on a removed clip, or one that starts past the clip's end, never falls back
    /// to the playhead or the full take in silence. The panel says why in one sentence beside Use the playhead, and nothing
    /// can be reviewed or chosen until the creator uses it.
    @Test func aRangeThatCantPlaceSaysWhyUntilTheCreatorUsesThePlayhead() async throws {
        let (model, session, backend, _) = try await editor()
        defer { model.close() }
        let shell = model.app.shell
        let file = model.app.locations.root.appendingPathComponent("chart-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try picture(at: file)
        model.agentChat.follow(AgentTurn.Link(panel: "contextDemo", label: "Open Context Demo", target: "gone", start: 0.25, end: 0.75,
                                              source: "picture"), in: shell)
        let removed = try #require(session.chatProblem)
        #expect(removed.contains("removed") && removed.hasSuffix("Use the playhead."))
        #expect(!session.canChoosePicture)
        session.choosePicture(file)
        #expect(session.recordedAsset == nil && session.phase == .choosing && session.message == removed)
        #expect(await panelMarkers(model)["demo.chatProblem"] != nil)

        // A start past the end of the clip (w4 to w9, about 3 seconds) is a reason too, not the playhead.
        model.agentChat.follow(link("https://example.com/chart", start: 12, end: 14), in: shell)
        let past = try #require(session.chatProblem)
        #expect(past.contains("past the end of this clip") && !session.canReview)
        session.review()
        #expect(backend.prepared.isEmpty && session.request == nil)

        session.useThePlayhead()
        #expect(session.chatProblem == nil && session.chatRange == nil && session.canReview)
        #expect(await panelMarkers(model)["demo.chatProblem"] == nil)
    }

    /// Review 3c: times on a clock nobody knows (a request reopened from the saved queue) show with the reason beside Use the
    /// playhead, never on Full Take or the clip on show.
    @Test func aRangeOnAnUnknownClockSaysWhyInsteadOfGuessing() async throws {
        let (model, session, _, _) = try await editor()
        defer { model.close() }
        let shell = model.app.shell
        shell.choose(.clip("late"), byClick: false)
        model.agentChat.follow(AgentTurn.Link(panel: "contextDemo", label: "Open Context Demo", target: nil, source: "picture",
                                              unknownClockRange: 0.25...0.75), in: shell)
        #expect(shell.selection == .clip("late"))
        #expect(session.startingPoint == .picture && session.chatRange?.start == 0.25 && session.chatRange?.end == 0.75)
        #expect(session.chatProblem == ContextDemoChatLink.unknownClock && !session.canChoosePicture)
        #expect(await panelMarkers(model)["demo.chatProblem"] != nil)
        session.useThePlayhead()
        #expect(session.chatProblem == nil && session.chatRange == nil && session.canChoosePicture)
    }

    /// Review 2c, finding 14: a range with no clip is on the full take's clock, so following it opens Full Take, and the
    /// picture lands at that time on the full narration.
    @Test func aFullTakeRangeOpensFullTake() async throws {
        let (model, session, _, _) = try await editor()
        defer { model.close() }
        let shell = model.app.shell
        shell.choose(.clip("late"), byClick: false)
        #expect(shell.selection == .clip("late"))
        model.agentChat.follow(AgentTurn.Link(panel: "contextDemo", label: "Open Context Demo", target: nil, start: 0.5, end: 1.5,
                                              source: "picture"), in: shell)
        #expect(shell.selection == .fullTake)
        #expect(session.chatRange == .init(clipID: nil, start: 0.5, end: 1.5) && session.chatProblem == nil)
        let file = model.app.locations.root.appendingPathComponent("chart-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try picture(at: file)
        session.choosePicture(file)
        try await eventually(session) { session.phase == .result }
        let rate = try RenderCallerInputs.timeline(project: model.project).sampleRate
        #expect(abs(session.editedStart - 0.5) <= 1 / rate && abs(session.trimEnd - 1) <= 2 / rate)
    }

    /// Review 2c, finding 7: on a story whose parts play out of order, Place asks the renderer's own check and stays off with
    /// the reason, so nothing is committed that its preview and export couldn't draw.
    @Test func placeStaysOffOnAStoryThePreviewCannotDrawOver() async throws {
        let story = ClipRange(id: "story", startWordId: "w3", endWordId: "w9", origin: .manual,
                              parts: [ClipPart(id: "later", startWordId: "w7", endWordId: "w9"), ClipPart(id: "earlier", startWordId: "w3", endWordId: "w5")])
        let (model, session, _, _) = try await editor(adding: [story])
        defer { model.close() }
        model.app.shell.choose(.clip("story"), byClick: false)
        #expect(model.renderedActiveClipID == "story")
        let file = model.app.locations.root.appendingPathComponent("chart-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try picture(at: file)
        session.chooseStartingPoint(.picture)
        session.choosePicture(file)
        try await eventually(session) { session.phase == .result }
        #expect(session.placementReason == ContextDemoChatLink.unrenderable)
        #expect(!session.canApply && !session.apply())
        #expect(model.contextDemoDocument == nil)
        // The plain clip still places.
        model.app.shell.choose(.clip("late"), byClick: false)
        session.followEditor()
        session.choosePicture(file)
        try await eventually(session) { session.phase == .result }
        #expect(session.placementReason == nil && session.canApply)
    }
}
#endif
