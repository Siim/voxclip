#if DEBUG
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import VoxClipCore
@testable import VoxClip

@MainActor @Test func canvasTabsShareViewerAndTimeline() async throws {
    #expect(WorkspaceCanvasTab.allCases.map(\.rawValue) == ["Viewer + Timeline", "Transcript"])
}

/// The right column under its title row (impl-plan V4): the viewer as a fixed 16:9 box of
/// the column's width with the frame fitted in it, the panel header and its job switcher,
/// and the hover transport only with the timeline hidden. Nothing is shown and settings
/// are never loaded, so nothing is written.
@Suite("Right column: viewer and panel host", .serialized, .offlineFixtures)
@MainActor struct PanelHostTests {
    @Test func switchingLayoutsKeepsTheEditorAndSelectedJob() async throws {
        let (shell, editor) = try await openShell()
        shell.choosePanelJob(.music, for: editor)
        editor.agentChat.draft = "Keep the last answer."
        editor.playhead = 1.25
        editor.focusedPane = .chat
        for variant in [WorkspaceVariant.stageCentre, .twoPaneFocus, .chatCentre] {
            shell.selectWorkspaceVariant(variant)
            #expect(shell.editor === editor)
            #expect(shell.panelJob(for: editor) == .music)
            #expect(editor.agentChat.draft == "Keep the last answer.")
            #expect(editor.playhead == 1.25)
            #expect(editor.focusedPane == .chat)
            #expect(shell.paneOrder.contains(.chat))
        }
        shell.selectWorkspaceVariant(.twoPaneFocus)
        shell.selectCanvasTab(.viewer)
        #expect(shell.paneOrder.contains(.viewer))
        #expect(shell.paneOrder.contains(.timeline))
        shell.selectCanvasTab(.transcript)
        #expect(shell.paneOrder.contains(.transcript))
        #expect(!shell.paneOrder.contains(.timeline))
    }
    /// The "Five questions" fixture: four kept clips (five-1…five-4) and one suggestion (five-5), 16:9.
    private func project() throws -> Project {
        let shared = try SharedResources.locate()
        let base = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        var project = try DebugExplorer.fiveQuestions(from: base)
        // The debug scene uses a display slug; editing a title upgrades the document and requires its real UUID.
        project.id = base.id
        project.export.aspect = .landscape
        return project
    }
    @Test func leavingCanvasRestoresTheSelectedRegion() async throws {
        let (shell, editor) = try await openShell()
        for (tab, pane) in [(WorkspaceCanvasTab.viewer, EditorPane.viewer), (.transcript, .transcript)] {
            shell.selectWorkspaceVariant(.twoPaneFocus)
            shell.selectCanvasTab(tab)
            editor.focusedPane = .canvas
            shell.selectWorkspaceVariant(.stageCentre)
            #expect(editor.focusedPane == pane)
        }
    }

    @Test func enteringCanvasKeepsTranscriptAndChatFocus() async throws {
        let (shell, editor) = try await openShell()
        shell.choosePanelJob(.transcript, for: editor)
        editor.focusedPane = .chat
        shell.selectWorkspaceVariant(.twoPaneFocus)
        #expect(shell.layout.canvasTab == .transcript)
        #expect(shell.paneOrder.contains(.transcript))
        #expect(editor.focusedPane == .chat)
    }

    @Test(arguments: [WorkspaceVariant.chatCentre, .stageCentre])
    func enteringCanvasRevealsTheFocusedTimeline(variant: WorkspaceVariant) async throws {
        let (shell, editor) = try await openShell()
        shell.selectWorkspaceVariant(.twoPaneFocus)
        shell.selectCanvasTab(.viewer)
        shell.toggleTimeline()
        #expect(!shell.timelineShown)
        shell.selectWorkspaceVariant(variant)
        #expect(shell.timelineShown)
        editor.focusedPane = .timeline

        shell.selectWorkspaceVariant(.twoPaneFocus)

        #expect(shell.layout.canvasTab == .viewer && shell.timelineShown)
    }

    @Test(arguments: [WorkspaceVariant.chatCentre, .stageCentre])
    func enteringCanvasRevealsTheFocusedViewer(variant: WorkspaceVariant) async throws {
        let (shell, editor) = try await openShell()
        shell.selectWorkspaceVariant(.twoPaneFocus)
        shell.selectCanvasTab(.viewer)
        shell.toggleViewerPane()
        try #require(!shell.viewerPaneShown)
        shell.selectWorkspaceVariant(variant)
        try #require(shell.viewerPaneShown)
        editor.focusedPane = .viewer

        shell.selectWorkspaceVariant(.twoPaneFocus)

        #expect(shell.layout.canvasTab == .viewer && shell.viewerPaneShown)
    }

    @Test func canvasTimelineStaysReachableWithTheSplitStageHidden() async throws {
        let (shell, editor) = try await openShell()
        let work = EditorWorkController(model: editor, shell: shell)
        _ = work.view
        for width in [1440, shell.rightColumnCollapseWidth - 1] {
            shell.selectWorkspaceVariant(.chatCentre)
            shell.windowWidth = width
            shell.layout.rightVisible = false
            editor.focusedPane = .timeline
            shell.selectWorkspaceVariant(.twoPaneFocus)
            let state = EditorShellState(shell: shell)
            work.apply(rightVisible: state.rightVisible, timelineVisible: state.timelineVisible,
                       rightOverlay: state.rightOverlay, variant: state.variant, canvasTab: state.canvasTab)
            #expect(shell.paneOrder.contains(.timeline))
            if width < shell.rightColumnCollapseWidth {
                #expect(work.rightOverlay.map { work.canvasSwitcher.isDescendant(of: $0) } == true)
            } else {
                #expect(state.rightVisible)
            }
        }
    }

    @Test func hidingTheCanvasViewerKeepsTheTimelineEditorOpen() async throws {
        let (shell, editor) = try await openShell()
        shell.selectWorkspaceVariant(.twoPaneFocus)
        shell.selectCanvasTab(.viewer)
        shell.selection = .clip("five-1")
        editor.openTimelineEditor(.trim)
        #expect(editor.timelineEditor?.mode == .trim && shell.panelJob(for: editor) == .timelineEdit)

        shell.toggleViewerPane()

        #expect(!shell.viewerPaneShown && shell.timelineShown && shell.layout.canvasTab == .viewer)
        #expect(editor.timelineEditor?.mode == .trim && shell.panelJob(for: editor) == .timelineEdit)
        shell.toggleViewerPane()
        #expect(shell.viewerPaneShown && shell.panelJob(for: editor) == .timelineEdit)
    }

    @Test func liveLayoutActionsAndStateSurviveSwitches() async throws {
        let (shell, editor) = try await openShell()
        let controller = EditorShellController(shell: shell)
        defer { controller.tearDown() }
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1440, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        controller.apply(EditorShellState(shell: shell))
        let work = try #require(controller.editorWork)
        let panel = work.rightColumnHost.view
        shell.choosePanelJob(.music, for: editor)
        editor.agentChat.draft = "Trim the invented pause."
        editor.playhead = 1.25
        let turns = editor.agentChat.turns.map(\.id)
        for width in [960.0, 1280, 1440] {
            shell.windowWidth = width
            for variant in [WorkspaceVariant.stageCentre, .twoPaneFocus, .chatCentre] {
                shell.selectWorkspaceVariant(variant)
                let state = EditorShellState(shell: shell)
                work.apply(rightVisible: state.rightVisible, timelineVisible: state.timelineVisible,
                           rightOverlay: state.rightOverlay, variant: state.variant, canvasTab: state.canvasTab)
                #expect(shell.editor === editor && work.rightColumnHost.view === panel)
                #expect(shell.panelJob(for: editor) == .music)
                #expect(editor.playhead == 1.25 && editor.agentChat.draft == "Trim the invented pause.")
                #expect(editor.agentChat.turns.map(\.id) == turns)
                #expect(shell.paneOrder.contains(.timeline) && shell.paneOrder.contains(.panel))
                #expect(work.timelineToggle.isEnabled && work.timelineToggle.action != nil)
                #expect(work.canvasSwitcher.isHidden != variant.timelineInCanvas)
                if variant.timelineInCanvas {
                    #expect(work.canvasSwitcher.accessibilityLabel() == "Canvas view")
                    #expect(work.canvasSwitcher.action != nil)
                    shell.toggleTimeline()
                    work.apply(rightVisible: state.rightVisible, timelineVisible: shell.timelineShown,
                               rightOverlay: state.rightOverlay, variant: variant, canvasTab: shell.layout.canvasTab)
                    #expect(shell.layout.canvasTab == .viewer && shell.paneOrder.contains(.viewer))
                    #expect(!shell.paneOrder.contains(.timeline))
                    #expect(work.timelineToggle.accessibilityLabel() == "Show Timeline")
                    #expect(shell.panelJob(for: editor) == .music)
                    shell.toggleTimeline()
                    work.apply(rightVisible: state.rightVisible, timelineVisible: shell.timelineShown,
                               rightOverlay: state.rightOverlay, variant: variant, canvasTab: shell.layout.canvasTab)
                    #expect(shell.paneOrder.contains(.timeline))
                    #expect(work.timelineToggle.accessibilityLabel() == "Hide Timeline")

                    #expect(controller.focus(.canvas) && window.firstResponder === work.canvasSwitcher)
                    work.canvasSwitcher.selectedSegment = 1
                    let selectTab = try #require(work.canvasSwitcher.action)
                    #expect(NSApp.sendAction(selectTab, to: work.canvasSwitcher.target, from: work.canvasSwitcher))
                    controller.apply(EditorShellState(shell: shell))
                    #expect(shell.layout.canvasTab == .transcript && shell.panelJob(for: editor) == .transcript)
                    #expect(shell.paneOrder.contains(.transcript) && !shell.paneOrder.contains(.viewer))
                    for _ in 0..<100 {
                        controller.view.layoutSubtreeIfNeeded()
                        if focusTranscript(in: window) { break }
                        await Task.yield()
                    }
                    let transcript = try #require(window.firstResponder as? TranscriptNSTextView)
                    #expect(work.timelineToggle.isEnabled && work.timelineToggle.accessibilityLabel() == "Show Timeline")
                    shell.selectWorkspaceVariant(.chatCentre)
                    controller.apply(EditorShellState(shell: shell))
                    #expect(window.firstResponder === transcript)
                    shell.choosePanelJob(.music, for: editor)
                }
            }
        }
    }

    private func openShell() async throws -> (WorkspaceShell, EditorModel) {
        _ = NSApplication.shared
        let shell = WorkspaceShell(app: AppModel())
        await shell.attachForTesting(VoxClipDocument(project: try project(), demo: true), selection: .fullTake)
        let editor = try #require(shell.editor)
        editor.mediaResolved = true
        editor.refresh()
        return (shell, editor)
    }
    /// `content` laid out offscreen at `size`, and its layout markers.
    private func markers(_ content: some View, size: CGSize) -> [String: CGRect] {
        let host = NSHostingView(rootView: content)
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        return DebugRightColumn.markers(in: host)
    }
    /// `content` in a borderless window that is never shown, so SwiftUI can give it keyboard focus.
    private func windowed(_ content: some View, size: CGSize) -> (NSWindow, NSView) {
        let host = NSHostingView(rootView: content)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        _ = window.makeFirstResponder(host)
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }
    /// Lays `host` out until `done` holds, giving SwiftUI up to 100 turns to apply a change.
    @discardableResult private func settle(_ host: NSView, until done: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if done() { return true }
            await Task.yield()
        }
        return done()
    }

    // MARK: Geometry

    @Test func theViewerIsA169BoxOfTheColumnWidthWithTheFrameFittedInIt() {
        #expect(ViewerSection.boxHeight(forWidth: 404) == 227)
        #expect(ViewerSection.boxHeight(forWidth: 444) == 250)
        #expect(ViewerSection.boxHeight(forWidth: 300) == 169)
        let box = CGSize(width: 404, height: 227)
        #expect(ViewerSection.stageSize(ratio: 16 / 9, in: box) == box)
        // f5: a 9:16 frame is pillarboxed 128 wide.
        #expect(ViewerSection.stageSize(ratio: 9 / 16, in: box) == CGSize(width: 128, height: 227))
        #expect(ViewerSection.stageSize(ratio: 1, in: box) == CGSize(width: 227, height: 227))
        // A wider frame than 16:9 is letterboxed.
        #expect(ViewerSection.stageSize(ratio: 2.39, in: box) == CGSize(width: 404, height: 169))
        // The panel body keeps 160 below the 30 pt header; then the box gives way and pillarboxes 16:9.
        #expect(PanelHost.viewerHeight(width: 404, height: 522) == 227)
        #expect(PanelHost.viewerHeight(width: 404, height: 422) == 227)
        #expect(PanelHost.viewerHeight(width: 324, height: 322) == 132)
        #expect(PanelHost.viewerHeight(width: 404, height: 300) == 110)
        #expect(ViewerSection.stageSize(ratio: 16 / 9, in: CGSize(width: 404, height: 110)) == CGSize(width: 196, height: 110))
    }

    /// The 960 × 600 window minimum with the default timeline leaves the column 324 × 322. The
    /// box gives way so the panel keeps a usable body: Captions' gallery scrolls in more than
    /// two rows' height under its fixed header (it was 4 pt with the full box), and so does
    /// Rewrite's scroll above its footer.
    @Test func deleteInTheStripRemovesTheFocusedKeptClip() async throws {
        let (_, editor) = try await openShell()
        defer { editor.close() }
        try #require(editor.workspaceClipState("five-1") == .kept)
        #expect(editor.actOnWorkspaceClip("five-1", keep: false))
        #expect(!editor.project.edits.clips.contains { $0.id == "five-1" })
    }

    @Test func findClipsTakesTheInlinePanelWithoutClosingRewrite() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        editor.app.settings.values["llm.connector"] = .string("")
        let rewrite = RewriteSession(editor: editor, scope: .selection(3...5), envelope: nil, connector: nil)
        editor.rewrite = rewrite
        try #require(editor.panelTask === rewrite.task)
        try #require(shell.panelJob(for: editor) == .rewrite)
        editor.requestFindClips()
        let size = CGSize(width: 404, height: 525)
        let (window, host) = windowed(PanelHost(model: editor, shell: shell, width: size.width, height: size.height), size: size)
        defer { window.close() }
        #expect(await settle(host) { DebugRightColumn.markers(in: host)["findClips.form"]?.isEmpty == false })
        editor.showFindClips = false
        #expect(await settle(host) { DebugRightColumn.markers(in: host)["findClips.form"] == nil })
        #expect(editor.panelTask === rewrite.task && shell.panelJob(for: editor) == .rewrite)
    }

    @Test func outlineRevealsTranscriptFromAnotherStageTab() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        shell.choosePanelJob(.captions, for: editor)
        let first = try #require(shell.outlineEntries.first)
        shell.choose(.outline(first.id), byClick: false)
        #expect(shell.panelJob(for: editor) == .transcript)
        #expect(editor.outlineScrollWordID == editor.words[first.words.lowerBound].id)
    }

    @Test func theShortestColumnKeepsThePanelUsable() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        let size = CGSize(width: 324, height: 322)
        func measure() async -> (markers: [String: CGRect], viewport: CGRect?) {
            let host = NSHostingView(rootView: PanelHost(model: editor, shell: shell, width: size.width, height: size.height))
            host.frame = CGRect(origin: .zero, size: size)
            await settle(host) { !DebugRightColumn.scrollViews(in: host).isEmpty }
            return (DebugRightColumn.markers(in: host), DebugRightColumn.scrollViews(in: host).first.map { $0.convert($0.bounds, to: host) })
        }
        shell.choosePanelJob(.captions, for: editor)
        let captions = await measure()
        #expect(captions.markers["viewer.box"] == CGRect(x: 0, y: 0, width: 324, height: 132))
        #expect(captions.markers["panel.body"] == CGRect(x: 0, y: 162, width: 324, height: 160))
        let gallery = try #require(captions.viewport)
        // Two 24 pt rows at least; the audit's floor in every state is one (DebugRightColumn.minimumViewport).
        #expect(gallery.height >= 48, Comment(rawValue: "Captions' gallery scrolls in \(gallery)"))

        editor.app.settings.values["voiceLab.enabled"] = .bool(true)
        editor.app.settings.values["voiceLab.betaNoticeAccepted"] = .bool(true)
        editor.rewrite = RewriteSession(editor: editor, scope: .selection(3...5), envelope: nil, connector: nil)
        let rewrite = await measure()
        #expect(rewrite.markers["viewer.box"] == CGRect(x: 0, y: 0, width: 324, height: 132), "no Rewrite compaction")
        let scroll = try #require(rewrite.viewport)
        #expect(scroll.minY >= 162 && scroll.height >= 48, Comment(rawValue: "Rewrite scrolls in \(scroll)"))
    }

    /// No Rewrite compaction: a session leaves the viewer at its size (design.md's 146 pt stage is gone).
    @Test func theViewerKeepsItsSizeWhileRewriteIsOpen() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        editor.app.settings.values["voiceLab.enabled"] = .bool(true)
        editor.app.settings.values["voiceLab.betaNoticeAccepted"] = .bool(true)
        let size = CGSize(width: 404, height: 422)
        let before = markers(PanelHost(model: editor, shell: shell, width: size.width, height: size.height), size: size)
        editor.rewrite = RewriteSession(editor: editor, scope: .selection(3...5), envelope: nil, connector: nil)
        let after = markers(PanelHost(model: editor, shell: shell, width: size.width, height: size.height), size: size)
        for found in [before, after] {
            #expect(found["viewer.box"] == CGRect(x: 0, y: 0, width: 404, height: 227))
            #expect(found["viewer.stage"] == CGRect(x: 0, y: 0, width: 404, height: 227))
            #expect(found["panel.header"] == CGRect(x: 0, y: 227, width: 404, height: 30))
            #expect(found["panel.body"] == CGRect(x: 0, y: 257, width: 404, height: 165))
        }
        #expect(before["panel.job.rewrite"] == nil && after["panel.job.rewrite"] != nil)
    }

    /// notes.md §1 at 1280 × 800 with fresh defaults: viewer 876,38 404 × 227; header 876,265
    /// 404 × 30; body 876,295 404 × 265. Measured in the shell's own tree.
    @Test func workspaceChatHasA420PointMinimum() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        let work = EditorWorkController(model: editor, shell: shell)
        _ = work.view
        #expect(work.columns.splitViewItems.first?.minimumThickness == 420)
    }

    @Test func transcriptIsTheDefaultStageTabAndAVisibleFocusStop() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        #expect(shell.panelJob(for: editor).title == "Transcript")
        #expect(shell.paneOrder.contains(.transcript))
        shell.choosePanelJob(.captions, for: editor)
        #expect(!shell.paneOrder.contains(.transcript))
        #expect(shell.paneOrder.contains(.chat))
        shell.revealTranscript(for: editor, find: true)
        #expect(shell.panelJob(for: editor) == .transcript && editor.findVisible)
    }

    @Test func clipsHaveADedicatedStripInTheTimelineWorkspace() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        let work = EditorWorkController(model: editor, shell: shell)
        func containsClipStrip(_ view: NSView) -> Bool {
            view.identifier?.rawValue == "voxclip.shell.clipStrip" || view.subviews.contains(where: containsClipStrip)
        }
        #expect(containsClipStrip(work.view))
        #expect(editor.workspaceClipState("five-1") == .kept)
        #expect(editor.workspaceClipState("five-5") == .pending)
        shell.choose(.clip("five-5"), byClick: true)
        #expect(editor.activeClip?.id == "five-5")
        #expect(editor.actOnWorkspaceClip("five-5", keep: true))
        #expect(editor.workspaceClipState("five-5") == .kept)
    }

    @Test func theStageRowsLineUpAboveTheSharedTimelineAt1280() async throws {
        let (shell, editor) = try await openShell()
        defer { shell.editor?.close() }
        shell.windowWidth = 1280
        #expect(shell.layout.rightWidth == 380)
        shell.choosePanelJob(.captions, for: editor)
        let controller = EditorShellController(shell: shell)
        defer { controller.tearDown() }
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 1280, height: 800), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        controller.view.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        controller.apply(EditorShellState(shell: shell))
        var regions: [ShellRegion: CGRect] = [:]
        for _ in 0..<200 {
            controller.view.layoutSubtreeIfNeeded()
            regions = DebugShell.regions(in: window)
            if let viewer = regions[.viewer], abs(viewer.width - shell.layout.rightWidth) <= 1,
               regions[.panelBody] != nil, regions[.timeline] != nil { break }
            await Task.yield()
        }
        let projects = try #require(regions[.explorer])
        let stage = try #require(regions[.rightTitle])
        let viewer = try #require(regions[.viewer])
        let header = try #require(regions[.panelHeader])
        let body = try #require(regions[.panelBody])
        let timeline = try #require(regions[.timeline])
        #expect(abs(stage.maxX - 1280) <= 1 && abs(stage.width - 380) <= 1)
        #expect(stage.minX - projects.maxX >= 420)
        for row in [viewer, header, body] {
            #expect(abs(row.minX - stage.minX) <= 1 && abs(row.maxX - stage.maxX) <= 1)
        }
        #expect(abs(stage.maxY - viewer.minY) <= 1 && abs(viewer.maxY - header.minY) <= 1)
        #expect(abs(header.maxY - body.minY) <= 1 && body.height >= 160)
        #expect(abs(timeline.minX - projects.maxX) <= 1 && abs(timeline.maxX - stage.maxX) <= 1)
        #expect(body.maxY <= timeline.minY)
    }

    // MARK: The one tag

    @Test func theStageCarriesOneTag() async throws {
        let shared = try SharedResources.locate()
        // The fixture with one enabled Voice Lab segment.
        let voiced = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/passage-render-v3.voxclip")))
        let segment = try #require(voiced.voiceLab.segments.first { $0.enabled })
        let model = EditorModel(document: VoxClipDocument(project: voiced, demo: true), app: AppModel(), preview: DemoPreviewEngine())
        defer { model.close() }
        model.sourceTime = segment.replace.start + 0.01
        #expect(ViewerSection.tag(for: model, standIn: true) == .aiVoice)
        model.sourceTime = max(0, segment.replace.start - 0.5)
        #expect(ViewerSection.tag(for: model, standIn: true) == .aiModified)
        #expect(ViewerTag.aiVoice.text == "AI voice" && ViewerTag.aiModified.text == "AI modified")

        let (_, plain) = try await openShell()
        defer { plain.close() }
        // The demo stand-in's chip is the tag when nothing is AI; a video shows none.
        #expect(ViewerSection.tag(for: plain, standIn: true) == .media("Demo · no video"))
        #expect(ViewerSection.tag(for: plain, standIn: false) == nil)
        let found = markers(ViewerSection(model: plain, columnWidth: 404), size: CGSize(width: 404, height: 227))
        let stage = try #require(found["viewer.stage"]), tag = try #require(found["viewer.tag"])
        #expect(tag.minX == stage.minX + 10 && tag.minY == stage.minY + 10 && found["viewer.transport"] == nil)
    }

    // MARK: Hover transport

    @Test func theHoverTransportShowsOnlyWithTheTimelineHidden() async throws {
        #expect(!ViewerSection.showsTransport(timelineVisible: true, hovering: true, focused: true, voiceOver: true))
        #expect(!ViewerSection.showsTransport(timelineVisible: false, hovering: false, focused: false, voiceOver: false))
        #expect(ViewerSection.showsTransport(timelineVisible: false, hovering: true, focused: false, voiceOver: false))
        #expect(ViewerSection.showsTransport(timelineVisible: false, hovering: false, focused: true, voiceOver: false))
        #expect(ViewerSection.showsTransport(timelineVisible: false, hovering: false, focused: false, voiceOver: true))

        let (shell, editor) = try await openShell()
        defer { editor.close() }
        let size = CGSize(width: 404, height: 522)
        func transport(hovering: Bool) -> CGRect? {
            markers(PanelHost(model: editor, shell: shell, width: size.width, height: size.height, hovering: hovering), size: size)["viewer.transport"]
        }
        #expect(transport(hovering: true) == nil)
        shell.toggleTimeline()
        #expect(!shell.layout.timelineVisible)
        #expect(transport(hovering: false) == nil)
        // Along the box's bottom edge: a 32 pt bar 8 in from the edges.
        #expect(transport(hovering: true) == CGRect(x: 0, y: 227 - 48, width: 404, height: 48))
        // With the right column hidden too nothing would carry play and the timecode, so the timeline stays.
        shell.toggleTimeline()
        shell.toggleViewer()
        shell.toggleTimeline()
        #expect(!shell.layout.rightVisible && shell.layout.timelineVisible)
    }

    @Test func hoverTimeIncludesTheScopeLengthOnBothAxes() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        for selection in [SidebarItem.fullTake, .clip("five-1")] {
            shell.choose(selection)
            if case .clip(let id) = selection { #expect(editor.activeClip?.id == id) }
            editor.playhead = 12
            editor.sourceTime = 14
            let host = NSHostingView(rootView: ViewerSection(model: editor, columnWidth: 404, timelineVisible: false, hovering: true))
            host.frame = CGRect(x: 0, y: 0, width: 404, height: 227)
            let timeline = NSHostingView(rootView: TimelineReadout(model: editor))
            timeline.frame = CGRect(x: 0, y: 0, width: 160, height: 30)
            for source in [false, true] {
                if editor.showsCuts != source { editor.toggleShowsCuts() }
                let smpte = source ? "00:00:14:00" : "00:00:12:00"
                await settle(timeline) { DebugRightColumn.texts(in: timeline)["timeline.readout"] == smpte }
                #expect(DebugRightColumn.texts(in: timeline)["timeline.readout"] == smpte)
                let expected = "\(durationLabel(source ? 14 : 12)) / \(durationLabel(source ? editor.sourceDuration : editor.duration))"
                await settle(host) { DebugRightColumn.texts(in: host)["viewer.readout"] == expected }
                #expect(DebugRightColumn.texts(in: host)["viewer.readout"] == expected,
                        "\(selection), Source \(source): \(expected)")
            }
        }
    }

    /// The transport is never only a hover target: keyboard focus inside the viewer (the box
    /// that takes its keys, Play, Edited / Source) keeps it, though the pane's own focus
    /// (`isFocused`, the nearest focusable ancestor) is off then.
    @Test func theHoverTransportStaysWhileFocusIsInsideTheViewer() async throws {
        #expect(ViewerSection.showsTransport(timelineVisible: false, hovering: false, focused: false, focusInside: true, voiceOver: false))
        #expect(!ViewerSection.showsTransport(timelineVisible: true, hovering: false, focused: false, focusInside: true, voiceOver: false))
        let (_, editor) = try await openShell()
        defer { editor.close() }
        let size = CGSize(width: 404, height: 227)
        let (window, focused) = windowed(ViewerSection(model: editor, columnWidth: 404, timelineVisible: false).focusing(.box), size: size)
        defer { window.close() }
        let shows = await settle(focused) { DebugRightColumn.markers(in: focused)["viewer.transport"] != nil }
        #expect(shows, "focus on the viewer's box shows the transport")
        let (plainWindow, plain) = windowed(ViewerSection(model: editor, columnWidth: 404, timelineVisible: false), size: size)
        defer { plainWindow.close() }
        await settle(plain) { false }
        #expect(DebugRightColumn.markers(in: plain)["viewer.transport"] == nil, "no focus and no pointer: no transport")
        let (timelineWindow, timeline) = windowed(ViewerSection(model: editor, columnWidth: 404, timelineVisible: true).focusing(.box), size: size)
        defer { timelineWindow.close() }
        await settle(timeline) { false }
        #expect(DebugRightColumn.markers(in: timeline)["viewer.transport"] == nil, "the timeline shows play and the time")
    }

    /// impl-plan V4's named risk, caption drag in the fixed box. A low caption (Clean Subtitle
    /// and Lower Third at y 0.9, Vox Highlight at 0.8) sits under the transport; the bar takes
    /// the pointer only on Play and Edited / Source, so the handle keeps a wide strip on the
    /// bar to press, and the bar steps aside while a caption is dragged. The press itself
    /// needs a real window (DebugViewer's caption drag in -uiSelfTest). The defaults now sit
    /// clear of the feed's bands (design.md §5.1), higher than this, so every shape takes the low
    /// place as a dragged position.
    /// The styles' own positions before the band rule (2026-11-08), as dragged positions.
    static let lowCaptions = ["clean-subtitle": CaptionPosition(x: 0.5, y: 0.9), "lower-third": CaptionPosition(x: 0.06, y: 0.9),
                              "vox-highlight": CaptionPosition(x: 0.5, y: 0.8)]

    @Test func aLowCaptionKeepsAPressableStripUnderTheTransport() async throws {
        #expect(!ViewerSection.showsTransport(timelineVisible: false, hovering: true, focused: true, voiceOver: true, captionDragging: true))
        for style in ["clean-subtitle", "lower-third", "vox-highlight"] {
            for aspect in [AspectRatio.landscape, .portrait, .square] {
                var project = try project()
                project.captions.styleId = style
                project.export.aspect = aspect
                project.captions.positionByAspect[aspect.rawValue] = Self.lowCaptions[style]
                // Not a demo, so the caption can move; nothing is edited here.
                let model = EditorModel(document: VoxClipDocument(project: project, demo: false), app: AppModel(), preview: DemoPreviewEngine())
                defer { model.close() }
                model.mediaResolved = true
                #expect(model.canMoveCaptions)
                let found = markers(ViewerSection(model: model, columnWidth: 404, timelineVisible: false, hovering: true), size: CGSize(width: 404, height: 227))
                let name = Comment(rawValue: "\(style) \(aspect.rawValue): \(found.filter { $0.key.hasPrefix("caption.") || $0.key.hasPrefix("viewer.") })")
                let handle = try #require(found["caption.handle"], name), bar = try #require(found["viewer.transport"], name)
                let play = try #require(found["viewer.play"], name), axis = try #require(found["viewer.axis"], name)
                let inner = bar.insetBy(dx: 8, dy: 8)
                let strip = CGRect(x: max(handle.minX, play.maxX), y: max(handle.minY, inner.minY), width: min(handle.maxX, axis.minX) - max(handle.minX, play.maxX), height: min(handle.maxY, inner.maxY) - max(handle.minY, inner.minY))
                #expect(handle.intersects(inner), name)
                #expect(strip.width >= 44 && strip.height >= 8, name)
            }
        }
    }

    // MARK: The panel's job

    @Test func cyclingToTheCentreChatRequestsComposerFocus() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        editor.app.settings.values["llm.connector"] = .string("claude-code")
        try #require(editor.agentChat.disabledReason == nil)
        let size = CGSize(width: 420, height: 600)
        let (window, host) = windowed(WorkspaceChatRegion(model: editor, shell: shell), size: size)
        defer { window.close() }
        let revision = editor.agentChat.focusRevision
        editor.focusedPane = .tabs
        shell.movePaneFocus(backward: false)
        #expect(editor.focusedPane == .chat)
        let requested = await settle(host) { editor.agentChat.focusRevision == revision + 1 }
        #expect(requested)
    }

    @Test func focusingChatSupersedesPendingTranscriptFocus() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        #expect(editor.wantsTranscriptFocus)
        let revision = editor.agentChat.focusRevision
        shell.focusChat(for: editor)
        #expect(editor.agentChat.focusRevision == revision + 1)
        #expect(!editor.wantsTranscriptFocus && shell.panelJob(for: editor) == .transcript)
        shell.choosePanelJob(.transcript, for: editor)
        #expect(editor.wantsTranscriptFocus)
    }

    @Test(arguments: [PanelJob.rewrite, .makeIt]) func chatCanBeSelectedWithoutDismissingActivePanelWork(_ job: PanelJob) async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        shell.selection = .clip("five-1")
        let clip = try #require(editor.activeClip)
        let lower = try #require(editor.index(clip.startWordId))
        let rewrite = RewriteSession(editor: editor, scope: .selection(lower...(lower + 2)), envelope: nil, connector: nil)
        let run = MakeItRun(clipID: clip.id, cap: nil)
        if job == .rewrite {
            editor.rewrite = rewrite
            shell.choosePanelJob(.captions, for: editor)
            rewrite.task.ask(PanelConfirm(question: "Discard changes?",
                                          cancel: PanelAction(id: "keep", title: "Keep Working") {},
                                          confirm: PanelAction(id: "discard", title: "Discard") {}))
        } else {
            editor.makeIt.insert(run)
        }
        let initialJob = shell.panelJob(for: editor)
        #expect(initialJob == job)
        shell.choosePanelJob(.transcript, for: editor)
        let selectedTab = shell.panelJob(for: editor)
        #expect(selectedTab == .transcript)
        shell.choosePanelJob(job, for: editor)
        let restoredJob = shell.panelJob(for: editor)
        #expect(restoredJob == job)
        let revision = editor.agentChat.focusRevision
        shell.toggleChat(for: editor)
        #expect(!shell.layout.chatVisible)
        shell.focusChat(for: editor)
        #expect(shell.layout.chatVisible && editor.agentChat.focusRevision == revision + 1)
        #expect(shell.panelJob(for: editor) == job)
        if job == .rewrite {
            #expect(rewrite.isOpen && rewrite.task.confirm?.question == "Discard changes?")
        } else {
            #expect(editor.makeIt.shown === run && run.running)
        }
    }

    @Test func theSwitcherShowsOnlyJobsThatCanActAndAJobSwitchIsNoEdit() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        let undo = UndoManager()
        undo.groupsByEvent = false
        editor.undoManager = undo
        editor.app.settings.values["voiceLab.enabled"] = .bool(true)
        editor.app.settings.values["voiceLab.betaNoticeAccepted"] = .bool(true)
        #expect(editor.project.agentThread == nil)
        #expect(PanelJob.available(in: editor) == [.transcript, .captions, .music, .picture, .demo] && shell.panelJob(for: editor) == .transcript)
        shell.choosePanelJob(.music, for: editor)
        #expect(shell.panelJob(for: editor) == .music)
        shell.choosePanelJob(.transcript, for: editor)
        // Rewrite can't be picked while no session can show it.
        shell.choosePanelJob(.rewrite, for: editor)
        #expect(shell.panelJob(for: editor) == .transcript)

        shell.selection = .clip("five-1")
        let lower = try #require(editor.activeClip.flatMap { editor.index($0.startWordId) })
        let session = RewriteSession(editor: editor, scope: .selection(lower...(lower + 2)), envelope: nil, connector: nil)
        editor.rewrite = session
        #expect(PanelJob.available(in: editor) == [.transcript, .captions, .music, .picture, .rewrite, .demo] && shell.panelJob(for: editor) == .rewrite)
        // The switcher shows Captions beside the open session, with no undo step and no document change.
        shell.choosePanelJob(.captions, for: editor)
        #expect(shell.panelJob(for: editor) == .captions && session.isOpen)
        #expect(!undo.canUndo && !editor.document.isDocumentEdited && !editor.document.hasUnautosavedChanges)
        // The pick holds across a tab switch and back.
        shell.selection = .clip("five-2")
        #expect(PanelJob.available(in: editor) == [.transcript, .captions, .music, .picture, .demo] && shell.panelJob(for: editor) == .captions)
        shell.selectTab(.clip("five-1"))
        #expect(editor.rewrite === session && shell.panelJob(for: editor) == .captions)
        shell.choosePanelJob(.rewrite, for: editor)
        #expect(shell.panelJob(for: editor) == .rewrite)
        shell.choosePanelJob(.captions, for: editor)
        // A new session shows Rewrite again, as opening one always has.
        editor.closeRewrite(returnFocus: false)
        #expect(shell.panelJob(for: editor) == .transcript)
        let next = RewriteSession(editor: editor, scope: .selection(lower...(lower + 1)), envelope: nil, connector: nil)
        editor.rewrite = next
        #expect(shell.panelJob(for: editor) == .rewrite)
        // Text Rewrite needs no Voice Lab (impl-plan V13): with it off the job stays.
        editor.app.settings.values["voiceLab.enabled"] = .bool(false)
        #expect(PanelJob.available(in: editor) == [.transcript, .captions, .music, .picture, .rewrite, .demo] && shell.panelJob(for: editor) == .rewrite)
        #expect(!undo.canUndo && !editor.document.isDocumentEdited)
    }

    @Test func timelineEditorsRevealTheInspectorAndReturnWithoutLeakingAcrossClips() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        shell.windowWidth = 1280
        shell.choosePanelJob(.music, for: editor)
        editor.sourceTime = 1
        try editor.addTimelineTitle("Timeline title")
        let title = try #require(editor.timelineEditableEffects.first { $0.text == "Timeline title" })
        editor.finishTimelineEditor(in: shell)
        if shell.viewerShown { shell.toggleViewer() }

        editor.adjustAskClaudeEffect(fromTimeline: title.id)
        #expect(shell.viewerShown && shell.panelJob(for: editor) == .timelineEdit)
        #expect(editor.timelineEffectsOpen && editor.timelineEffectID == title.id && editor.focusedPane == .panel)
        var changed = editor.project
        changed.clipEffects.removeAll { $0.id == title.id }
        editor.replace(changed, name: "Remove title")
        #expect(editor.timelineEffectsOpen && editor.timelineEffectID == nil)
        editor.finishTimelineEditor(in: shell)
        #expect(shell.panelJob(for: editor) == .music && editor.focusedPane == .timeline)

        shell.selection = .clip("five-1")
        editor.openTimelineEditor(.trim)
        #expect(editor.timelineEditor?.mode == .trim && shell.panelJob(for: editor) == .timelineEdit)
        shell.selection = .clip("five-2")
        #expect(editor.timelineEditor == nil && shell.panelJob(for: editor) == .music)
    }

    @Test(arguments: [300, 404, 560]) func captionsHeaderFitsTheActualColumn(width: CGFloat) async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        let size = CGSize(width: width, height: PanelHost.headerHeight)
        let header = PanelHeader(model: editor, shell: shell, job: .captions)
        let controller = NSHostingController(rootView: header)
        let proposed = controller.sizeThatFits(in: size)
        #expect(proposed.width <= width + 0.5)
        let found = markers(header, size: size)
        let frame = try #require(found["panel.header"])
        #expect(abs(frame.width - width) <= 0.5)
    }

    @Test(arguments: [300, 360, 404, 560]) func retimedRewriteKeepsTheSpeedAndPanelControlsInBounds(width: CGFloat) async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        shell.selection = .clip("five-1")
        try #require(editor.setSpeed(1.25))
        let lower = try #require(editor.activeClip.flatMap { editor.index($0.startWordId) })
        editor.rewrite = RewriteSession(editor: editor, scope: .selection(lower...(lower + 2)), envelope: nil, connector: nil)
        #expect(shell.panelJob(for: editor) == .rewrite)
        let size = CGSize(width: width, height: PanelHost.headerHeight)
        let host = NSHostingView(rootView: PanelHeader(model: editor, shell: shell, job: .rewrite))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let frames = DebugRightColumn.markers(in: host)
        let header = try #require(frames["panel.header"])
        #expect(abs(header.width - width) <= 0.5, Comment(rawValue: "\(width) pt: \(frames)"))
        let texts = DebugRightColumn.texts(in: host)
        #expect(texts["panel.speed"] == "1.25×")
        var items = ["title", "speed", "job.transcript", "job.captions", "job.music", "job.picture", "job.rewrite"]
        if width >= 360 {
            #expect(texts["panel.context"] == "Clip 1")
            let context = try #require(frames["panel.context"])
            let labelWidth = ("Clip 1" as NSString).size(withAttributes: [.font: VCType.callout.nsFont()]).width
            #expect(context.width >= labelWidth.rounded(.down))
            items.insert("context", at: 1)
        }
        items.append(frames["panel.more"] == nil ? "job.demo" : "more")
        var previousRight: CGFloat = 0
        for item in items {
            let frame = try #require(frames["panel.\(item)"])
            #expect(frame.width > 0 && frame.minX >= previousRight && frame.maxX <= width, Comment(rawValue: "\(item) at \(width): \(frame)"))
            #expect(frame.minY >= 0 && frame.maxY <= size.height)
            if item.hasPrefix("job.") { #expect(frame.width >= 26 && frame.height >= 22) }
            previousRight = frame.maxX
        }
    }

    /// The header shows the job and the open tab's name, and follows a tab switch and a
    /// Rewrite session in the one panel it heads.
    @Test func theHeaderNamesTheJobAndTheOpenTab() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        #expect(PanelJob.allCases.map(\.title) == ["Transcript", "Captions", "Music", "Look", "Rewrite", "Voice", "Takes", "Director", "Context demo", "Motion", "Export", "Make it postable", "Ask Claude", "Timeline edit"])
        // Music and Picture are already labelled in the switcher. Keep Full Take readable
        // at the narrow inspector size, with both entry points still fully inside the header.
        for job in [PanelJob.music, .picture] {
            let compact = markers(PanelHeader(model: editor, shell: shell, job: job).frame(width: 300), size: CGSize(width: 300, height: 30))
            #expect(compact["panel.title"] == nil)
            let context = try #require(compact["panel.context"])
            let music = try #require(compact["panel.job.music"]), picture = try #require(compact["panel.job.picture"])
            #expect(context.width >= 45 && context.maxX <= music.minX && picture.maxX <= 300)
        }
        let narrow = markers(PanelHeader(model: editor, shell: shell, job: .captions).frame(width: 300), size: CGSize(width: 300, height: 30))
        let narrowMenu = try #require(narrow["panel.menu"])
        let narrowTitle = try #require(narrow["panel.title"])
        #expect(narrowTitle.minX >= 0 && narrowTitle.maxX <= narrowMenu.minX && narrowMenu.maxX <= 300)
        #expect(narrow.keys.allSatisfy { !$0.hasPrefix("panel.job.") })
        let found = markers(PanelHeader(model: editor, shell: shell, job: .captions).frame(width: 404), size: CGSize(width: 404, height: 30))
        #expect(found["panel.header"]?.size == CGSize(width: 404, height: 30))
        #expect(found["panel.job.captions"]?.size == CGSize(width: 26, height: 22))
        let music = try #require(found["panel.job.music"])
        #expect(music.width >= 56 && music.height == 22)
        #expect(found["panel.job.captions"].map { $0.maxX < music.minX } == true)
        let picture = try #require(found["panel.job.picture"])
        #expect(music.maxX < picture.minX && picture.maxX <= 398)
        #expect(found["panel.job.transcript"].map { $0.maxX < music.minX } == true)
        #expect(found["panel.job.demo"] != nil || found["panel.more"] != nil)

        let size = CGSize(width: 404, height: 522)
        let host = NSHostingView(rootView: PanelHost(model: editor, shell: shell, width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        func shown() -> [String?] { let texts = DebugRightColumn.texts(in: host); return [texts["panel.title"], texts["panel.context"]] }
        await settle(host) { shown() == ["Transcript", "Full Take"] }
        #expect(shown() == ["Transcript", "Full Take"])
        shell.selection = .clip("five-1")
        await settle(host) { shown() == ["Transcript", "Clip 1"] }
        #expect(shown() == ["Transcript", "Clip 1"])
        editor.app.settings.values["voiceLab.enabled"] = .bool(true)
        editor.app.settings.values["voiceLab.betaNoticeAccepted"] = .bool(true)
        let lower = try #require(editor.activeClip.flatMap { editor.index($0.startWordId) })
        editor.rewrite = RewriteSession(editor: editor, scope: .selection(lower...(lower + 2)), envelope: nil, connector: nil)
        await settle(host) { shown() == ["Rewrite", "Clip 1"] }
        #expect(shown() == ["Rewrite", "Clip 1"])
        let rewrite = markers(PanelHeader(model: editor, shell: shell, job: .rewrite), size: CGSize(width: 300, height: 30))
        let rewriteHeader = try #require(rewrite["panel.header"])
        #expect(abs(rewriteHeader.width - 300) <= 0.5)
        for item in ["title", "menu"] {
            let frame = try #require(rewrite["panel.\(item)"])
            #expect(frame.width > 0 && frame.minX >= 0 && frame.maxX <= 300)
        }
        #expect(rewrite.keys.allSatisfy { !$0.hasPrefix("panel.job.") })
        shell.selection = .clip("five-2")
        await settle(host) { shown() == ["Transcript", "Clip 2"] }
        #expect(shown() == ["Transcript", "Clip 2"])
    }

    /// impl-plan V4: "the stage label is unchanged". The stage reads as before V4: the scope,
    /// AI speech, then the media state, for Full Take, a clip and a take with AI speech.
    @Test func theStageLabelIsUnchanged() async throws {
        let (shell, editor) = try await openShell()
        defer { editor.close() }
        let host = NSHostingView(rootView: ViewerSection(model: editor, columnWidth: 404))
        host.frame = CGRect(x: 0, y: 0, width: 404, height: 227)
        func label() -> String? { DebugRightColumn.texts(in: host)["viewer.stage"] }
        await settle(host) { label() != nil }
        #expect(label() == "Video preview, full take, demo project, no video")
        shell.selection = .clip("five-1")
        await settle(host) { label() == "Video preview, clip 1, demo project, no video" }
        #expect(label() == "Video preview, clip 1, demo project, no video")

        let shared = try SharedResources.locate()
        let voiced = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/voice-lab/passage-render-v3.voxclip")))
        let model = EditorModel(document: VoxClipDocument(project: voiced, demo: true), app: AppModel(), preview: DemoPreviewEngine())
        defer { model.close() }
        let ai = NSHostingView(rootView: ViewerSection(model: model, columnWidth: 404))
        ai.frame = CGRect(x: 0, y: 0, width: 404, height: 227)
        await settle(ai) { DebugRightColumn.texts(in: ai)["viewer.stage"] != nil }
        // The fixture's clip 1 holds the AI speech.
        #expect(DebugRightColumn.texts(in: ai)["viewer.stage"] == "Video preview, clip 1, contains AI-modified speech, demo project, no video")
        #expect(ViewerSection.stageLabel(for: model) == DebugRightColumn.texts(in: ai)["viewer.stage"])
    }

    // MARK: Playback

    /// The viewer's Back 3 s button is gone (V4), so Playback › Back 3 Seconds works from the
    /// menu wherever focus is, as Forward 3 Seconds does. The J key it shares with Shuttle
    /// Back reaches it only from the transcript, as before.
    @Test func backThreeSecondsWorksFromTheMenuAndJOnlyFromTheTranscript() throws {
        let item = NSMenuItem(title: "Back 3 Seconds", action: nil, keyEquivalent: "j")
        item.keyEquivalentModifierMask = []
        func key(_ characters: String) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0))
        }
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        let elsewhere: [NSResponder?] = [nil, NSView(), NSButton()]
        for responder in elsewhere {
            #expect(AppDelegate.backStepEnabled(item, event: nil, responder: responder))
            #expect(AppDelegate.backStepEnabled(item, event: click, responder: responder))
            // Arrow keys in an open menu are not its key equivalent.
            #expect(AppDelegate.backStepEnabled(item, event: try key(String(UnicodeScalar(NSDownArrowFunctionKey)!)), responder: responder))
            #expect(!AppDelegate.backStepEnabled(item, event: try key("j"), responder: responder))
        }
        #expect(AppDelegate.backStepEnabled(item, event: try key("j"), responder: TranscriptNSTextView()))
    }
}
#endif
