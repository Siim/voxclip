import AppKit
import SwiftUI
import VoxClipCore

@main @MainActor enum VoxClipMain {
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        _ = NSDocumentController.shared
        application.run()
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    /// The opt-in tour's Help item. DebugMenus checks it by this name, so the checklist's
    /// obsolete-workspace search finds only the item itself.
    nonisolated static let tourTitle = "Welcome Tour"
    private let model: AppModel
    init(model: AppModel = AppModel.sharedModel) { self.model = model; super.init() }
    private var bufferedURLs: [URL] = []
    private var settingsWindow: NSWindow?
    private var terminating = false
    private var routingReady = false
    private var compareKeyMonitor: Any?

    func applicationWillFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if AppModel.isTestSession && !CommandLine.arguments.contains("-sceneAudit") && !CommandLine.arguments.contains("-saveBoundaryAudit") && !CommandLine.arguments.contains("-settingsAudit") && !CommandLine.arguments.contains("-voiceRecipeAudit") { NSApp.setActivationPolicy(.prohibited) }
        #endif
        installMenus()
        installCompareKey()
        model.fileRouter.installMovieOpener { [weak self] url in
            guard let self else { return }
            openMovie(url, app: self.model)
        }
        routingReady = true
        model.fileRouter.receive(bufferedURLs)
        bufferedURLs.removeAll()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "-transcriptionConsentAudit"), index + 1 < CommandLine.arguments.count {
            let directory = URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
            Task {
                do {
                    await model.start()
                    guard let shared = model.shared else { throw VoxClipError.sharedResourcesMissing }
                    let fixture = try DemoEditing.loadFixture(shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip"))
                    let results = try await DebugTranscriptionConsent.run(fixture: fixture)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try JSONEncoder().encode(results).write(to: directory.appendingPathComponent("results.json"), options: .atomic)
                    exit(results.allSatisfy(\.passed) ? 0 : 1)
                } catch { fputs("Transcription consent audit failed: \(error)\n", stderr); exit(1) }
            }
            return
        }
        if let index = CommandLine.arguments.firstIndex(where: { ["-layoutAudit", "-captionGalleryAudit"].contains($0) }), index + 1 < CommandLine.arguments.count {
            let directory = URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
            Task {
                await model.start()
                do {
                    let results: [DebugUISuite.Result]
                    if CommandLine.arguments.contains("-claudeModeCaptures") {
                        // Offscreen "Claude does it all" frames A–D (DebugClaudeMode.swift), on the -layoutAudit launch path.
                        results = try await DebugClaudeMode.run(app: model, directory: directory)
                    } else if CommandLine.arguments.contains("-makeItCaptures") {
                        // Offscreen Make it postable states (DebugMakeIt.swift), on the -layoutAudit launch path.
                        results = try await DebugMakeIt.run(app: model, directory: directory)
                    } else if CommandLine.arguments.contains("-creativeProposalCaptures") {
                        results = try await DebugCreativeProposals.run(app: model, directory: directory)
                    } else if CommandLine.arguments.contains("-spacingCaptures") {
                        // Offscreen spacing captures (DebugSpacing.swift), on the -layoutAudit launch path.
                        results = try await DebugSpacing.run(app: model, directory: directory)
                    } else if CommandLine.arguments.contains("-storyClipCaptures") {
                        results = try await DebugStoryClips.run(app: model, directory: directory)
                    } else if CommandLine.arguments.contains("-timelinePerformanceAudit") {
                        // Headless counterpart of the timeline portion of -uiPerformanceTest.
                        // Keep -layoutAudit so AppModel uses the test-session launch path.
                        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                        guard let shared = model.shared else { throw VoxClipError.sharedResourcesMissing }
                        let fixture = try DemoEditing.loadFixture(shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip"))
                        results = try await DebugTimeline.performance(app: model, fixture: fixture, directory: directory)
                    } else {
                        results = CommandLine.arguments[index] == "-captionGalleryAudit"
                            ? try await DebugCaptionGallery.run(app: model, directory: directory)
                            : try await DebugRightColumn.run(app: model, directory: directory)
                    }
                    try JSONEncoder().encode(results).write(to: directory.appendingPathComponent("results.json"), options: .atomic)
                    exit(results.allSatisfy(\.passed) ? 0 : 1)
                } catch { fputs("Layout audit failed: \(error)\n", stderr); exit(1) }
            }
            return
        }
        // The Rewrite smoke (doc/release.md): offscreen, scripted, run before every handed-over test build.
        if let index = CommandLine.arguments.firstIndex(of: "-rewriteSmoke"), index + 1 < CommandLine.arguments.count {
            let directory = URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
            Task {
                await model.start()
                exit(await DebugRewriteSmoke.run(app: model, directory: directory) ? 0 : 1)
            }
            return
        }
        if let index = CommandLine.arguments.firstIndex(where: { ["-round4SelfTest", "-round5SelfTest", "-round6SelfTest"].contains($0) }), index + 1 < CommandLine.arguments.count {
            let directory = URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)
            Task { await model.start(); await DebugRound4.run(app: model, directory: directory) }
            return
        }
        #endif
        model.launch()
        // One app-owned main window, opening on Home (ADR-R29). Projects and movies
        // opened at launch attach to it through the file router.
        #if DEBUG
        if CommandLine.arguments.contains("-uiSelfTest") || CommandLine.arguments.contains("-timelineAudit") {
            MainWindowController.shared.window?.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        }
        #endif
        MainWindowController.shared.show()
        #if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "-voiceTakesDemo"), index + 1 < CommandLine.arguments.count {
            let state = CommandLine.arguments[index + 1]
            Task {
                await model.start()
                do { try await DebugRewriteGeneration.show(state, app: model) }
                catch { model.shell.notice = await model.safeError(error, context: .rewrite) }
            }
        }
        // Crash recovery and accent checks from a bundle.sh build (DebugProbes).
        if !AppModel.isTestSession, DebugProbes.requested { Task { await DebugProbes.run(app: model) } }
        if !AppModel.isTestSession, let index = CommandLine.arguments.firstIndex(of: "-demoProject"), index + 1 < CommandLine.arguments.count {
            Task {
                do {
                    let document = VoxClipDocument(project: try DemoEditing.loadFixture(URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: false)), demo: true)
                    NSDocumentController.shared.addDocument(document)
                    if !(await model.shell.replaceProject(with: document)), !model.shell.holdsForPaidWork(document) { document.close() }
                } catch { model.shell.notice = await model.safeError(error, context: .projectOpen) }
            }
        }
        if AppModel.isTestSession {
            Task {
                await model.start()
                if let position = CommandLine.arguments.firstIndex(of: "-voiceRecipeAudit"), position + 1 < CommandLine.arguments.count {
                    await DebugVoiceRecipe.run(app: model, destination: URL(fileURLWithPath: CommandLine.arguments[position + 1], isDirectory: true))
                } else if CommandLine.arguments.contains("-uiSelfTest") { await DebugUISuite.run(app: model) }
                else if let position = CommandLine.arguments.firstIndex(of: "-timelineAudit"), position + 1 < CommandLine.arguments.count {
                    await DebugTimeline.audit(app: model, directory: URL(fileURLWithPath: CommandLine.arguments[position + 1], isDirectory: true))
                }
                else if let position = CommandLine.arguments.firstIndex(of: "-sceneAudit"), position + 1 < CommandLine.arguments.count {
                    await DebugUISuite.sceneAudit(app: model, destination: URL(fileURLWithPath: CommandLine.arguments[position + 1], isDirectory: true))
                } else if let position = CommandLine.arguments.firstIndex(of: "-saveBoundaryAudit"), position + 1 < CommandLine.arguments.count {
                    await DebugUISuite.saveBoundaryAudit(app: model, destination: URL(fileURLWithPath: CommandLine.arguments[position + 1], isDirectory: true))
                } else if let position = CommandLine.arguments.firstIndex(of: "-settingsAudit"), position + 1 < CommandLine.arguments.count {
                    await DebugUISuite.settingsAudit(app: model, destination: URL(fileURLWithPath: CommandLine.arguments[position + 1], isDirectory: true))
                } else if let position = CommandLine.arguments.firstIndex(of: "-uiPerformanceTest"), position + 1 < CommandLine.arguments.count {
                    await DebugUISuite.performance(app: model, destination: URL(fileURLWithPath: CommandLine.arguments[position + 1], isDirectory: true))
                } else if let position = CommandLine.arguments.firstIndex(of: "-demoCapture"), position + 1 < CommandLine.arguments.count {
                    await DebugUISuite.captureDemo(app: model, destination: URL(fileURLWithPath: CommandLine.arguments[position + 1], isDirectory: true))
                }
            }
        }
        #endif
    }
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }
    /// The Dock icon brings the main window back, also while Settings is open.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let window = MainWindowController.shared.window
        if window?.isVisible != true || window?.isMiniaturized == true { MainWindowController.shared.show() }
        return false
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        if routingReady { model.fileRouter.receive(urls) }
        else { bufferedURLs.append(contentsOf: urls) }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    /// Crash recovery restores the main window from secure-coded state (design §2).
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        // Running work first, as Close Project does; stopping it frees the quit.
        if model.shell.holdsQuit(shown: &shownAtQuit) { return .terminateCancel }
        // An open Rewrite's unused or running paid work asks first, inline in that Rewrite ("Quit VoxClip and discard 3 paid
        // takes (≈ $0.12)?", Keep Working the default), never in an alert; its Discard and Quit discards it and quits again.
        if let session = rewriteHoldingPaidWork {
            askBeforeQuitting(session)
            return .terminateCancel
        }
        terminating = true
        // A clip title still being typed is kept before the documents are reviewed.
        model.shell.endRename()
        // The same settlement as Close Project: every charge gets its receipt, and a paid version or skill draft in flight is
        // stored, before any document is reviewed. Nothing new is bought until the quit is decided.
        let chats = openEditors.compactMap(\.existingAgentChat)
        for chat in chats { chat.holdPurchases() }
        heldForQuit = chats
        model.shell.showPaidVersionWait()
        Task { @MainActor in
            for chat in chats { await chat.settleForLeave() }
            for editor in openEditors { await editor.musicPanel.finishUsing() }
            await model.learnings.paidRequest?.value
            model.shell.endedPaidVersionWait()
            // Work that started while the charges settled, and a paid reply that couldn't be stored, hold the quit too.
            if model.shell.holdsQuit(shown: &shownAtQuit) || showsUnstoredReply() { documentsReviewed(false); return }
            let documents = NSDocumentController.shared.documents.compactMap { $0 as? VoxClipDocument }
            for document in documents { await document.pendingTitleWrite?.value }
            reviewDocuments(self)
        }
        return .terminateLater
    }
    /// AppKit's review of unsaved documents before a quit, answered by `documentsReviewed`; tests replace it.
    var reviewDocuments: @MainActor (AppDelegate) -> Void = { delegate in
        NSDocumentController.shared.reviewUnsavedDocuments(withAlertTitle: "Quit VoxClip?", cancellable: true, delegate: delegate,
            didReviewAllSelector: #selector(AppDelegate.reviewedDocuments(_:didReviewAll:contextInfo:)), contextInfo: nil)
    }
    /// Answers AppKit's wait for the quit; tests replace it, so a test process is never told to quit.
    var replyToTermination: @MainActor (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    /// Quits again after Discard and Quit (`NSApp.terminate`); tests replace it.
    var requestTermination: @MainActor () -> Void = { NSApp.terminate(nil) }
    /// The first open Rewrite, in the main window or any open project, holding unused or running paid work it can ask about.
    var rewriteHoldingPaidWork: RewriteSession? {
        openEditors.lazy.compactMap(\.openRewrite).first(where: \.asksBeforeClosing)
    }
    /// The editors of the main window and of every open project, each once.
    private var openEditors: [EditorModel] {
        let documents = NSDocumentController.shared.documents.compactMap { ($0 as? VoxClipDocument)?.editorModel }
        let main = model.shell.editor
        return [main].compactMap { $0 } + documents.filter { $0 !== main }
    }
    /// Paid work that couldn't be saved holds a quit once. Quitting again after it was shown goes ahead, so there is always
    /// a way out.
    private var shownAtQuit: Set<String> = []
    /// A paid skill draft or learning reply that is only in memory, because its file couldn't be written: tried once more,
    /// then shown with its text and the reason, to copy or to save again without another request (release review R6).
    private func showsUnstoredReply() -> Bool {
        if let id = model.skillsSettings.unstoredPaidDraft(shown: &shownAtQuit) {
            model.skillsSettings.show(id)
            model.settingsPane = "skills"
        } else if let id = model.learnings.unstoredReply(shown: &shownAtQuit) {
            model.learnings.review(id)
        } else { return false }
        showSettings()
        return true
    }
    /// Opens Settings at the pane just chosen; tests replace it.
    var showSettings: @MainActor () -> Void = { openVoxClipSettings() }
    /// The chats whose purchases wait for this quit; they buy again when it is cancelled.
    private var heldForQuit: [AgentChatViewModel] = []
    /// Shows the quit question in `session`, in front: its window, then its project rather than Home, its tab and its job
    /// (`confirmDiscardPaidWork`). Discard and Quit discards that Rewrite at once, so the quit it starts again asks only
    /// about another project's paid work, if any, and never skips it.
    private func askBeforeQuitting(_ session: RewriteSession) {
        let shell = model.shell
        if shell.editor === session.editor { shell.windowController?.window?.makeKeyAndOrderFront(nil) }
        session.confirmDiscardPaidWork(.quit) { [weak self, weak session] in
            guard let self, let session, session.editor.openRewrite === session else { return }
            session.editor.discardRewrite(returnFocus: false)
            requestTermination()
        }
    }
    @objc fileprivate func reviewedDocuments(_ controller: NSDocumentController, didReviewAll: Bool, contextInfo: UnsafeMutableRawPointer?) {
        documentsReviewed(didReviewAll)
    }
    func documentsReviewed(_ all: Bool) {
        guard all else {
            terminating = false
            for chat in heldForQuit { chat.resumePurchases() }
            heldForQuit = []
            replyToTermination(false)
            return
        }
        Task { await model.flushSettings(); replyToTermination(true) }
    }
    func applicationWillTerminate(_ notification: Notification) { model.stopVoiceRecovery(); model.modelLibrary.task?.cancel(); model.speakerModelLibrary.task?.cancel() }

    #if DEBUG
    weak var commandWindowForTesting: NSWindow?
    var commandEventForTesting: NSEvent?
    #endif
    private var commandEvent: NSEvent? {
        #if DEBUG
        if let commandEventForTesting { return commandEventForTesting }
        #endif
        return NSApp.currentEvent
    }
    private var mainWindowIsKey: Bool {
        #if DEBUG
        if let commandWindowForTesting { return commandWindowForTesting === model.shell.windowController?.window }
        #endif
        return NSApp.keyWindow != nil && NSApp.keyWindow === model.shell.windowController?.window
    }
    /// The editor, while it is showing in the key main window.
    private var editor: EditorModel? {
        guard mainWindowIsKey, !model.shell.showsHome else { return nil }
        return model.shell.editor
    }
    private var activeKeyWindow: NSWindow? {
        #if DEBUG
        if let commandWindowForTesting { return commandWindowForTesting }
        #endif
        return NSApp.keyWindow
    }
    /// The key window's shell: the main window's or a Versions window's. The tab commands act on it.
    private var keyShell: WorkspaceShell? {
        (activeKeyWindow?.windowController as? ShellWindowController)?.shell
    }
    /// The editor showing in the key window, the main window's or a Versions window's.
    /// View settings that never write the project (Show Cuts) act on it.
    private var keyEditor: EditorModel? {
        guard let shell = keyShell, !shell.showsHome else { return nil }
        return shell.editor
    }

    @objc private func newProject(_ sender: Any?) { chooseFile(app: model, moviesOnly: true) }
    @objc private func openProject(_ sender: Any?) { chooseFile(app: model) }
    /// ⌘W closes a clip or suggestion tab (impl-plan item 5). On Full Take it closes the
    /// project and shows Home, and on Home it closes the window (design §11).
    @objc private func closeProject(_ sender: Any?) {
        if let shell = keyShell, shell.closesTab { shell.closeTab(shell.tabs.active); return }
        guard mainWindowIsKey else { NSApp.keyWindow?.performClose(sender); return }
        if model.shell.document != nil { Task { await model.shell.closeProject() } }
        else { model.shell.windowController?.window?.performClose(sender) }
    }
    @objc private func showMainWindow(_ sender: Any?) { MainWindowController.shared.show() }
    @objc private func openRecent(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { model.shell.invokeRecentShortcut(url) }
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        model.recentProjects.refresh(model.recent)
        for url in model.recent {
            let item = NSMenuItem(title: model.recentTitle(url), action: #selector(openRecent(_:)), keyEquivalent: "")
            item.representedObject = url
            item.target = self
            menu.addItem(item)
        }
        if menu.items.isEmpty {
            let empty = NSMenuItem(title: "No Recent Projects", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
    }
    @objc private func exportProject(_ sender: Any?) { editor?.activateExportEntry() }
    @objc private func revealMedia(_ sender: Any?) { if let url = editor?.sourceURL { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
    @objc private func settings(_ sender: Any?) { openSettings() }
    func openSettings() {
        if settingsWindow == nil {
            let host = NSHostingController(rootView: SettingsView().environment(model).sceneAccent())
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 620), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.title = "VoxClip Settings"
            window.setAccessibilityIdentifier("voxclip.settings")
            window.contentViewController = host
            window.toolbarStyle = .expanded
            window.center()
            settingsWindow = window
            // A Claude mode card blocked on set-up looks again as Settings closes (design.md §6.7).
            let model = self.model
            _ = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                MainActor.assumeIsolated { model.settingsClosed() }
            }
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    #if DEBUG
    var settingsWindowForTests: NSWindow? { settingsWindow }
    #endif
    private func recordingLineForMenu() -> (EditorModel, RecordingClipLine)? {
        guard let editor = keyEditor,
              let line = Self.recordingLine(for: editor, responder: NSApp.keyWindow?.firstResponder) else { return nil }
        return (editor, line)
    }

    static func recordingLine(for editor: EditorModel, responder: NSResponder?) -> RecordingClipLine? {
        if let transcript = responder as? TranscriptNSTextView, let line = transcript.recordingLineAtCaret {
            return line
        }
        if TimelineItemShortcut.focusedCanvas(responder) != nil,
           let line = editor.recordingClipLines.first(where: { line in
               guard !line.alternatives.isEmpty, let first = editor.index(line.start), let last = editor.index(line.end) else { return false }
               return editor.words[first].start <= editor.sourceTime && editor.sourceTime <= editor.words[last].end
           }) { return line }
        return nil
    }

    @objc private func performEditorCommand(_ item: NSMenuItem) {
        if let shortcut = TimelineItemShortcut(menuTag: item.tag) {
            TimelineItemShortcut.focusedCanvas(NSApp.keyWindow?.firstResponder)?.interaction.handleItemShortcut(shortcut)
            return
        }
        let shell = model.shell
        switch item.tag {
        case 129:
            keyEditor?.openRecordingNotes()
            return
        case 120...122:
            shell.selectWorkspaceVariant(WorkspaceVariant.allCases[item.tag - 120])
            return
        case 100:
            if let window = keyShell, let editor = window.editor { window.focusChat(for: editor) }
            return
        case 101, 102, 103:
            keyEditor?.agentChat.steps = AgentChatViewModel.Steps.allCases[item.tag - 101]
            return
        case 104:
            if let window = keyShell, let editor = window.editor {
                window.focusChat(for: editor, includeSelection: false)
                editor.agentChat.toggleModeMenu()
            }
            return
        case 105:
            if let window = keyShell, let editor = window.editor { window.toggleChat(for: editor) }
            return
        case 106, 107:
            keyEditor?.agentChat.stepProposal(item.tag == 106 ? -1 : 1)
            return
        case 97:
            if let (editor, line) = recordingLineForMenu() { editor.showRecordingLineVersions(line) }
            return
        case 90...96:
            if validateMenuItem(item) { keyEditor?.chooseRecordingShortcut(item.tag - 90) }
            return
        case 13: shell.selection = .home; return
        case 14: if shell.document != nil { shell.selection = .fullTake }; return
        case 16: shell.toggleSidebar(); return
        case 56: if validateMenuItem(item) { shell.toggleTimeline() }; return
        case 64: if let window = keyShell, let editor = window.editor { window.showPicture(for: editor) }; return
        case 78: if validateMenuItem(item), let editor = keyEditor { editor.setLookCompare(!editor.looks.comparing) }; return
        case 63: if let window = keyShell, let editor = window.editor { window.showMusic(for: editor) }; return
        // Tabs work in the key window, a Versions window too (impl-plan V3a).
        case 50, 51: keyShell?.showAdjacentTab(item.tag == 50 ? -1 : 1); return
        // Show Cuts is a view setting, so it works in the key window, a Versions window too.
        case 60: if validateMenuItem(item) { keyEditor?.toggleShowsCuts() }; return
        case 20:
            if validateMenuItem(item) { keyEditor?.zoom(0) }
            return
        case 18, 19:
            guard validateMenuItem(item), let editor = keyEditor else { return }
            let direction = item.tag == 19 ? -1 : 1
            if editor.focusedPane == .timeline { editor.timelineZoomStep += direction }
            else { editor.zoom(Double(direction)) }
            return
        // Commands belong to the active window; Help also works with no project open.
        case 35, 61:
            if let keyShell { keyShell.openCommandPalette() }
            else { MainWindowController.shared.show(); shell.openCommandPalette() }
            return
        case 36: MainWindowController.shared.show(); model.showTour = true; return
        default: break
        }
        guard let editor, validateMenuItem(item) else { return }
        switch item.tag {
        case 1:
            if !MenuCommandIndex.isInvoking, commandEvent?.type == .keyDown { editor.toggleSelectionCut() }
            else { editor.cutSelection() }
        case 2: editor.cutSelection(restore: true)
        case 3: shell.revealTranscript(for: editor); editor.beginCorrection()
        case 4: shell.revealTranscript(for: editor, find: true)
        case 5: shell.revealTranscript(for: editor); editor.findNext()
        case 6: shell.revealTranscript(for: editor); editor.findNext(backward: true)
        case 7: editor.apply(.cutFillers, name: "Cut fillers")
        case 8: editor.apply(.tightenPauses, name: "Tighten pauses")
        case 79: editor.runWorkspaceEdit(.tightenScope)
        case 9: editor.apply(.restoreCuts, name: "Restore cuts")
        case 77: editor.fixCutEdges()
        case 11: editor.showPauses.toggle()
        case 12: shell.toggleViewerPane()
        case 21: editor.transport(" ")
        case 22: editor.transport(" ", shift: true)
        case 23: editor.transport("p")
        case 24: editor.transport("j")
        case 25: editor.transport("k")
        case 26: editor.transport("l")
        case 27: editor.seek(source: 0)
        case 28: editor.seek(source: editor.sourceDuration)
        case 29: editor.makeClip()
        case 30, 31:
            // With timeline focus I and O set the exact range's In and Out at the playhead (issue #41).
            if TimelineItemShortcut.focusedCanvas(NSApp.keyWindow?.firstResponder) != nil { editor.setTimelineRangeEdge(start: item.tag == 30) }
            else { editor.setClipEdge(start: item.tag == 30) }
        case 32: editor.moveClip(-1)
        case 33: editor.moveClip(1)
        case 34: editor.requestFindClips()
        case 37: openRetranscription()
        case 38: editor.rewriteShortcut()
        case 40: if let id = selectedClipID { editor.keep(id) }
        case 41: if let id = selectedClipID { editor.dismiss(id) }
        case 42: editor.keepAll()
        case 43: if let id = selectedClipID { shell.beginRename(id) }
        case 44: if let id = selectedClipID { editor.removeClip(id) }
        case 45: if let id = selectedClipID { editor.presentExport(clipIDs: [id]) }
        case 62: if let id = makeItClipID(editor) { editor.makeItPostable(id) }
        case 65, 66, 67: editor.openWholeClipVoice(whole: item.tag != 67, clipID: editor.project.edits.activeClipId)
        case 46: editor.seek(source: max(0, editor.sourceTime - 3))
        case 47: editor.seek(source: min(editor.sourceDuration, editor.sourceTime + 3))
        case 48: editor.copySelection()
        case 49: editor.findTask?.cancel()
        case 52, 53, 54, 55: editor.setAspect(Self.frameAspects[item.tag - 52])
        default: break
        }
    }
    /// View › Frame (impl-plan V4: the Frame picker left the viewer), in the design's order
    /// 9:16 · 1:1 · 16:9 · Original, tags 52–55.
    static let frameAspects: [AspectRatio] = [.portrait, .square, .landscape, .source]
    /// Clip › Make It Postable acts on the selected row's clip, else the open tab's clip.
    private func makeItClipID(_ editor: EditorModel) -> String? { selectedClipID ?? editor.activeClip?.id }
    private var selectedClipID: String? {
        switch model.shell.selection {
        case .clip(let id): return id
        case .outline: return model.shell.editor?.activeClip?.id
        default: return nil
        }
    }
    @objc private func checkUpdates(_ sender: Any?) {
        if let url = model.update?.htmlURL, url.host == "github.com" { NSWorkspace.shared.open(url) }
        else { Task { await model.checkUpdates(manual: true) } }
    }
    @objc private func privacy(_ sender: Any?) {
        let alert = NSAlert(); alert.messageText = "What Leaves This Mac"; alert.informativeText = privacyCopy; alert.runModal()
    }
    @objc private func revealLogs(_ sender: Any?) { model.revealLogs() }
    @objc private func copyDiagnostics(_ sender: Any?) { Task { copyText(await model.diagnostics()) } }
    private func openRetranscription() {
        editor?.openRetranscription()
    }

    static func retranscriptionWarning(for project: Project) -> String {
        let edits = project.edits
        let counts = [(edits.cutWordIds.count + edits.cutPauseIds.count, "cut"), (edits.corrections.count, "correction"), (edits.clips.count, "clip")]
        let parts = counts.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : "s")" }
        let removed = parts.isEmpty ? "the AI suggestions" : parts.joined(separator: ", ") + " and the AI suggestions"
        return "This replaces the transcript and removes \(removed)."
    }

    /// Holding the backslash key shows the open clip as filmed while it is held, anywhere in the editor but a text field
    /// (looks spec §3.4): the press and the release go to the editor; in a text field the key types.
    func installCompareKey() {
        guard compareKeyMonitor == nil else { return }
        compareKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handleCompareKey(event) == true }
            return handled ? nil : event
        }
    }
    /// True when `event` was the backslash key's press or release and went to Compare.
    func handleCompareKey(_ event: NSEvent) -> Bool {
        let responder = activeKeyWindow?.firstResponder
        if let editor = keyEditor, editor.agentChat.openChange != nil, editor.recordingNotesMode == nil,
           editor.correctionID == nil, Self.compareKeyAllowed(responder),
           event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]),
           let key = event.charactersIgnoringModifiers {
            let action = switch event.keyCode { case 126: "up"; case 125: "down"; case 53: "escape"; case 48: "tab"; default: key.lowercased() }
            let focusInCard = Self.changeCardHasFocus(responder)
            if event.type == .keyDown,
               editor.agentChat.handleChangeKey(action, focusInCard: focusInCard, isRepeat: event.isARepeat) { return true }
            if action == "\\" {
                if event.type == .keyUp { editor.setLookCompare(false) }
                return true
            }
        }
        guard event.type == .keyDown || event.type == .keyUp, event.charactersIgnoringModifiers == "\\",
              event.modifierFlags.isDisjoint(with: [.command, .control, .option]), let editor = keyEditor, editor.correctionID == nil,
              Self.compareKeyAllowed(responder) else { return false }
        if event.type == .keyUp { editor.setLookCompare(false) } else if !event.isARepeat { editor.setLookCompare(true) }
        return true
    }
    /// Tab cycles versions only while focus is inside the open change card; everywhere else Tab stays focus traversal. Only
    /// the current first responder decides: its view is the card's host or inside it (#114 B2).
    static func changeCardHasFocus(_ responder: NSResponder?) -> Bool {
        var current = responder as? NSView
        while let candidate = current {
            if candidate.identifier == ChangeCardHost.identifier { return true }
            current = candidate.superview
        }
        return false
    }
    /// Text fields, other text views and an input method's composition keep the key.
    static func compareKeyAllowed(_ responder: NSResponder?) -> Bool {
        if let input = responder as? any NSTextInputClient, input.hasMarkedText() { return false }
        if responder is NSTextField { return false }
        return !(responder is NSTextView) || responder is TranscriptNSTextView
    }
    /// True when `event` is the press of `item`'s own bare key, as AppKit's key-equivalent match sends it.
    static func isCompareKeyEquivalent(_ item: NSMenuItem, event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown, !item.keyEquivalent.isEmpty, item.keyEquivalentModifierMask.isEmpty else { return false }
        return event.charactersIgnoringModifiers == item.keyEquivalent
    }
    /// True when `event` is a key-down matching `item`'s key equivalent and modifiers, as AppKit's key-equivalent match sends it (#146).
    static func isMenuKeyEquivalent(_ item: NSMenuItem, event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown, !item.keyEquivalent.isEmpty else { return false }
        let significant: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
        guard event.modifierFlags.intersection(significant) == item.keyEquivalentModifierMask.intersection(significant) else { return false }
        return event.charactersIgnoringModifiers?.lowercased() == item.keyEquivalent.lowercased()
    }
    static func focusedControlKeepsKey(_ item: NSMenuItem, responder: NSResponder?) -> Bool {
        guard !item.keyEquivalent.isEmpty, item.keyEquivalentModifierMask.isDisjoint(with: [.command, .control, .option]) else { return false }
        if responder is NSText || responder is NSTextField || responder is NSTableView || responder is NSSlider { return false }
        if responder is NSControl { return true }
        guard responder is NSView, NSApp.isFullKeyboardAccessEnabled || NSWorkspace.shared.isVoiceOverEnabled,
              let role = (NSApp.accessibilityFocusedUIElement as? any NSAccessibilityProtocol)?.accessibilityRole() else { return false }
        return [.button, .checkBox, .radioButton, .radioGroup, .popUpButton, .menuButton, .disclosureTriangle].contains(role)
    }
    /// Back 3 Seconds shares J with Shuttle Back. The J key reaches it only from the
    /// transcript; chosen from the menu it works wherever focus is, like Forward 3 Seconds,
    /// since the viewer has no Back 3 s button (impl-plan V4).
    static func backStepEnabled(_ item: NSMenuItem, event: NSEvent?, responder: NSResponder?) -> Bool {
        guard let event, event.type == .keyDown, !item.keyEquivalent.isEmpty,
              event.charactersIgnoringModifiers?.lowercased() == item.keyEquivalent.lowercased() else { return true }
        return responder is TranscriptNSTextView
    }
    /// Keep, Dismiss, Rename and Remove (tags 40, 41, 43, 44) by their bare Return and Delete act on the Explorer's
    /// row, so those keys reach them only from the Explorer's list: never while text is typed (the clip bar's Ask field,
    /// the transcript, another field), a clip is renamed or an input method composes. Keep Suggestion's hidden ⇧⌘↩, the
    /// clip bar's Keep (impl-plan §3.2, V3b), works from anywhere in the window on a suggestion's tab.
    static func clipRowKeyEnabled(_ item: NSMenuItem, event: NSEvent?, pane: EditorPane, renaming: Bool, responder: NSResponder?, row: SidebarItem? = nil) -> Bool {
        guard !MenuCommandIndex.isInvoking, event?.type == .keyDown, [40, 41, 43, 44].contains(item.tag) else { return true }
        if renaming { return false }
        if let input = responder as? any NSTextInputClient, input.hasMarkedText() { return false }
        guard item.keyEquivalentModifierMask.isDisjoint(with: [.command, .control, .option]) else { return true }
        if case .outline = row { return false }
        return pane == .sidebar && !(responder is NSText)
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(checkUpdates(_:)) {
            item.title = model.update.map { "VoxClip \($0.version) Available…" } ?? "Check for Updates…"
        }
        if item.action == #selector(closeProject(_:)) {
            item.title = keyShell?.closesTab == true ? "Close Tab" : mainWindowIsKey && model.shell.document != nil ? "Close Project" : "Close"
            return NSApp.keyWindow != nil
        }
        if item.action == #selector(performEditorCommand(_:)) {
            if item.tag == 129 { return keyEditor?.capabilities.writable == true }
            if (120...122).contains(item.tag) {
                item.state = model.shell.layout.variant == WorkspaceVariant.allCases[item.tag - 120] ? .on : .off
                return true
            }
            if item.tag == 100 || item.tag == 104 || item.tag == 105 { return keyEditor != nil }
            if item.tag == 106 || item.tag == 107 {
                guard let bar = keyEditor?.agentChat.proposalBar else { return false }
                return (item.tag == 106 ? bar.previousReason : bar.nextReason) == nil
            }
            if (101...103).contains(item.tag) {
                guard let editor = keyEditor else { return false }
                item.state = editor.agentChat.steps == AgentChatViewModel.Steps.allCases[item.tag - 101] ? .on : .off
                return true
            }
            if let shortcut = TimelineItemShortcut(menuTag: item.tag) {
                guard let canvas = TimelineItemShortcut.focusedCanvas(NSApp.keyWindow?.firstResponder) else { return false }
                if shortcut == .snap { item.state = canvas.model.timelineSnapping ? .on : .off }
                if shortcut == .duplicate { return canvas.model.capabilities.edit && !canvas.selectedItemIDs.isEmpty }
                return shortcut == .snap || shortcut == .fit || canvas.model.capabilities.edit
            }
            if item.tag == 38 {
                item.title = editor?.rewriteMenuTitle ?? "Rewrite Full Take"
                item.toolTip = editor?.storyRewriteReason(for: editor?.rewriteScopeNow)
            }
            if [21, 22, 23, 26].contains(item.tag) {
                let stopsAudition = item.tag == 21 && editor?.recordingAuditionTask != nil
                item.toolTip = stopsAudition ? nil : editor?.playbackRecordingHold
                if item.toolTip != nil { return false }
            }
            if item.tag == 77 { item.toolTip = editor?.fixCutEdgesReason }
            switch item.tag {
            case 97: return recordingLineForMenu() != nil
            case 90...96: return keyEditor.map { $0.hasSeveralRecordings && item.tag - 90 <= $0.recordingRegions.count } ?? false
            case 13: return mainWindowIsKey
            case 14: return mainWindowIsKey && model.shell.document != nil
            case 16:
                item.title = model.shell.sidebarShown ? "Hide Sidebar" : "Show Sidebar"
                return mainWindowIsKey
            case 56:
                // While the right column is hidden the timeline carries play and the timecode, so it stays (WorkspaceShell.toggleTimeline).
                let shell = model.shell
                let showing = shell.timelineShown
                item.title = showing ? "Hide Timeline" : "Show Timeline"
                return mainWindowIsKey && shell.editor != nil && !shell.showsHome && (shell.canHideTimeline || !shell.layout.timelineVisible)
            case 35, 36, 61: return true
            case 50, 51: return keyShell.map { $0.tabsShown && $0.tabs.open.count > 1 } ?? false
            case 20, 63: return keyEditor != nil
            case 64: return keyEditor?.project.media.source.video != nil
            case 78:
                // View › Compare with As Filmed (looks spec §3.4): a toggle; holding \ is the key's own path (`handleCompareKey`).
                guard let editor = keyEditor, let panel = editor.lookPanel else { item.state = .off; return false }
                item.state = editor.looks.comparing ? .on : .off
                let reason = panel.compareReason ?? (editor.lookPreviewsAvailable ? nil : "Previews need the source video. Looks still apply when it's back.")
                item.toolTip = reason
                // The bare \ never fires the item: the hold path owns it outside text, and a text field or a correction
                // types it.
                if Self.isCompareKeyEquivalent(item, event: MenuCommandIndex.isInvoking ? nil : commandEvent) { return false }
                return editor.looks.comparing || reason == nil
            case 18, 19:
                let timeline = keyEditor?.focusedPane == .timeline
                item.title = item.tag != 19 ? (timeline ? "Zoom Timeline In" : "Bigger Text") : (timeline ? "Zoom Timeline Out" : "Smaller Text")
                return keyEditor != nil
            case 60:
                guard let editor = keyEditor else { return false }
                item.state = editor.showsCuts ? .on : .off
                return true
            default: break
            }
            guard let editor else { return false }
            if editor.mutationEnabled(item.tag) == false { return false }
            if !MenuCommandIndex.isInvoking, commandEvent?.type == .keyDown, Self.focusedControlKeepsKey(item, responder: NSApp.keyWindow?.firstResponder) { return false }
            if !MenuCommandIndex.isInvoking, item.keyEquivalentModifierMask.isEmpty, !item.keyEquivalent.isEmpty,
               let event = commandEvent, event.charactersIgnoringModifiers?.lowercased() == item.keyEquivalent.lowercased(),
               let transcript = NSApp.keyWindow?.firstResponder as? TranscriptNSTextView, transcript.acceptsWordTyping(event) { return false }
            if !Self.clipRowKeyEnabled(item, event: commandEvent, pane: editor.focusedPane, renaming: model.shell.renaming != nil,
                                       responder: NSApp.keyWindow?.firstResponder, row: model.shell.selection) { return false }
            if [1, 2, 3, 21, 22, 23, 24, 25, 26, 29, 30, 31, 32, 33, 38, 46].contains(item.tag) {
                guard editor.correctionID == nil else { return false }
                let responder = NSApp.keyWindow?.firstResponder
                if let input = responder as? any NSTextInputClient, input.hasMarkedText() { return false }
                if responder is NSTextView && !(responder is TranscriptNSTextView) { return false }
                if responder is NSTextField { return false }
                if responder is NSTableView && ![32, 33].contains(item.tag) { return false }
            }
            // An exact range cuts and restores nothing yet (issue #41), so the menu agrees with the edit bar's disabled Cut range.
            if [1, 2].contains(item.tag), editor.timelineRange != nil { return false }
            switch item.tag {
            case 1, 3: return editor.capabilities.edit && !editor.selectedIDs.isEmpty
            case 29: return editor.capabilities.edit && (!editor.selectedIDs.isEmpty || editor.timelineRangeClipWords != nil)
            case 48: return !editor.selectedIDs.isEmpty
            case 2: return editor.capabilities.edit && (!editor.selectedWordIDs.isDisjoint(with: editor.cutWordIDs) || !editor.selectedPauseIDs.isDisjoint(with: editor.cutPauseIDs))
            case 40, 41: return editor.capabilities.edit && selectedClipID.map(editor.isSuggestion) == true
            case 42: return editor.capabilities.edit && !editor.suggestedClips.isEmpty
            case 49: return editor.finding
            case 43: return selectedClipID.map { !editor.isSuggestion($0) } == true && editor.capabilities.edit
            case 44:
                guard let id = selectedClipID else { item.toolTip = nil; return false }
                // Remove on a clip the chat still proposes waits while a turn can publish, and says why (#114 NM2): the menu shows
                // it disabled with the reason, and the bare Delete key reaches Remove, which refuses and says it aloud (RM2).
                let reason = editor.chatDecisionReason(id)
                item.toolTip = reason
                let fromKey = !MenuCommandIndex.isInvoking && Self.isMenuKeyEquivalent(item, event: commandEvent)
                return !editor.isSuggestion(id) && editor.capabilities.edit && (reason == nil || fromKey)
            case 45:
                guard let id = selectedClipID else { item.toolTip = nil; return false }
                item.toolTip = editor.exportRecordingReason([.clip(id)])
                return !editor.isSuggestion(id) && editor.canExportTarget(.clip(id)) && editor.mediaExportable
            case 62:
                guard let id = makeItClipID(editor) else { return false }
                item.title = editor.makeItTitle(clipID: id).replacingOccurrences(of: "✦ Make it postable", with: "Make It Postable")
                item.toolTip = editor.makeItRecordingReason(id)
                return editor.canMakeItPostable(id)
            case 65, 66, 67:
                let id = editor.project.edits.activeClipId
                let scope = id.map(RewriteScope.clip) ?? .fullTake
                let session = editor.rewrite.flatMap { $0.rewriteScope == scope ? $0 : nil }
                let title: String = switch item.tag {
                case 65: "Revoice Whole Take, with Lip Sync"
                case 66: "Redo Voice and Lip Sync"
                default: "Voice Only the Changed Phrases"
                }
                let price = item.tag == 67 ? session?.wholeClip?.quote?.patchUSD : session?.wholeClip?.quote?.wholeUSD
                item.title = title + (price.map { " · " + VoiceLabCostPresentation.format($0) } ?? "")
                item.toolTip = editor.recordingVoiceRegion(for: scope).flatMap(editor.recordingMissingReason)
                if item.toolTip != nil { return false }
                return item.tag != 66 || WholeClipRevoice.isRevoiced(clipId: id ?? WholeClipRevoice.fullTakeID, in: editor.project)
            case 46: return editor.mediaResolved && Self.backStepEnabled(item, event: commandEvent, responder: NSApp.keyWindow?.firstResponder)
            case 47: return editor.mediaResolved
            case 7: return editor.capabilities.edit && editor.summary.canCutFillers
            case 8: return editor.capabilities.edit && editor.summary.canTighten
            case 79: return editor.workspaceEditReason(.tightenScope) == nil
            case 9: return editor.capabilities.edit && editor.summary.hasEdits
            case 77: return editor.canFixCutEdges
            case 30, 31:
                if TimelineItemShortcut.focusedCanvas(NSApp.keyWindow?.firstResponder) != nil { return !editor.words.isEmpty }
                return editor.capabilities.edit && editor.activeClip != nil
            case 34: return editor.capabilities.ai && !editor.words.isEmpty
            case 11: item.title = editor.showPauses ? "Hide Pauses" : "Show Pauses"
            case 12: item.title = model.shell.viewerPaneShown ? "Hide Viewer" : "Show Viewer"
            case 52, 53, 54, 55:
                item.state = editor.project.export.aspect == Self.frameAspects[item.tag - 52] ? .on : .off
                return editor.capabilities.writable && editor.capabilities.media
            default: return true
            }
        }
        if item.action == #selector(exportProject(_:)) {
            item.title = editor.flatMap { $0.pendingExportTitle($0.exportEntryAspects) } ?? "Export…"
            if let editor, let line = editor.pendingExportLine {
                item.toolTip = editor.exportStartReason(targets: editor.exportEntryTargets, aspects: editor.exportEntryAspects) ?? line
                return editor.capabilities.writable && !editor.document.demo
            }
            item.toolTip = editor?.exportUnavailable
            return editor.map { $0.canExport && $0.exportUnavailable == nil } ?? false
        }
        if item.action == #selector(revealMedia(_:)) { return editor != nil }
        return true
    }
    /// Shared by the installed View menu and the headless menu audit.
    func addZoomCommands(to menu: NSMenu) {
        for (title, tag, key) in [("Bigger Text", 18, "="), ("Bigger Text", 18, "+"), ("Smaller Text", 19, "-"), ("Actual Size", 20, "0")] {
            let item = NSMenuItem(title: title, action: #selector(performEditorCommand(_:)), keyEquivalent: key)
            item.tag = tag; item.target = self; item.keyEquivalentModifierMask = .command
            // Preserve the shifted plus spelling without a second visible action.
            item.isHidden = key == "+"
            item.allowsKeyEquivalentWhenHidden = key == "+"
            menu.addItem(item)
        }
    }
    /// Builds the main menu. Internal so a headless test can check its key equivalents and tags.
    func installMenus() {
        // The windows never tab (`tabbingMode = .disallowed`), so AppKit adds no tab items of
        // its own beside the editor's Show Next Tab and Show Previous Tab (⌃Tab, impl-plan V3a).
        NSWindow.allowsAutomaticWindowTabbing = false
        let main = NSMenu()
        NSApp.mainMenu = main
        func menu(_ title: String) -> NSMenu {
            let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let result = NSMenu(title: title)
            parent.submenu = result
            main.addItem(parent)
            return result
        }
        func add(_ menu: NSMenu, _ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command], tag: Int = 0, target: AnyObject? = nil) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.tag = tag
            item.target = target
            menu.addItem(item)
        }
        func command(_ menu: NSMenu, _ title: String, _ tag: Int, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = [.command]) {
            add(menu, title, #selector(performEditorCommand(_:)), key, modifiers, tag: tag, target: self)
        }
        let app = menu("VoxClip")
        add(app, "About VoxClip", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp)
        add(app, "Check for Updates…", #selector(checkUpdates(_:)), target: self)
        app.addItem(.separator())
        add(app, "Settings…", #selector(settings(_:)), ",", target: self)
        app.addItem(.separator())
        let services = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        services.submenu = NSMenu(title: "Services"); app.addItem(services); NSApp.servicesMenu = services.submenu
        app.addItem(.separator())
        add(app, "Hide VoxClip", #selector(NSApplication.hide(_:)), "h", target: NSApp)
        add(app, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option], target: NSApp)
        add(app, "Show All", #selector(NSApplication.unhideAllApplications(_:)), target: NSApp)
        app.addItem(.separator())
        add(app, "Quit VoxClip", #selector(NSApplication.terminate(_:)), "q", target: NSApp)
        let file = menu("File")
        add(file, "New Project from Video…", #selector(newProject(_:)), "n", target: self)
        add(file, "Open…", #selector(openProject(_:)), "o", target: self)
        let recent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        let recentMenu = NSMenu(title: "Open Recent")
        recentMenu.delegate = self
        recent.submenu = recentMenu
        file.addItem(recent)
        file.addItem(.separator())
        add(file, "Close Project", #selector(closeProject(_:)), "w", target: self)
        add(file, "Save", #selector(NSDocument.save(_:)), "s")
        add(file, "Save As…", #selector(NSDocument.saveAs(_:)), "s", [.command, .shift])
        add(file, "Duplicate", #selector(NSDocument.duplicate(_:)))
        add(file, "Move To…", #selector(NSDocument.move(_:)))
        add(file, "Rename…", #selector(NSDocument.rename(_:)))
        add(file, "Revert to Saved…", #selector(NSDocument.revertToSaved(_:)))
        file.addItem(.separator())
        add(file, "Export…", #selector(exportProject(_:)), "e", target: self)
        add(file, "Reveal Media in Finder", #selector(revealMedia(_:)), target: self)
        let edit = menu("Edit")
        add(edit, "Undo", Selector(("undo:")), "z")
        add(edit, "Redo", Selector(("redo:")), "z", [.command, .shift])
        edit.addItem(.separator())
        add(edit, "Cut", #selector(NSText.cut(_:)), "x")
        add(edit, "Copy", #selector(NSText.copy(_:)), "c")
        add(edit, "Paste", #selector(NSText.paste(_:)), "v")
        add(edit, "Select All", #selector(NSText.selectAll(_:)), "a")
        edit.addItem(.separator())
        command(edit, "Cut Selection", 1, String(UnicodeScalar(NSDeleteCharacter)!), [])
        command(edit, "Restore Selection", 2, String(UnicodeScalar(NSDeleteCharacter)!), [.shift])
        command(edit, "Correct Word", 3, "c", [])
        // Edit › Rewrite {scope} (design.md §8): `validateMenuItem` retitles it for the scope and the AI.
        command(edit, "Rewrite Full Take", 38, "r", [.command, .shift])
        command(edit, "Copy Text", 48)
        command(edit, "Find…", 4, "f")
        command(edit, "Find Next", 5, "g")
        command(edit, "Find Previous", 6, "g", [.command, .shift])
        command(edit, "Cut Fillers", 7, "u", [.command, .option])
        command(edit, "Tighten Pauses", 8, "p", [.command, .option])
        command(edit, "Tighten Scope", 79, "t", [.command, .shift])
        command(edit, "Restore All Cuts", 9, "r", [.command, .option])
        // Always listed; `validateMenuItem` gives the reason it can't run (editing §5.10 "Existing projects").
        command(edit, "Fix Cut Edges", 77)
        command(edit, "Transcribe Again…", 37)
        command(edit, "Split at Playhead", 71, "b")
        command(edit, "Split at Playhead", 71, "b", [])
        edit.items.last?.isHidden = true
        edit.items.last?.allowsKeyEquivalentWhenHidden = true
        command(edit, "Split All at Playhead", 73, "b", [.command, .shift])
        command(edit, "Duplicate Item", 74, "d")
        let view = menu("View")
        let layout = NSMenu(title: "Layout")
        let layoutItem = NSMenuItem(title: "Layout", action: nil, keyEquivalent: "")
        layoutItem.submenu = layout
        view.addItem(layoutItem)
        for (index, variant) in WorkspaceVariant.allCases.enumerated() {
            command(layout, variant.title, 120 + index)
        }
        command(view, "Show Cuts", 60, "c", [.command, .option])
        command(view, "Show Pauses", 11)
        command(view, "Take notes on this recording", 129)
        command(view, "Hide Viewer", 12, "i", [.command, .option])
        let chatItem = NSMenuItem(title: "Chat", action: nil, keyEquivalent: "")
        let chat = NSMenu(title: "Chat")
        chatItem.submenu = chat
        view.addItem(chatItem)
        command(chat, "Focus Composer", 100, "l")
        command(chat, "Mode Menu", 104, "m", [.command, .shift])
        command(chat, "Toggle Chat", 105, "c", [.command, .control])
        command(chat, "Previous Change", 106, "j", [.option])
        command(chat, "Next Change", 107, "k", [.option])
        let stepsItem = NSMenuItem(title: "Steps", action: nil, keyEquivalent: "")
        let steps = NSMenu(title: "Steps")
        stepsItem.submenu = steps
        chat.addItem(stepsItem)
        for (index, option) in AgentChatViewModel.Steps.allCases.enumerated() {
            command(steps, option.rawValue, 101 + index)
        }
        command(view, "Browse Music", 63)
        command(view, "Open Picture", 64)
        command(view, "Compare with As Filmed", 78, "\\", [])
        command(view, "Search or Run a Command…", 61, "k")
        command(view, "Home", 13, "1")
        command(view, "Full Take", 14, "2")
        let recordingItem = NSMenuItem(title: "Transcript Recording", action: nil, keyEquivalent: "")
        let recordingMenu = NSMenu(title: recordingItem.title)
        for number in 0...6 {
            command(recordingMenu, number == 0 ? "All Recordings" : "Recording \(number)", 90 + number, String(number), [.command, .option])
        }
        recordingItem.submenu = recordingMenu
        view.addItem(recordingItem)
        command(view, "Hide Sidebar", 16, "s", [.command, .control])
        command(view, "Hide Timeline", 56, "j")
        let frame = NSMenuItem(title: "Frame", action: nil, keyEquivalent: "")
        let frameMenu = NSMenu(title: "Frame")
        for (offset, aspect) in Self.frameAspects.enumerated() { command(frameMenu, aspect.frameName, 52 + offset, "", []) }
        frame.submenu = frameMenu
        view.addItem(frame)
        addZoomCommands(to: view)
        command(view, "Snapping", 75, "n", [])
        command(view, "Fit Timeline", 76, "z", [.shift])
        add(view, "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])
        let playback = menu("Playback")
        command(playback, "Play/Pause", 21, " ", [])
        command(playback, "Play from Selection", 22, " ", [.shift])
        command(playback, "Preview Cut", 23, "p", [])
        command(playback, "Shuttle Back", 24, "j", [])
        command(playback, "Stop", 25, "k", [])
        command(playback, "Shuttle Forward", 26, "l", [])
        command(playback, "Go to Start", 27, String(UnicodeScalar(NSUpArrowFunctionKey)!), [.command])
        command(playback, "Go to End", 28, String(UnicodeScalar(NSDownArrowFunctionKey)!), [.command])
        command(playback, "Back 3 Seconds", 46, "j", [])
        command(playback, "Forward 3 Seconds", 47)
        let clip = menu("Clip")
        command(clip, "Show Other Versions of This Line", 97, "y", [.command, .option])
        command(clip, "Make Clip from Selection", 29, "k", [.command, .option])
        command(clip, "Find Clips…", 34, "k", [.command, .shift])
        command(clip, "Make It Postable", 62)
        command(clip, "Revoice Whole Take, with Lip Sync", 65)
        command(clip, "Redo Voice and Lip Sync", 66)
        command(clip, "Voice Only the Changed Phrases", 67)
        command(clip, "Cancel Finding Clips", 49, ".")
        command(clip, "Keep Suggestion", 40, String(UnicodeScalar(NSCarriageReturnCharacter)!), [])
        // The clip bar's Keep ⇧⌘↩ on a suggestion's tab (impl-plan §3.2, V3b), a hidden alternate.
        command(clip, "Keep Suggestion", 40, String(UnicodeScalar(NSCarriageReturnCharacter)!), [.command, .shift])
        clip.items.last?.isHidden = true
        clip.items.last?.allowsKeyEquivalentWhenHidden = true
        command(clip, "Dismiss Suggestion", 41, String(UnicodeScalar(NSDeleteCharacter)!), [])
        command(clip, "Keep All Suggestions", 42)
        command(clip, "Rename Clip…", 43, String(UnicodeScalar(NSCarriageReturnCharacter)!), [])
        command(clip, "Remove Clip", 44, String(UnicodeScalar(NSDeleteCharacter)!), [])
        command(clip, "Set Start", 30, "i", [])
        command(clip, "Set End", 31, "o", [])
        command(clip, "Previous Clip", 32, "[", [])
        command(clip, "Next Clip", 33, "]", [])
        command(clip, "Export Clip…", 45)
        let window = menu("Window")
        add(window, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        add(window, "Zoom", #selector(NSWindow.performZoom(_:)))
        add(window, "Toggle Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])
        window.addItem(.separator())
        // The editor's tabs (impl-plan §3.2): ⌃⇧Tab and ⌃Tab, with ⇧⌘[ and ⇧⌘] as hidden alternates.
        command(window, "Show Previous Tab", 50, "\t", [.control, .shift])
        command(window, "Show Next Tab", 51, "\t", [.control])
        for (tag, key) in [(50, "{"), (51, "}")] {
            command(window, tag == 50 ? "Show Previous Tab" : "Show Next Tab", tag, key, [.command])
            window.items.last?.isHidden = true
            window.items.last?.allowsKeyEquivalentWhenHidden = true
        }
        window.addItem(.separator())
        add(window, "VoxClip", #selector(showMainWindow(_:)), target: self)
        window.addItem(.separator())
        NSApp.windowsMenu = window
        let help = menu("Help")
        command(help, "Keyboard Shortcuts", 35, "/")
        command(help, Self.tourTitle, 36)
        add(help, "What Leaves This Mac", #selector(privacy(_:)), target: self)
        add(help, "Reveal Logs", #selector(revealLogs(_:)), target: self)
        add(help, "Copy Diagnostics", #selector(copyDiagnostics(_:)), target: self)
    }
}

let privacyCopy = """
On-device transcription, editing, captions and export stay on this Mac. Your chosen cloud transcription engine receives audio only. Your chosen AI connector receives transcript text only, no audio or video. Installed CLIs use your own sign-in. Model downloads and update checks contact their publishers. No telemetry. Posting is optional and never happens without your click.

Voice Lab (only when you turn it on; each provider action requires your approval):
• Source audio for Clean audio goes to ElevenLabs, only on your click. The input WAV is an evictable local cache; the result stays in this Mac's Voice Lab data folder.
• Consent statement audio goes to ElevenLabs Scribe for the check and IVC as one clone sample. It stays in this Mac's consent record folder until the voice is deleted.
• Training samples (project spans or a read-aloud) go to ElevenLabs IVC. They are temporary: deleted locally after upload or when the sheet closes; hashes are kept.
• Patch text and context text go to ElevenLabs TTS (previous_text / future_text, at most 100 or 300 characters). They stay in the project segment. Speech-check audio goes to ElevenLabs Scribe for QA.
• Lip-sync window video and audio go to fal.ai or sync.so. Remote files are deleted where the API allows; the result stays in this Mac's project Voice Lab folder.
• Speaker embeddings never leave this Mac. They stay in the local consent record.
"""

@MainActor func openVoxClipSettings(pane: String? = nil) {
    if let pane { AppModel.sharedModel.settingsPane = pane }
    (NSApp.delegate as? AppDelegate)?.openSettings()
}

@MainActor func chooseFile(app: AppModel, projectsOnly: Bool = false, moviesOnly: Bool = false) {
    if let url = chooseFileURL(projectsOnly: projectsOnly, moviesOnly: moviesOnly) { openFile(url, app: app) }
}

@MainActor func chooseFileURL(projectsOnly: Bool, moviesOnly: Bool = false) -> URL? {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = projectsOnly ? [.voxclipProject] : moviesOnly ? [.movie] : [.voxclipProject, .movie]
    panel.canChooseDirectories = !projectsOnly
    panel.allowsMultipleSelection = false
    return panel.runModal() == .OK ? panel.url : nil
}
@MainActor func openFile(_ url: URL, app: AppModel) { app.fileRouter.receive([url]) }
/// Imports a movie as a new project in the main window (ADR-R29).
@MainActor func openMovie(_ url: URL, app: AppModel) {
    Task { await app.shell.importVideo(url) }
}
@MainActor func importedDocument(_ url: URL, app: AppModel, clock: ClaudeModeClock = ClaudeModeClock()) async throws -> VoxClipDocument {
    clock.begin(.ingest)
    await app.start()
    var project = try await VoxClipDocument(importing: url).project
    project.captions.styleId = app.string("captions.defaultStyleId", fallback: "vox-highlight")
    project.export = ProjectExport(aspect: AspectRatio(rawValue: app.string("export.defaultAspect", fallback: "source")) ?? .source, quality: ExportQuality(rawValue: app.string("export.quality", fallback: "standard")) ?? .standard, srt: app.bool("export.srt"), folder: nil)
    let breath = app.string("editing.pauseBreath", fallback: "natural")
    project.edits.pauseKeepSeconds = breath == "tight" ? 0.05 : breath == "relaxed" ? 0.3 : 0.15
    let document = VoxClipDocument(project: project)
    document.importClock = clock
    document.setMediaResolved(true)
    return document
}
@MainActor final class FileOpenRouter {
    static func supportsVideo(_ url: URL) -> Bool {
        ["mov", "mp4", "m4v"].contains(url.pathExtension.lowercased())
    }
    private var bufferedMovies: [URL] = []
    private var movieOpener: ((URL) -> Void)?
    var projectOpener: (URL) -> Void = { url in
        Task { await AppModel.sharedModel.shell.openProject(at: url) }
    }
    func installMovieOpener(_ opener: @escaping (URL) -> Void) {
        movieOpener = opener
        let pending = bufferedMovies
        bufferedMovies.removeAll()
        pending.forEach(opener)
    }
    func receive(_ urls: [URL]) {
        for url in urls {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let shell = AppModel.sharedModel.shell
                shell.selection = .home
                shell.cardImport.offer(url)
            } else if url.pathExtension.lowercased() == "voxclip" { projectOpener(url) }
            else if Self.supportsVideo(url) {
                if let movieOpener { movieOpener(url) } else { bufferedMovies.append(url) }
            } else { AppModel.sharedModel.shell.notice = "VoxClip can't open \(url.pathExtension.uppercased()) files on Mac yet. Export the video as MP4 or MOV and try again." }
        }
    }
}
