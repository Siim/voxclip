import AppKit
import Combine
import SwiftUI
import VoxClipCore

/// The sidebar's one selection (design §2). A Recent row is selectable for the arrow
/// keys and Return, and shows Home like the Home row.
enum SidebarItem: Hashable {
    case home, fullTake, clip(String), outline(Int), recent(URL), shelf(String)
    var showsHome: Bool {
        switch self {
        case .home, .recent: true
        case .fullTake, .clip, .outline, .shelf: false
        }
    }
}

/// The window's layout (impl-plan §3.4): which shell regions show and how big they are.
/// Per window. The sizes the user drags are kept for every project under `ui.layout.*`;
/// showing, hiding and window resizes never store one. None of it is an undo step or a
/// document change.
enum WorkspaceVariant: String, CaseIterable {
    case chatCentre, stageCentre, twoPaneFocus

    var title: String {
        switch self {
        case .chatCentre: "Chat Centre"
        case .stageCentre: "Stage Centre"
        case .twoPaneFocus: "Two-Pane Focus"
        }
    }

    var stageBeforeChat: Bool { self == .stageCentre }
    var timelineInCanvas: Bool { self == .twoPaneFocus }
}

enum WorkspaceCanvasTab: String, CaseIterable {
    case viewer = "Viewer + Timeline", transcript = "Transcript"
}

@MainActor @Observable final class WorkspaceLayout {
    @ObservationIgnored var prefersChatWidth: () -> Bool = { false }
    @ObservationIgnored private let app: AppModel
    var explorerVisible = true
    var rightVisible = true
    var timelineVisible = true
    var chatVisible = true
    /// The timeline panel's Maximize (impl-plan V9): it takes the work area down to the
    /// columns' minimum, until Maximize again or a drag of its edge. Per window, not kept.
    var timelineMaximized = false
    /// The window's content width, which the right column's starting width follows.
    var windowWidth = 1280.0
    /// The work area's height above the status bar, which the timeline's starting height follows.
    var workHeight = 776.0
    init(app: AppModel) { self.app = app }

    static let explorerWidthKey = "ui.layout.explorerWidth"
    static let variantKey = "ui.layout.variant"
    static let rightWidthKey = "ui.layout.rightWidth"
    static let timelineHeightKey = "ui.layout.timelineHeight"
    static let trackHeightKey = "ui.layout.trackHeight"
    /// The pre-v2 right-column width, which a saved settings file may still hold.
    static let retiredRightWidthKey = "ui.rightColumnWidth"
    /// Removes the pre-v2 right-column width from loaded settings (impl-plan item 18).
    /// True when there was one, so the settings are saved without it.
    static func retireLegacyKeys(_ values: inout [String: JSONValue]) -> Bool {
        values.removeValue(forKey: retiredRightWidthKey) != nil
    }
    static let explorerRange = Double(VCTokens.sizeSidebarMin)...Double(VCTokens.sizeSidebarMax)
    static let rightRange = Double(VCTokens.sizeRightColumnMin)...Double(VCTokens.sizeRightColumnMax)
    static let chatWideBreakpoint = 1200.0
    static let chatMinimum = 420.0
    static let projectsRailWidth = 56.0
    static let timelineDefault = 346.0
    static let timelineCompactDefault = 300.0
    static let timelineRange = Double(ShellMetrics.timelineMinimum)...640.0
    /// impl-plan §3.5: the panel starts at its default or 40% of the work area's height, whichever is less.
    static let timelineShare = 0.4
    /// Fits the eight-lane timeline beside a 16:9 viewer when possible, capped at 40% of the work area.
    @MainActor static func defaultTimelineHeight(workHeight: Double, rightWidth: Double) -> Double {
        let reserve = Double(ShellMetrics.titleRow) + Double(ViewerSection.boxHeight(forWidth: CGFloat(rightWidth)))
            + Double(PanelHost.headerHeight) + Double(PanelHost.bodyMinimum)
        let start = min(timelineDefault, max(timelineCompactDefault, (workHeight - reserve).rounded(.down)))
        return min(start, (workHeight * timelineShare).rounded(.down))
    }

    /// The right column's width when the user never dragged it (impl-plan item 18):
    /// 404 + (W − 1280) × 0.25 within 300–560, so 404 at 1280 and 444 at 1440, narrowed
    /// toward 300 so the editor keeps its minimum beside an Explorer `explorer` wide (0
    /// while it is collapsed).
    static func rightColumnWidth(windowWidth: Double, explorer: Double = Double(VCTokens.sizeSidebarIdeal)) -> Double {
        fitted(Double(VCTokens.sizeRightColumnIdeal) + (windowWidth - 1280) * 0.25, windowWidth: windowWidth, explorer: explorer)
    }
    /// `width` within 300–560, narrowed so the editor keeps `minimumTranscriptPane` (604).
    private static func fitted(_ width: Double, windowWidth: Double, explorer: Double) -> Double {
        let room = windowWidth - explorer - WorkspaceShell.minimumTranscriptPane
        return min(width, max(room, rightRange.lowerBound)).clamped(to: rightRange)
    }
    /// The Explorer pane's width: where the user last dragged its divider, else 224.
    var explorerWidth: Double { app.number(Self.explorerWidthKey, fallback: Double(VCTokens.sizeSidebarIdeal)).clamped(to: Self.explorerRange) }
    var usesCompactPanelMenu: Bool { windowWidth < Self.chatWideBreakpoint && prefersChatWidth() }
    var variant: WorkspaceVariant { WorkspaceVariant(rawValue: app.string(Self.variantKey)) ?? .chatCentre }
    var canvasTab: WorkspaceCanvasTab = .viewer
    var canvasViewerVisible = true
    var canvasTimelineVisible = true
    var projectsRailThickness: Double {
        !explorerVisible && (usesCompactPanelMenu || (variant.timelineInCanvas && prefersChatWidth())) ? Self.projectsRailWidth : 0
    }
    var projectsNavigationWidth: Double { explorerVisible ? explorerWidth : projectsRailThickness }
    private var narrowChatWidth: Double? { usesCompactPanelMenu ? 360 : nil }
    var rightMinimumWidth: Double { narrowChatWidth ?? Self.rightRange.lowerBound }

    /// The right column's width: where the user last dragged its divider, else its starting
    /// width for this window. Either is narrowed so the editor keeps its minimum beside the
    /// Explorer while it shows; a wider window gives a dragged width back.
    var rightWidth: Double {
        if variant != .chatCentre && prefersChatWidth() {
            let room = windowWidth - projectsNavigationWidth - 1
            let targetChat = variant.stageBeforeChat ? (usesCompactPanelMenu ? 435.0 : 484.0) : (room * 0.4475).rounded(.down)
            return max(rightMinimumWidth, room - max(Self.chatMinimum, targetChat))
        }
        if let narrowChatWidth { return narrowChatWidth }
        let explorer = explorerVisible ? explorerWidth : 0
        if prefersChatWidth() {
            let width = app.number(Self.rightWidthKey, fallback: 380).clamped(to: Self.rightRange)
            return min(width, max(380, windowWidth - explorer - 600))
        }
        let startingWidth = Self.rightColumnWidth(windowWidth: windowWidth, explorer: explorer)
        return Self.fitted(app.number(Self.rightWidthKey, fallback: startingWidth), windowWidth: windowWidth, explorer: explorer)
    }
    /// The timeline panel's height below its top edge: where the user last dragged that
    /// edge, else enough for the eight lanes within 40% of the work area.
    var timelineHeight: Double {
        // Maximized: everything but the columns' minimum and the 1 pt edge.
        if timelineMaximized { return (workHeight - Double(ShellMetrics.topMinimum) - 1).clamped(to: Self.timelineRange) }
        let start = Self.defaultTimelineHeight(workHeight: workHeight, rightWidth: rightVisible ? rightWidth : 0)
        return app.number(Self.timelineHeightKey, fallback: start).clamped(to: Self.timelineRange)
    }
    func rememberExplorerWidth(_ width: Double) { app.set(Self.explorerWidthKey, .number(width.rounded().clamped(to: Self.explorerRange))) }
    func rememberRightWidth(_ width: Double) { app.set(Self.rightWidthKey, .number(width.rounded().clamped(to: Self.rightRange))) }
    /// A drag of the timeline's edge also ends Maximize.
    func rememberTimelineHeight(_ height: Double) {
        timelineMaximized = false
        app.set(Self.timelineHeightKey, .number(height.rounded().clamped(to: Self.timelineRange)))
    }
    /// Lane height in the timeline (notes.md §6, impl-plan V9): the one the user
    /// last picked, kept for every project, else M.
    var trackHeight: TrackHeight {
        get { TrackHeight(rawValue: app.string(Self.trackHeightKey)) ?? .medium }
        set { app.set(Self.trackHeightKey, .string(newValue.rawValue)) }
    }
}

/// State of the one main window (ADR-R29): the open project, its editor, the sidebar
/// selection and the window's layout. It is the only owner of `EditorModel`
/// instances. Each project stays a `VoxClipDocument`, attached to the main window's
/// controller while it is open and detached before it closes.
@MainActor @Observable final class WorkspaceShell {
    let app: AppModel
    let cardImport: CardImport
    private(set) var document: VoxClipDocument? {
        didSet { groupedLocation = document?.fileURL?.standardizedFileURL }
    }
    /// Where the open project's file was when its groups last followed it.
    @ObservationIgnored private var groupedLocation: URL?
    private(set) var editor: EditorModel?
    var selection: SidebarItem = .home {
        didSet {
            if selection.showsHome != oldValue.showsHome { fitColumns() }
            if selection != oldValue { followSelection() }
        }
    }
    /// The shell's regions and sizes (impl-plan V1a).
    let layout: WorkspaceLayout
    /// The editor's tabs in this window (impl-plan V3a), Full Take only until the open
    /// project's clips open theirs.
    let tabs = EditorTabs()
    /// The panel job picked in the right column's switcher (impl-plan V4, §3.4), until the
    /// project closes; `panelJob(for:)` reads it.
    var panelChoice: PanelJobChoice?
    /// The job the Export job was opened from, where its Done goes back to (VX); with
    /// `panelChoice`, the right panel's whole host state.
    var exportReturnJob = PanelJob.transcript
    /// Below `explorerCollapseWidth` (1,128) the Explorer shows over the editor on request
    /// (impl-plan §3.5): the Explorer toggle, View > Show Sidebar and Find Clips. Escape or
    /// a click on a row hides it again.
    var sidebarOverlay = false
    /// Groups + shows the group name field until a group is created or Escape (design.md §3.4).
    var creatingGroup = false
    var groupNotice: GroupNotice?
    var shelfFilter = ShelfFilterSession<ShelfBookmark>()
    var shelfFocus: SidebarItem?
    var repairID: String?
    /// The listed file the last click is opening.
    @ObservationIgnored var openingListed: (url: URL, click: Task<Void, Never>)?
    var repairError: String?
    var recoveryUndo: ShelfUndo?
    var recoverySaving = false
    @ObservationIgnored var recoveryTimer: Task<Void, Never>?
    var groupFeedback: String?
    @ObservationIgnored var groupNoticeTask: Task<Void, Never>?
    /// The manual group whose name is being edited in its header.
    var renamingGroup: String?
    /// A project row being dragged inside the panel; a member's drag reveals the remove target.
    var projectDrag: ProjectGroupDrag?
    /// The group or remove target a drag is over.
    var dropTarget: GroupDropTarget?
    @ObservationIgnored var dragWatch: Task<Void, Never>?
    @ObservationIgnored var dragEscapeMonitor: Any?
    @ObservationIgnored var restoreDragSource: (() -> Void)?
    /// Below 904 the right column shows over the editor's trailing edge on request: Show
    /// Viewer (⌥⌘I) and the right-column toggle. Escape or Hide Viewer hides it again.
    var rightOverlay = false
    private var chatViewerHidden = false
    /// The clip whose title is being typed in the sidebar, and the typed title. Leaving
    /// the project and Quit keep it before edits freeze (design §6.2).
    var renaming: String?
    var renameDraft = ""
    /// Whether a take paragraph's words (a range of word indices) hold a change that waits for a review: the Outline's
    /// green dot. `attach` points it at the editor's proposal (V14), so Keep and Undo take the dot away.
    var outlineHasPendingHunk: ((Range<Int>) -> Bool)?
    var notice: String?
    /// A file is being dragged over the window.
    var dropTargeted = false
    /// Home's project search, kept while the editor shows.
    var homeQuery = ""
    /// The window's content width; the narrow-width rule runs when it changes.
    var windowWidth: Double {
        get { layout.windowWidth }
        set {
            let old = layout.windowWidth
            layout.windowWidth = newValue
            if abs(newValue - old) > 0.5 { fitColumns() }
        }
    }
    /// The in-window command field (⌘K), also on Home.
    var showCommandPalette = false
    private(set) var commandPaletteRequest = 0
    func openCommandPalette() { showCommandPalette = true; commandPaletteRequest += 1 }
    /// The right column was collapsed by the window's width, not by the user.
    @ObservationIgnored private var rightHiddenByWidth = false
    /// The Explorer was collapsed by the window's width, not by the user.
    @ObservationIgnored private var explorerHiddenByWidth = false
    /// The editor column's minimum width (impl-plan §3.5): the 80 gutter, a 480 measure and
    /// 44 of trailing padding. It counts the 1 pt dividers on either side, which belong to
    /// the editor's rows (ShellRegion).
    static let minimumTranscriptPane = 604.0
    /// Below this window width the right column collapses (impl-plan §3.5, full screen and
    /// Split View): the editor's minimum and the right column's, 904.
    static let rightCollapseWidth = minimumTranscriptPane + WorkspaceLayout.rightRange.lowerBound
    /// Below this window width the Explorer collapses to its overlay: the Explorer's width
    /// beside both minimums, 1,128 with a 224 Explorer.
    var explorerCollapseWidth: Double { layout.prefersChatWidth() ? WorkspaceLayout.chatWideBreakpoint : layout.explorerWidth + Self.rightCollapseWidth }
    var rightColumnCollapseWidth: Double { Self.rightCollapseWidth }
    var compactChat: Bool { layout.rightVisible && layout.prefersChatWidth() && windowWidth < 1040 }
    /// The widest the Explorer's divider can be dragged in this window: the room left beside
    /// the editor's and the right column's minimums (296 at 1200), within 220–320. So a drag
    /// never moves `explorerCollapseWidth` past the window's width, and the docked Explorer
    /// stays docked.
    var explorerMaximumWidth: Double { (windowWidth - Self.rightCollapseWidth).clamped(to: WorkspaceLayout.explorerRange) }
    /// The AppKit F6 stops of this window's shell (EditorShellController).
    @ObservationIgnored weak var chromeFocus: ShellChromeFocus?
    private(set) var importProgress: String?
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var groupSuggestionObservation: AnyCancellable?
    @ObservationIgnored private var groupSuggestionTask: Task<Void, Never>?
    @ObservationIgnored private var consideredGroupSuggestions: Set<String> = []
    private(set) var projectGroupOffer: ProjectGroupOffer?
    #if DEBUG
    func showProjectGroupOfferForTesting(_ offer: ProjectGroupOffer) { projectGroupOffer = offer }
    #endif
    @ObservationIgnored weak var windowController: NSWindowController?
    /// The attached editor's start: media resolution, probe and the first preview load.
    @ObservationIgnored private(set) var started: Task<Void, Never>?
    @ObservationIgnored private var closeReply: CloseReply?
    @ObservationIgnored private var leaving = false
    @ObservationIgnored private var openingProject = false
    private(set) var pendingRecovery: VoxClipDocument?
    @ObservationIgnored private var additionalRecoveries: [VoxClipDocument] = []
    @ObservationIgnored private var retryingRecovery = false
    /// Bumped when the open project's title follows its file's new name.
    private var titleRevision = 0
    #if DEBUG
    /// Treats the next leave-boundary save as failed (DebugPersistence).
    @ObservationIgnored var injectSaveFailure = false
    #endif

    init(app: AppModel, cardImport: CardImport = CardImport()) {
        self.app = app
        self.cardImport = cardImport
        layout = WorkspaceLayout(app: app)
        layout.prefersChatWidth = { [weak self] in
            self?.editor != nil && self?.showsHome == false
        }
        tabs.hasWork = { [weak self] tab in
            guard let self else { return false }
            return dirtyTabs.contains(tab) || (editor?.openRewrite.map { $0.isOpen && $0.project.edits.activeClipId == tab.clipID } ?? false)
        }
    }

    /// No project is open.
    var isHome: Bool { document == nil }
    var hasHomeProjects: Bool {
        !app.recent.isEmpty || !app.projectImports.isEmpty || app.projectGroups.entries.contains { !$0.projects.isEmpty }
    }
    /// First run (no projects) without a staged card import.
    var showsFirstRun: Bool { cardImport.folder == nil && !hasHomeProjects }
    /// True while First run highlights its Bring your footage card inline on drag-over (no open project).
    var showsStartScreen: Bool { isHome && showsFirstRun }
    /// The detail area shows Home: no project is open, or the Home row or a Recent row
    /// is selected.
    var showsHome: Bool { document == nil || selection.showsHome }
    var isImporting: Bool { importTask != nil }

    /// The open project's name (design §2): `Project.title`, else the file name, so an
    /// untitled import reads as its video and never "Untitled".
    var projectTitle: String {
        _ = titleRevision
        return document.map { Self.projectTitle($0.project, fileURL: $0.fileURL) } ?? "VoxClip"
    }
    /// The one title rule for the window, the sidebar and Home: `Project.title`, else the
    /// file name, else the video's name, else "VoxClip".
    nonisolated static func projectTitle(_ project: Project, fileURL: URL?) -> String {
        if let title = project.title, !title.isEmpty { return title }
        if let fileURL { return fileURL.deletingPathExtension().lastPathComponent }
        let path = project.media.source.absolutePath
        return path == "/" || path.isEmpty ? "VoxClip" : URL(fileURLWithPath: path, isDirectory: false).deletingPathExtension().lastPathComponent
    }
    /// The window title: "VoxClip" while Home is selected (design §7).
    var title: String { showsHome ? "VoxClip" : projectTitle }
    /// Save As, Rename or Move gave the open project's title the file's new name.
    func documentTitleDidChange(_ changed: VoxClipDocument) {
        guard changed === document else { return }
        titleRevision += 1
        windowController?.window?.title = title
    }
    /// The open project was saved or autosaved: crash recovery records an untitled
    /// project's autosave and nothing for a saved one (design §2).
    func documentRestorationChanged(_ changed: VoxClipDocument) {
        guard changed === document else { return }
        if let url = changed.fileURL {
            // Groups follow the file when it is saved somewhere new. Saving a copy in place moves no member that names another file.
            let id = changed.project.id, file = url.standardizedFileURL, old = groupedLocation?.path
            if file != groupedLocation {
                repairGroupPaths { $0.repairMembers { $0.id == id && ($0.path == nil || $0.path == old) ? file.path : nil } }
                groupedLocation = file
            }
            if let folder = changed.projectImportFolder {
                app.recordProjectImport(changed.project, at: url, folder: folder)
                changed.projectImportFolder = nil
            } else {
                app.updateProjectImportPath(id: changed.project.id, to: url)
            }
        }
        (windowController as? MainWindowController)?.restorationDidChange()
    }
    /// Crash recovery (design §2): reopens a never-saved project's autosave in place of
    /// the open project.
    @discardableResult func reopenAutosave(_ url: URL) async -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        if showsRecovered(url) { return true }
        do {
            let (reopened, _) = try await NSDocumentController.shared.reopenDocument(for: nil, withContentsOf: url, display: false)
            guard let next = reopened as? VoxClipDocument else { return false }
            if next.autosavedContentsFileURL == nil { next.autosavedContentsFileURL = url }
            if closesRecoveredCopy(next) { return true }
            guard await replaceProject(with: next) else { retainRecovery(next); return false }
            // Like an import, the recovered project asks to be kept or deleted when it closes.
            if !next.isDocumentEdited { next.markEdited() }
            return true
        } catch {
            notice = await app.safeError(error, context: .projectOpen)
            return false
        }
    }
    /// Crash recovery can reach one autosave twice: through AppKit's document recovery
    /// and through the main window's restorable state. The open project keeps it, and
    /// the second copy closes without touching the file.
    func closesRecoveredCopy(_ copy: VoxClipDocument) -> Bool {
        guard copy !== document, copy.fileURL == nil, let url = copy.autosavedContentsFileURL, showsRecovered(url) else { return false }
        copy.autosavedContentsFileURL = nil
        copy.updateChangeCount(.changeCleared)
        copy.close()
        return true
    }
    private func showsRecovered(_ url: URL) -> Bool {
        guard let document, document.fileURL == nil else { return false }
        return document.autosavedContentsFileURL?.standardizedFileURL == url.standardizedFileURL
    }

    func retainRecovery(_ recovered: VoxClipDocument) {
        // It waits open for the open Rewrite's paid-work question, which decides what happens to it (`replaceProject`).
        guard !holdsForPaidWork(recovered) else { return }
        guard recovered.fileURL == nil, recovered.autosavedContentsFileURL != nil else { recovered.close(); return }
        guard recovered !== pendingRecovery, !additionalRecoveries.contains(where: { $0 === recovered }) else { return }
        if pendingRecovery == nil { pendingRecovery = recovered }
        else { additionalRecoveries.append(recovered) }
    }

    func resumePendingRecovery() async {
        guard !isImporting, !leaving, !retryingRecovery, let recovered = pendingRecovery else { return }
        retryingRecovery = true
        defer { retryingRecovery = false }
        guard await replaceProject(with: recovered) else { return }
        if !recovered.isDocumentEdited { recovered.markEdited() }
        pendingRecovery = additionalRecoveries.isEmpty ? nil : additionalRecoveries.removeFirst()
    }

    // MARK: Renaming a clip

    func beginRename(_ id: String) {
        guard editor?.capabilities.edit == true else { return }
        let clips: [ClipRange] = editor?.project.edits.clips ?? []
        guard let clip = clips.first(where: { (candidate: ClipRange) -> Bool in candidate.id == id }) else { return }
        renameDraft = clip.title ?? ""
        renaming = id
    }
    /// Ends the inline rename. Return, a click elsewhere, a selection change, leaving the
    /// project and Quit keep the typed title; Escape keeps the old one.
    func endRename(keep: Bool = true) {
        guard let id = renaming else { return }
        renaming = nil
        if keep { editor?.renameClip(id, to: renameDraft) }
    }

    // MARK: Opening and leaving projects

    /// Imports a movie as a new untitled project and opens it in place of the open one.
    func importVideo(_ url: URL) async {
        guard importTask == nil else { notice = Self.busyCopy; return }
        let clock = ClaudeModeClock()
        clock.begin(.ingest)
        // A file opened from Finder or the Dock shows its progress in the main window,
        // even if that window was closed or minimised.
        windowController?.window?.makeKeyAndOrderFront(nil)
        let task = Task { [weak self] in
            guard let self else { return }
            importProgress = "Importing video…"
            defer { importProgress = nil; importTask = nil }
            do {
                let imported = try await importedDocument(url, app: app, clock: clock)
                try Task.checkCancellation()
                imported.projectImportFolder = url.deletingLastPathComponent()
                NSDocumentController.shared.addDocument(imported)
                let opened: @MainActor () async -> Void = { [weak self] in
                    guard let self else { return }
                    // An untitled import is an edited document, so leaving it later
                    // shows the system keep/delete prompt.
                    imported.markEdited()
                    suggestProjectGroup(for: imported)
                    await started?.value
                    // Keep the cache under its limit after each import, once the new project holds its lease (architecture §8.2).
                    app.requestCacheEviction()
                }
                // An open Rewrite's paid work asks first, and the import waits open for the answer: Discard and Close opens it.
                guard await replaceProject(with: imported, fromImport: true, attached: opened, refused: { imported.close() }) else {
                    if !holdsForPaidWork(imported) { imported.close() }
                    return
                }
                await opened()
            } catch is CancellationError {
            } catch { notice = await app.safeError(error, context: .importMedia) }
        }
        importTask = task
        await task.value
        await resumePendingRecovery()
    }
    func cancelImport() { importTask?.cancel() }

    private func canOpenCardProject(at url: URL?) -> Bool {
        guard let url, cardImport.owns(url) else { return true }
        notice = "This recording is still being worked on. Open it once the card finishes."
        return false
    }

    /// Opens a project file without a window of its own and replaces the open project
    /// with it. Opening the project that is already open selects Full take.
    @discardableResult func openProject(at url: URL) async -> Bool {
        cancelOpening(except: url)
        // An earlier click that was cancelled lets go of the window first.
        while switchingProject, openingListed?.url == url.standardizedFileURL, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) }
        guard !Task.isCancelled, canOpenCardProject(at: url) else { return false }
        windowController?.window?.makeKeyAndOrderFront(nil)
        if let open = document?.fileURL, open.standardizedFileURL == url.standardizedFileURL {
            app.noteRecent(url, opened: true)
            editor?.recordSummary(opened: true)
            followOpenProject()
            selection = .fullTake
            return true
        }
        // The import replaces the open project when it finishes (checklist step 3.1).
        guard !isImporting else { notice = Self.busyCopy; return false }
        guard canBeginProjectSwitch() else { return false }
        do {
            let (opened, alreadyOpen) = try await openDocumentForSwitch(at: url)
            guard let next = opened as? VoxClipDocument else { return false }
            let refused: @MainActor () -> Void = { if !alreadyOpen { next.close() } }
            guard !Task.isCancelled else { refused(); return false }
            let rememberLocation: @MainActor () async -> Void = { [weak self] in
                self?.app.noteRecent(url, opened: true)
                self?.app.updateProjectImportPath(id: next.project.id, to: url)
            }
            if await replaceProject(with: next, attached: rememberLocation, refused: refused) {
                await rememberLocation(); return true
            }
            if !holdsForPaidWork(next) { refused() }
            return false
        } catch {
            notice = await app.safeError(error, context: .projectOpen)
            return false
        }
    }

    private func openDocumentForSwitch(at url: URL) async throws -> (NSDocument, Bool) {
        let outgoing = editor
        endRename()
        openingProject = true
        outgoing?.projectSwitchLocked = true
        defer { outgoing?.projectSwitchLocked = false; openingProject = false }
        return try await NSDocumentController.shared.openDocument(withContentsOf: url, display: false)
    }

    /// A Recent row (design §3.4 and §7): opens the project, or Locate… when its video is
    /// missing or can't be read.
    func openRecent(_ url: URL, expectedProjectID: String? = nil) async {
        if let expectedProjectID {
            let id = await Task.detached(priority: .userInitiated) { try? JSONProjectStore.decode(Data(contentsOf: url)).id }.value
            guard id == expectedProjectID, !Task.isCancelled else { app.recentProjects.recheckFailed(); return }
        }
        let status = app.recentProjects.status(url)
        if status == .missing || status == .unreadable { await locateMedia(for: url) } else { await openProject(at: url) }
    }

    /// Locate… on a recent project whose video is missing: opens it in place, then
    /// runs the relink flow. Cancelling leaves it open in its missing-media state.
    func locateMedia(for url: URL) async {
        guard await openProject(at: url) else { return }
        await started?.value
        if !Task.isCancelled { editor?.locateMedia() }
    }

    /// The leave boundary (design §2): the open project freezes, saves and closes, then
    /// `next` is attached. Opening the project that is already open selects Full take.
    /// Returns false, with an inline notice, when the open project stays. Only the
    /// running import may replace the project while it imports.
    /// An open Rewrite with paid work asks first (`leave`), and `next` waits open for the answer, even an untitled one with
    /// no file or autosave: its caller doesn't close it while `holdsForPaidWork(next)`. Discard and Close discards the
    /// Rewrite and attaches this same `next`, then runs `attached`, what the caller does after a replace; a refusal then
    /// (busy, a cancelled save), Keep Working, or another leave asking instead runs `refused`, what the caller does with a
    /// refused project (by default `retainRecovery`: an untitled autosave is kept for later, anything else closes).
    @discardableResult func replaceProject(with next: VoxClipDocument, fromImport: Bool = false,
                                           attached: (@MainActor () async -> Void)? = nil,
                                           refused: (@MainActor () -> Void)? = nil) async -> Bool {
        cancelOpening(except: next.fileURL)
        if next === document { selection = .fullTake; return true }
        guard !next.isVersion, canOpenCardProject(at: next.fileURL) else { return false }
        guard canBeginProjectSwitch() else { return false }
        let outgoing = editor
        endRename()
        outgoing?.projectSwitchLocked = true
        defer { outgoing?.projectSwitchLocked = false }
        guard await cardImport.snapshotIsCurrent(next) else {
            notice = "The project changed before it opened. Open it again to load the saved version."
            return false
        }
        let refuse: @MainActor () -> Void = refused ?? { [weak self] in self?.retainRecovery(next) }
        let waiting = PaidWorkWaiting(document: next, refused: refuse) { [weak self] in
            guard let self else { return }
            if await replaceProject(with: next, attached: attached, refused: refuse) { await attached?() }
            else if !holdsForPaidWork(next) { refuse() }
        }
        guard await leave(fromImport: fromImport, waiting: waiting) else { return false }
        attach(next)
        return true
    }

    /// Close Project (⌘W): the same boundary, leaving the shell on Home.
    @discardableResult func closeProject() async -> Bool {
        cancelOpening()
        guard document != nil else { return true }
        guard editor?.projectSwitchLocked != true else { notice = busyNotice; return false }
        guard await leave(waiting: PaidWorkWaiting(document: nil, refused: {}) { [weak self] in _ = await self?.closeProject() }) else { return false }
        selection = .home
        return true
    }
    /// A leave that waits on the open Rewrite's paid-work question: the project that would replace the open one (none for
    /// Close Project), what its caller does with it refused, and the leave again once the creator chose Discard and Close.
    struct PaidWorkWaiting {
        let document: VoxClipDocument?
        let refused: @MainActor () -> Void
        let retry: @MainActor () async -> Void
    }
    /// The leave waiting on the paid-work question, which holds its project open (`holdsForPaidWork`).
    @ObservationIgnored private var paidWorkWaiting: PaidWorkWaiting?
    /// `next` waits open for the open Rewrite's paid-work question: its caller must not close it as refused.
    func holdsForPaidWork(_ next: VoxClipDocument) -> Bool { paidWorkWaiting?.document === next }
    /// Lets go of the leave waiting on the question (Keep Working, or another leave asking): its project is refused.
    private func releasePaidWorkWaiting() {
        guard let waiting = paidWorkWaiting else { return }
        paidWorkWaiting = nil
        if let next = waiting.document, next !== document { waiting.refused() }
    }

    /// A project closed outside the shell, for example by a test. Detaching first keeps
    /// the main window open on Home.
    func documentWillClose(_ closing: VoxClipDocument) {
        guard closing === document, let editor else { return }
        detach(closing, editor)
        selection = .home
    }

    static let busyCopy = "Finish the current task first."
    /// Shown while a leave waits for a paid version's receipt and audio; its action stops the request.
    static let finishingPaidVersion = "Finishing the paid version before this project closes."
    private var waitsForPaidVersion: Bool {
        guard let chat = editor?.existingAgentChat else { return false }
        return chat.purchasesHeld && chat.generatingOfferID != nil
    }
    private var busyNotice: String { waitsForPaidVersion ? Self.finishingPaidVersion : Self.busyCopy }
    /// Shows why a leave of the open project waits; `endedPaidVersionWait` takes the line away.
    func showPaidVersionWait() { if waitsForPaidVersion { notice = Self.finishingPaidVersion } }
    func endedPaidVersionWait() { if notice == Self.finishingPaidVersion { notice = nil } }

    private enum ProjectLeaveBlocker {
        case chat, approval, makeIt, music, voice, voiceSave, matchingVoice, rewrite, export

        var message: String {
            switch self {
            case .chat: "Wait for Chat to finish or stop it before leaving this project."
            case .approval: "Answer or decline the key approval in Chat before leaving this project."
            case .makeIt: "Wait for Make It to finish saving its results, or stop it after the current step."
            case .matchingVoice: "Wait for the matching voice to finish saving before leaving this project."
            case .rewrite: "Wait for Rewrite to finish saving its results, or stop it in Rewrite."
            case .export: "Wait for the export to finish saving, or cancel it before leaving this project."
            case .music: "Wait for the music to finish saving before leaving this project."
            case .voice: "Wait for the voice request to finish saving, or stop it and let it settle."
            case .voiceSave: "Save the paid audio in the Change Voice panel before leaving this project."
            }
        }
    }

    private var projectLeaveBlocker: ProjectLeaveBlocker? {
        guard let editor else { return nil }
        if editor.agentChat.isRunning { return .chat }
        if case .approvalRequired = editor.agentChat.status { return .approval }
        if editor.claudeMode.running || editor.makeIt.active != nil || !editor.makeIt.queue.isEmpty { return .makeIt }
        if editor.pendingVideoVoiceMatches > 0 { return .matchingVoice }
        if editor.openRewrite?.workInProgress == true { return .rewrite }
        if editor.exporting { return .export }
        if editor.musicPanel.isUsing { return .music }
        if let voice = editor.voiceChange {
            if voice.busy { return .voice }
            if !voice.canClose { return .voiceSave }
        }
        return nil
    }

    /// Quit asks what Close Project asks: while work runs in the open project that must finish or be stopped first, its
    /// window comes forward with the reason and its Stop (release review R8). Paid audio that couldn't be saved holds a quit
    /// once, by its ID in `shown`: with nothing running to stop, quitting again is the way out.
    func holdsQuit(shown: inout Set<String>) -> Bool {
        guard let blocker = projectLeaveBlocker else { return false }
        if case .voiceSave = blocker, let voice = editor?.voiceChange, !shown.insert(voice.recoveryID.uuidString).inserted { return false }
        notice = blocker.message
        windowController?.window?.makeKeyAndOrderFront(nil)
        return true
    }

    private var switchingProject: Bool { openingProject || leaving || editor?.projectSwitchLocked == true }
    private func canBeginProjectSwitch() -> Bool {
        if switchingProject { notice = busyNotice; return false }
        if let blocker = projectLeaveBlocker { notice = blocker.message; return false }
        return true
    }

    var leaveNoticeAction: String? {
        if waitsForPaidVersion, notice == Self.finishingPaidVersion { return "Stop Generating" }
        guard let blocker = projectLeaveBlocker, notice == blocker.message else { return nil }
        switch blocker {
        case .chat: return "Stop Chat"
        case .approval: return "Decline Approval"
        case .makeIt: return "Stop Make It"
        case .voice: return "Stop Voice Request"
        case .music, .voiceSave, .matchingVoice, .rewrite, .export: return nil
        }
    }

    func stopWorkFromLeaveNotice() {
        if waitsForPaidVersion, notice == Self.finishingPaidVersion { editor?.agentChat.paidVersions.stop(); return }
        guard let editor, let blocker = projectLeaveBlocker, notice == blocker.message else { return }
        switch blocker {
        case .chat: editor.agentChat.stop()
        case .approval:
            if case .approvalRequired(let approval) = editor.agentChat.status {
                Task { await editor.agentChat.respond(approval, allow: false) }
            }
        case .makeIt: editor.stopMakeIt()
        case .voice: editor.voiceChange?.cancel()
        case .music, .voiceSave, .matchingVoice, .rewrite, .export: break
        }
    }

    /// The right column's width for this window: dragged, else its starting width.
    var rightWidth: Double { layout.rightWidth }
    /// Shows a hidden sidebar for its Find Clips callout and progress (design §6.2). Below
    /// 1,128 it shows as the overlay (impl-plan §3.5); a docked Explorer already shows.
    func revealSidebar() {
        guard !layout.explorerVisible else { return }
        if windowWidth < explorerCollapseWidth { sidebarOverlay = true; return }
        explorerHiddenByWidth = false
        layout.explorerVisible = true
    }
    /// View > Show Sidebar and Hide Sidebar (⌃⌘S) and the Explorer toggle. A docked Explorer
    /// hides at any width; a hidden one shows as the overlay below 1,128.
    func toggleSidebar() {
        if layout.explorerVisible { explorerHiddenByWidth = false; layout.explorerVisible = false; return }
        if windowWidth < explorerCollapseWidth { sidebarOverlay.toggle(); return }
        explorerHiddenByWidth = false
        layout.explorerVisible = true
    }
    var sidebarShown: Bool { layout.explorerVisible || sidebarOverlay }
    var takingRecordingNotes: Bool { editor?.recordingNotesMode != nil }
    var stageColumnShown: Bool { takingRecordingNotes || (layout.variant.timelineInCanvas ? windowWidth >= rightColumnCollapseWidth : layout.rightVisible) }
    var stageOverlayShown: Bool { !takingRecordingNotes && (layout.variant.timelineInCanvas ? !stageColumnShown : rightOverlay) }
    /// The right column shows, in its column or over the editor.
    var viewerShown: Bool { stageColumnShown || stageOverlayShown }
    func selectWorkspaceVariant(_ variant: WorkspaceVariant) {
        guard layout.variant != variant else { return }
        let leavingCanvasFocus = layout.variant.timelineInCanvas && !variant.timelineInCanvas
            && (chromeFocus?.paneHoldingFocus() ?? editor?.focusedPane) == .canvas
        if variant.timelineInCanvas {
            let focused = chromeFocus?.paneHoldingFocus() ?? editor?.focusedPane
            if focused == .timeline { layout.canvasTimelineVisible = true }
            if focused == .viewer { layout.canvasViewerVisible = true }
            let focusIsMedia = focused == .viewer || focused == .timeline
            layout.canvasTab = !focusIsMedia && editor.map { panelJob(for: $0) == .transcript } == true ? .transcript : .viewer
        }
        app.set(WorkspaceLayout.variantKey, .string(variant.rawValue))
        fitColumns()
        if leavingCanvasFocus, let editor {
            let preferred: EditorPane = layout.canvasTab == .transcript ? .transcript : .viewer
            editor.focusedPane = [preferred, .timeline, .panel, .chat].first(where: paneOrder.contains) ?? .chat
            editor.paneFocusRequest += 1
        }
    }

    func selectCanvasTab(_ tab: WorkspaceCanvasTab) {
        layout.canvasTab = tab
        if !viewerShown { toggleViewer() }
        if tab == .transcript, let editor { choosePanelJob(.transcript, for: editor) }
    }

    func showsViewerPane(for job: PanelJob) -> Bool {
        if takingRecordingNotes { return true }
        if layout.variant.timelineInCanvas { return layout.canvasTab == .viewer && layout.canvasViewerVisible }
        return job != .transcript || !chatViewerHidden
    }
    var viewerPaneShown: Bool { viewerShown && (editor.map { showsViewerPane(for: panelJob(for: $0)) } ?? true) }
    var timelineShown: Bool {
        !takingRecordingNotes && (layout.variant.timelineInCanvas ? layout.canvasTab == .viewer && layout.canvasTimelineVisible : layout.timelineVisible)
    }
    var canHideTimeline: Bool { layout.variant.timelineInCanvas || layout.rightVisible && viewerPaneShown }
    /// This window's F6 stops (impl-plan §3.2): a hidden Explorer, right column or timeline is none.
    var paneOrder: [EditorPane] {
        let canvas = layout.variant.timelineInCanvas
        let ordered = EditorPane.order(explorerVisible: sidebarShown || layout.projectsRailThickness > 0,
                                       viewerVisible: viewerShown, timelineVisible: timelineShown,
                                       variant: layout.variant)
        return ordered
            .filter { $0 != .viewer || viewerPaneShown }
            .filter { $0 != .chat || layout.chatVisible }
            .filter { $0 != .transcript || viewerShown && (!canvas || layout.canvasTab == .transcript) && editor.map { panelJob(for: $0) == .transcript } == true }
    }
    /// A row the user chose in the sidebar list. A click on a row also hides the overlay
    /// sidebar (design §3.7); the arrow keys leave it open.
    func choose(_ row: SidebarItem, byClick: Bool = NSApp.currentEvent.map { $0.type == .leftMouseDown || $0.type == .leftMouseUp } ?? false) {
        if case .clip(let id) = row, let editor, editor.project.edits.clips.contains(where: { $0.id == id }) {
            tabs.openPreview(editor.isSuggestion(id) ? .suggestion(id) : .clip(id))
        }
        if selection == row, case .outline(let index) = row { scrollToOutline(index) }
        selection = row
        if byClick { sidebarOverlay = false; cancelOpening() }
    }
    func toggleViewerPane() {
        if layout.variant.timelineInCanvas {
            layout.canvasViewerVisible = !viewerPaneShown
            if layout.canvasViewerVisible { selectCanvasTab(.viewer) }
            return
        }
        if let editor, panelJob(for: editor) == .transcript {
            if viewerShown {
                chatViewerHidden.toggle()
                if chatViewerHidden { layout.timelineVisible = true }
                return
            }
            chatViewerHidden = false
        }
        toggleViewer()
    }
    /// The right-column toggle. Below 904 the right
    /// column shows over the editor instead (impl-plan §3.5). From 1,128 up both columns fit
    /// beside the Explorer, because the right column narrows toward 300 first.
    func toggleViewer() {
        if windowWidth < rightColumnCollapseWidth {
            if rightOverlay, let editor { app.voiceLabSession.leaveVoiceControls(owner: editor) }
            rightOverlay.toggle(); return
        }
        rightHiddenByWidth = false
        if layout.rightVisible { hideRightColumn() } else { layout.rightVisible = true }
    }
    /// The timeline toggle in the title row, the panel's Hide and View › Hide Timeline (⌘J).
    /// Play and the timecode are never lost (notes.md §1): the timeline panel carries them,
    /// and while it is hidden the viewer's hover transport does (impl-plan V4). With the right
    /// column hidden too nothing would, so the panel does not hide then.
    func toggleTimeline() {
        if layout.variant.timelineInCanvas {
            if layout.canvasTab == .viewer { layout.canvasTimelineVisible.toggle() }
            else {
                layout.canvasTimelineVisible = true
                selectCanvasTab(.viewer)
            }
            return
        }
        guard canHideTimeline || !layout.timelineVisible else { return }
        layout.timelineVisible.toggle()
    }
    /// Hides the right column, and with it the viewer's hover transport, so the timeline
    /// panel shows to carry play and the timecode.
    private func hideRightColumn() {
        if let editor { app.voiceLabSession.leaveVoiceControls(owner: editor) }
        layout.rightVisible = false
        if !layout.timelineVisible { layout.timelineVisible = true }
    }
    /// The narrow-size rule (impl-plan §3.5): below 1,128 the Explorer collapses and shows
    /// over the editor on request; below 904 (full screen or Split View) the right column
    /// does the same. Each comes back as the window widens, unless the user hid it. An
    /// overlay shown on request stays until Escape, a row choice or a hide; when its column
    /// fits again it docks there, because showing it was the user's last request.
    func fitColumns() {
        if windowWidth < explorerCollapseWidth {
            if layout.explorerVisible { layout.explorerVisible = false; explorerHiddenByWidth = true }
        } else if sidebarOverlay || explorerHiddenByWidth {
            sidebarOverlay = false
            explorerHiddenByWidth = false
            layout.explorerVisible = true
        }
        guard !layout.variant.timelineInCanvas else { return }
        if windowWidth < rightColumnCollapseWidth {
            if layout.rightVisible { hideRightColumn(); rightHiddenByWidth = true }
        } else if rightOverlay || rightHiddenByWidth {
            rightOverlay = false
            rightHiddenByWidth = false
            layout.rightVisible = true
        }
    }
    /// Escape in this window (MainWindow): with focus outside an open overlay it hides the
    /// overlays and is used up, before the focused view's own Escape, which in the transcript
    /// would leave the clip. Focus inside an overlay gives Escape to it first (its controls,
    /// then the overlay itself); composing text and a text field's editor keep theirs.
    func dismissOverlaysOnEscape(in window: NSWindow) -> Bool {
        guard sidebarOverlay || rightOverlay else { return false }
        let responder = window.firstResponder
        if let input = responder as? any NSTextInputClient, input.hasMarkedText() { return false }
        if let text = responder as? NSTextView, text.isFieldEditor { return false }
        if chromeFocus?.overlayHoldsFocus() == true { return false }
        sidebarOverlay = false
        rightOverlay = false
        return true
    }

    /// The leave boundary's first question: an open Rewrite holding unused or running paid work asks inline, in that Rewrite
    /// ("Close the project and discard 3 paid takes (≈ $0.12)?", Keep Working the default), before anything freezes, saves
    /// or closes, and the leave returns false, with `waiting`'s project held open. The question comes forward out of Home
    /// (`confirmDiscardPaidWork`), where an open, an import or a recovered autosave can start a leave. Discard and Close
    /// discards that Rewrite at once and runs `waiting.retry` (the same close, or the same project attached), which then
    /// goes ahead without asking. Keep Working changes nothing in the open project and refuses the waiting one.
    private func leave(fromImport: Bool = false, waiting: PaidWorkWaiting) async -> Bool {
        // Opening, closing or locating another project waits for a running import, which
        // would replace it when it finishes (checklist step 3.1).
        if isImporting, !fromImport { notice = Self.busyCopy; return false }
        guard let document, let editor else { return true }
        if openingProject || leaving || editor.finding || editor.progress != nil { notice = busyNotice; return false }
        if let blocker = projectLeaveBlocker { notice = blocker.message; return false }
        if let session = editor.openRewrite, session.asksBeforeClosing {
            // One leave waits on the question: an earlier one's project is refused, unless it is this same one again.
            if paidWorkWaiting?.document == nil || paidWorkWaiting?.document !== waiting.document { releasePaidWorkWaiting() }
            paidWorkWaiting = waiting
            session.confirmDiscardPaidWork(.closeProject, keep: { [weak self] in self?.releasePaidWorkWaiting() }) { [weak self, weak editor, weak session] in
                guard let self, let editor, let session, editor.openRewrite === session else { return }
                // The retry owns the waiting project now: attached, or refused as its caller would.
                paidWorkWaiting = nil
                editor.discardRewrite(returnFocus: false)
                Task { @MainActor in await waiting.retry() }
            }
            return false
        }
        // A leave that goes ahead ends the wait of an earlier one, whose question the creator never answered.
        if paidWorkWaiting?.document !== waiting.document { releasePaidWorkWaiting() } else { paidWorkWaiting = nil }
        // A clip title still being typed is kept before edits freeze.
        endRename()
        leaving = true
        defer {
            leaving = false
            if !retryingRecovery, pendingRecovery != nil { Task { await self.resumePendingRecovery() } }
        }
        // Nothing new is bought and nothing is edited while the charges settle, as during a switch; receipts still land.
        let chat = editor.agentChat, switching = editor.projectSwitchLocked
        chat.holdPurchases()
        editor.projectSwitchLocked = true
        showPaidVersionWait()
        await chat.settleForLeave()
        endedPaidVersionWait()
        editor.isLeaving = true
        editor.projectSwitchLocked = switching
        editor.preview.pause(); editor.isPlaying = false
        await document.pendingTitleWrite?.value
        var closes = await canClose(document)
        #if DEBUG
        if injectSaveFailure { injectSaveFailure = false; closes = false }
        #endif
        // A later click can cancel the switch while this project saves: it stays open, as after a refused close.
        let cancelled = closes && Task.isCancelled
        guard closes, !cancelled, document === self.document else {
            editor.isLeaving = false
            chat.resumePurchases()
            // A named project that cannot close failed to save. Cancelling the untitled
            // keep/delete prompt is silent.
            if document.fileURL != nil, !cancelled { notice = "Couldn't save “\(projectTitle)”, so it stays open. Your video and edits are still here." }
            return false
        }
        detach(document, editor)
        document.close()
        return true
    }

    private func canClose(_ document: VoxClipDocument) async -> Bool {
        await withCheckedContinuation { continuation in
            let reply = CloseReply { [weak self] shouldClose in
                self?.closeReply = nil
                continuation.resume(returning: shouldClose)
            }
            closeReply = reply
            document.canClose(withDelegate: reply, shouldClose: #selector(CloseReply.document(_:shouldClose:contextInfo:)), contextInfo: nil)
        }
    }

    /// A Versions-browser version in its own read-only window (VersionWindowController):
    /// the same shell with the Explorer collapsed, as if the user hid it.
    func attachVersion(_ version: VoxClipDocument) {
        explorerHiddenByWidth = false
        layout.explorerVisible = false
        attach(version, bringForward: false)
    }

    private func attach(_ next: VoxClipDocument, bringForward: Bool = true, testPreview: (any PreviewEngine)? = nil, exporter: (any Exporter)? = nil) {
        notice = nil
        var preview: (any PreviewEngine)? = testPreview
        #if DEBUG
        if next.demo { preview = DemoPreviewEngine() }
        #endif
        let model = EditorModel(document: next, app: app, preview: preview, exporter: exporter)
        model.undoManager = next.undoManager
        if !next.isVersion { cardImport.restoreRetakes(in: model) }
        model.window = windowController?.window
        model.onActiveClipChange = { [weak self] id in self?.followScope(id) }
        model.onClipsChange = { [weak self] in self?.syncTabs() }
        model.onRewriteSessionOpen = { [weak self] id in
            guard let self, let tab = tabs.open.first(where: { $0.clipID == id }) else { return }
            tabs.keepOpen(tab)
        }
        model.onNeedsSidebar = { [weak self] in self?.revealSidebar() }
        model.onRevealStage = { [weak self] in
            guard let self, !self.viewerShown else { return }
            self.toggleViewer()
        }
        model.onPresentExport = { [weak self, weak model] in
            guard let self, let model else { return }
            self.choosePanelJob(.export, for: model)
            if !self.viewerShown { self.toggleViewer() }
        }
        model.onFinishExport = { [weak self, weak model] in
            guard let self, let model else { return }
            self.leaveExportJob(for: model)
        }
        model.onShowMakeIt = { [weak self, weak model] in
            guard let self, let model else { return }
            if let id = model.makeIt.shownClipID, self.selection != .clip(id) { self.choose(.clip(id), byClick: false) }
            if !self.viewerShown { self.toggleViewer() }
            self.choosePanelJob(.makeIt, for: model)
        }
        model.onShowPanelJob = { [weak self, weak model] job in
            guard let self, let model else { return }
            if !self.viewerShown { self.toggleViewer() }
            self.choosePanelJob(job, for: model)
        }
        model.onRenameClip = { [weak self] id in self?.choose(.clip(id), byClick: false); self?.beginRename(id) }
        model.onNeedsSuggestions = { [weak self] in self?.setExplorerExpanded(.suggested, true) }
        next.editorModel = model
        renaming = nil
        sidebarOverlay = false
        rightOverlay = false
        tabs.reset()
        panelChoice = nil
        exportReturnJob = .captions
        outlineHasPendingHunk = { [weak model] words in model?.hasUnreviewedChange(inWords: words) ?? false }
        document = next
        model.wantsTranscriptFocus = true
        editor = model
        model.recordSummary(opened: true)
        if model.claudeModeOn { model.keepSpokenRetakes() }
        selection = next.project.edits.activeClipId.map(SidebarItem.clip) ?? .fullTake
        syncTabs()
        if let windowController {
            // AppKit takes the title from windowTitle(forDocumentDisplayName:) here.
            next.addWindowController(windowController)
            windowController.window?.representedURL = next.fileURL
            windowController.window?.isDocumentEdited = next.isDocumentEdited
            // A project opened from Finder or Open Recent while the window is closed or
            // minimised brings it back.
            if bringForward { windowController.window?.makeKeyAndOrderFront(nil) }
            (windowController as? MainWindowController)?.restorationDidChange()
        }
        started = Task { await model.start() }
        if cardImport.importedThisSession(next) { suggestProjectGroup(for: next) }
        followOpenProject()
    }

    private func detach(_ closing: VoxClipDocument, _ model: EditorModel) {
        model.recordSummary()
        groupSuggestionObservation = nil
        groupSuggestionTask?.cancel()
        groupSuggestionTask = nil
        projectGroupOffer = nil
        model.close()
        if closing.editorModel === model { closing.editorModel = nil }
        if let windowController, closing.windowControllers.contains(windowController) {
            closing.removeWindowController(windowController)
        }
        windowController?.window?.representedURL = nil
        windowController?.window?.isDocumentEdited = false
        renaming = nil
        document = nil
        outlineHasPendingHunk = nil
        editor = nil
        started = nil
        tabs.reset()
        panelChoice = nil
        exportReturnJob = .captions
        windowController?.window?.title = title
        (windowController as? MainWindowController)?.restorationDidChange()
    }

    private func suggestProjectGroup(for candidate: VoxClipDocument) {
        let project = candidate.project
        guard candidate === document, !candidate.demo, !consideredGroupSuggestions.contains(project.id), let shared = app.shared,
              let provider = app.providers.first(where: { $0.id == app.string("llm.connector") }) else { return }
        guard let transcript = project.transcript else {
            if groupSuggestionObservation == nil {
                groupSuggestionObservation = candidate.objectWillChange.sink { [weak self, weak candidate] in
                    Task { @MainActor in if let candidate { self?.suggestProjectGroup(for: candidate) } }
                }
            }
            return
        }
        groupSuggestionObservation = nil
        consideredGroupSuggestions.insert(project.id)
        let words = transcript.words.lazy.filter { $0.kind == .word }.map(\.text)
        guard !words.isEmpty, let catalog = try? LLMCatalog(shared: shared) else { return }
        let title = Self.projectTitle(project, fileURL: candidate.fileURL)
        let runner = LLMRunner(keys: app.secrets, catalog: catalog, log: app.log)
        let connector = app.connector(provider.id)
        let model = app.effectiveModel(for: provider)
        groupSuggestionTask = Task { [weak self, weak candidate] in
            guard let name = try? await ProjectGroupSuggestion.suggest(shared: shared, runner: runner, connector: connector,
                                                                        model: model, title: title, words: Array(words)),
                  !Task.isCancelled, let self, let candidate, candidate === document, provider.id == app.string("llm.connector") else { return }
            projectGroupOffer = ProjectGroupOffer(projectID: project.id, connectorID: provider.id, name: name)
        }
    }

    func acceptProjectGroupOffer(_ offer: ProjectGroupOffer) {
        guard offer == projectGroupOffer, offer.connectorID == app.string("llm.connector"),
              let current = currentGroupedProject, current.reference.id == offer.projectID else { return }
        if editGroups({ $0.acceptSuggestion(offer.name, project: current.reference) }) { projectGroupOffer = nil }
    }

    #if DEBUG
    /// Holds the import slot as a running import does, until the returned closure runs.
    func holdImportForTesting() -> () -> Void {
        let task = Task<Void, Never> { while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(20)) } }
        importTask = task
        return { [weak self] in
            task.cancel()
            self?.importTask = nil
            Task { await self?.resumePendingRecovery() }
        }
    }
    /// Offscreen captures and harness checks: attaches a project to a shell that has
    /// no window and waits for its editor to start.
    func attachForTesting(_ next: VoxClipDocument, selection row: SidebarItem? = nil, preview: (any PreviewEngine)? = nil, exporter: (any Exporter)? = nil) async {
        attach(next, testPreview: preview, exporter: exporter)
        await started?.value
        if let row { selection = row }
    }
    #endif

    // MARK: Selection

    /// A row change scopes the editor (`EditorModel.activate`, no undo step) and the tabs
    /// follow: a kept clip's tab opens, a suggestion opens as the preview tab (impl-plan
    /// V3a). Home and Recent rows only pause. When the editor refuses the change, for
    /// example while the project is leaving, the selection returns to the editor's scope.
    private func followSelection() {
        notice = nil
        windowController?.window?.title = title
        guard let editor else { return }
        editor.focusedSuggestion = nil
        switch selection {
        case .shelf: return
        case .home, .recent:
            app.voiceLabSession.leaveVoiceControls(owner: editor)
            editor.preview.pause(); editor.isPlaying = false
        case .outline(let index): scrollToOutline(index); return
        case .fullTake: if editor.project.edits.activeClipId != nil { editor.activate(nil) }
        case .clip(let id):
            if editor.project.edits.clips.contains(where: { $0.id == id }) {
                setExplorerExpanded(editor.isSuggestion(id) ? .suggested : .clips, true)
            }
            guard editor.project.edits.activeClipId != id, let clip = editor.project.edits.clips.first(where: { $0.id == id }) else { break }
            editor.activate(clip)
        }
        guard !selection.showsHome else { return }
        let scope = editor.project.edits.activeClipId.map(SidebarItem.clip) ?? .fullTake
        if selection != scope { selection = scope }
        syncTabs()
    }

    /// Keeps the selected row and the tabs in step when a tab, Remove or Undo changes the
    /// active clip.
    private func followScope(_ activeClipID: String?) {
        defer { syncTabs() }
        guard !selection.showsHome else { return }
        let row = activeClipID.map(SidebarItem.clip) ?? .fullTake
        if selection != row { selection = row }
    }
}

/// Receives `canClose(withDelegate:shouldClose:contextInfo:)`'s answer.
@MainActor private final class CloseReply: NSObject {
    private let answer: (Bool) -> Void
    init(_ answer: @escaping (Bool) -> Void) { self.answer = answer }
    @objc func document(_ document: NSDocument, shouldClose: Bool, contextInfo: UnsafeMutableRawPointer?) { answer(shouldClose) }
}

/// A window controller whose window hosts a v2 shell: the main window and each Versions
/// window. F6 in its window moves through that shell's panes.
@MainActor protocol ShellWindowController: NSWindowController {
    var shell: WorkspaceShell { get }
}

/// The one app-owned main window (ADR-R29). It opens on Home, and each project's
/// document attaches to this controller while it is open.
@MainActor final class MainWindowController: NSWindowController, NSWindowDelegate, NSWindowRestoration, ShellWindowController {
    static let shared = MainWindowController(shell: AppModel.sharedModel.shell)
    let shell: WorkspaceShell
    private static let untitledAutosaveKey = "voxclip.untitledAutosave"

    init(shell: WorkspaceShell) {
        self.shell = shell
        let size = NSSize(width: VCTokens.sizeWindowDefaultWidth, height: VCTokens.sizeWindowDefaultHeight)
        let window = MainWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // Restorable only for crash recovery of a never-saved project (design §2); harness
        // runs never leave state behind.
        window.isRestorable = !AppModel.isTestSession
        #if DEBUG
        // DebugProbes: crash recovery with the window non-restorable, as before round 1e.
        if CommandLine.arguments.contains("-probeNonRestorable") { window.isRestorable = false }
        #endif
        window.restorationClass = MainWindowController.self
        window.identifier = NSUserInterfaceItemIdentifier("voxclip.main")
        window.tabbingMode = .disallowed
        EditorShellController.prepare(window)
        window.title = "VoxClip"
        window.setAccessibilityIdentifier("voxclip.main")
        super.init(window: window)
        let hosting = NSHostingController(rootView: WorkspaceView(shell: shell).environment(shell.app).sceneAccent())
        // The window, not the SwiftUI content, sets the minimum size; full screen and
        // Split View may go narrower (design §3.7). The shell sets the title itself and
        // has no toolbar, so SwiftUI manages neither.
        hosting.sizingOptions = []
        hosting.sceneBridgingOptions = []
        window.contentViewController = hosting
        window.minSize = NSSize(width: VCTokens.sizeWindowMinWidth, height: VCTokens.sizeWindowMinHeight)
        window.minFullScreenContentSize = NSSize(width: 640, height: 480)
        window.setContentSize(size)
        window.center()
        if !AppModel.isTestSession { window.setFrameAutosaveName("VoxClip.main") }
        window.delegate = self
        window.closeProject = { [weak shell] in await shell?.closeProject() ?? true }
        shell.windowController = self
    }
    required init?(coder: NSCoder) { nil }

    override func windowTitle(forDocumentDisplayName displayName: String) -> String { shell.title }
    func show() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: Crash recovery (design §2)

    /// Attaching a document makes NSDocumentController the restoration class; the shell
    /// restores into this window instead.
    func restorationDidChange() {
        window?.restorationClass = MainWindowController.self
        window?.invalidateRestorableState()
    }
    func window(_ window: NSWindow, willEncodeRestorableState state: NSCoder) {
        Self.encodeRestorableState(document: shell.document, into: state)
        #if DEBUG
        DebugProbes.trace("encode: \(shell.document.map { $0.fileURL == nil ? "untitled, autosave \($0.autosavedContentsFileURL?.lastPathComponent ?? "none")" : "saved" } ?? "no project"), class \(window.restorationClass.map { String(describing: $0) } ?? "none")")
        #endif
    }
    /// Only a never-saved project's autosave is recorded. A saved project reopens from
    /// Recent, so a relaunch shows Home.
    static func encodeRestorableState(document: VoxClipDocument?, into state: NSCoder) {
        guard let document, document.fileURL == nil, !document.isVersion, let autosave = document.autosavedContentsFileURL else { return }
        state.encode(autosave as NSURL, forKey: untitledAutosaveKey)
    }
    static func restoredAutosave(from state: NSCoder) -> URL? {
        state.decodeObject(of: NSURL.self, forKey: untitledAutosaveKey) as URL?
    }
    static func restoreWindow(withIdentifier identifier: NSUserInterfaceItemIdentifier, state: NSCoder, completionHandler: @escaping (NSWindow?, (any Error)?) -> Void) {
        let controller = shared
        completionHandler(controller.window, nil)
        #if DEBUG
        DebugProbes.trace("restoreWindow: recorded autosave \(restoredAutosave(from: state)?.lastPathComponent ?? "none")")
        #endif
        guard let autosave = restoredAutosave(from: state) else { return }
        #if DEBUG
        DebugProbes.reopenedBy.append("the main window's restorable state (\(autosave.lastPathComponent))")
        #endif
        Task { await controller.shell.reopenAutosave(autosave) }
    }
}

/// A version in File > Revert To > Browse All Versions…: its own window and shell, the
/// same frame as the main window with the Explorer collapsed (impl-plan V1b). The editor
/// refuses edits to it, and AppKit places and closes the window with the browser.
@MainActor final class VersionWindowController: NSWindowController, ShellWindowController {
    let shell: WorkspaceShell
    init(version: VoxClipDocument, app: AppModel) {
        shell = WorkspaceShell(app: app)
        let window = MainWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        EditorShellController.prepare(window)
        super.init(window: window)
        let hosting = NSHostingController(rootView: WorkspaceView(shell: shell).environment(app).sceneAccent())
        hosting.sizingOptions = []
        hosting.sceneBridgingOptions = []
        window.contentViewController = hosting
        window.minSize = NSSize(width: VCTokens.sizeWindowMinWidth, height: VCTokens.sizeWindowMinHeight)
        window.minFullScreenContentSize = NSSize(width: 640, height: 480)
        window.setContentSize(NSSize(width: 1100, height: 720))
        shell.windowController = self
        shell.attachVersion(version)
    }
    required init?(coder: NSCoder) { nil }
    override func windowTitle(forDocumentDisplayName displayName: String) -> String { shell.projectTitle }
}

/// The window of a shell: the main window and each Versions window. F6 moves through its
/// own shell's panes, and Escape outside an open overlay hides it. On the main window the
/// close button and Window > Close run the shell's leave boundary first, so AppKit never
/// closes the shared window together with a project; a Versions window has no
/// `closeProject` and closes with its version.
@MainActor final class MainWindow: NSWindow {
    var closeProject: (() async -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, attachedSheet == nil,
           let canvas = TimelineItemShortcut.focusedCanvas(firstResponder),
           (event.keyCode == 53 || TimelineItemShortcut(event) != nil), canvas.interaction.keyDown(event) {
            return
        }
        if event.type == .keyDown, event.keyCode == 53, event.modifierFlags.intersection([.command, .option, .control]).isEmpty, attachedSheet == nil,
           let shell = (windowController as? ShellWindowController)?.shell, shell.dismissOverlaysOnEscape(in: self) {
            return
        }
        if event.type == .keyDown, event.keyCode == 53, attachedSheet == nil,
           let editor = (windowController as? ShellWindowController)?.shell.editor, editor.recordingNotesMode != nil {
            editor.closeRecordingNotes()
            return
        }
        // ⌃Tab and ⌃⇧Tab show the next and previous tab when the Window menu has not taken
        // them; with one tab they keep AppKit's meaning.
        if event.type == .keyDown, event.keyCode == 48, event.modifierFlags.intersection([.command, .option, .control]) == .control, attachedSheet == nil,
           let shell = (windowController as? ShellWindowController)?.shell, shell.tabsShown, shell.tabs.open.count > 1,
           !((firstResponder as? any NSTextInputClient)?.hasMarkedText() ?? false) {
            shell.showAdjacentTab(event.modifierFlags.contains(.shift) ? -1 : 1)
            return
        }
        if event.type == .keyDown, EditorPane.isCycleKey(code: event.keyCode, modifiers: event.modifierFlags), attachedSheet == nil,
           let shell = (windowController as? ShellWindowController)?.shell, shell.editor != nil, !shell.showsHome {
            if let input = firstResponder as? any NSTextInputClient, input.hasMarkedText() { super.sendEvent(event); return }
            if !event.modifierFlags.contains(.shift), let text = firstResponder as? TranscriptNSTextView, text.selectionBarVisible {
                text.showSelectionBar(focus: true)
                return
            }
            shell.movePaneFocus(backward: event.modifierFlags.contains(.shift))
            return
        }
        super.sendEvent(event)
    }
    private func editorUsingUndoManager(_ editor: EditorModel) -> Bool {
        !(firstResponder is NSTextView) || firstResponder is TranscriptNSTextView || firstResponder?.undoManager === editor.undoManager
    }
    private var canRedoChatEffect: Bool {
        guard let editor = (windowController as? ShellWindowController)?.shell.editor,
              editor.agentChat.canRedoEffectUndo else { return false }
        return editorUsingUndoManager(editor)
    }
    @objc func undo(_ sender: Any?) {
        if let editor = (windowController as? ShellWindowController)?.shell.editor, editorUsingUndoManager(editor) {
            editor.undoEdit()
            return
        }
        (firstResponder?.undoManager ?? undoManager)?.undo()
    }
    @objc func redo(_ sender: Any?) {
        if let editor = (windowController as? ShellWindowController)?.shell.editor, editorUsingUndoManager(editor) {
            guard editor.redoReason == nil else { return }
            if canRedoChatEffect { editor.agentChat.redoEffectUndo() }
            else { editor.redoEdit() }
            return
        }
        (firstResponder?.undoManager ?? undoManager)?.redo()
    }
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(undo(_:)) {
            let menuItem = item as? NSMenuItem
            if let editor = (windowController as? ShellWindowController)?.shell.editor, editorUsingUndoManager(editor) {
                let undo = editor.undoManager ?? undoManager
                menuItem?.title = undo?.canUndo == true ? undo!.undoMenuItemTitle : "Undo"
                if let reason = editor.undoReason {
                    menuItem?.toolTip = reason
                    return false
                }
                menuItem?.toolTip = nil
                return undo?.canUndo == true
            }
            if let undo = firstResponder?.undoManager ?? undoManager {
                menuItem?.title = undo.canUndo ? undo.undoMenuItemTitle : "Undo"
                menuItem?.toolTip = nil
                return undo.canUndo
            }
            menuItem?.title = "Undo"
            menuItem?.toolTip = nil
            return false
        }
        if item.action == #selector(redo(_:)) {
            let menuItem = item as? NSMenuItem
            if let editor = (windowController as? ShellWindowController)?.shell.editor, editorUsingUndoManager(editor),
               let reason = editor.redoReason {
                let undo = editor.undoManager ?? undoManager
                menuItem?.title = undo?.canRedo == true ? undo!.redoMenuItemTitle : "Redo"
                menuItem?.toolTip = reason
                return false
            }
            menuItem?.toolTip = nil
            if canRedoChatEffect {
                menuItem?.title = "Redo Effects"
                return true
            }
            if let undo = firstResponder?.undoManager ?? undoManager {
                menuItem?.title = undo.canRedo ? undo.redoMenuItemTitle : "Redo"
                return undo.canRedo
            }
            menuItem?.title = "Redo"
            return false
        }
        return super.validateUserInterfaceItem(item)
    }
    override func performClose(_ sender: Any?) {
        guard let closeProject, (windowController?.document as? VoxClipDocument) != nil else { super.performClose(sender); return }
        Task { @MainActor in if await closeProject() { closeNow() } }
    }
    private func closeNow() { super.performClose(nil) }
}
