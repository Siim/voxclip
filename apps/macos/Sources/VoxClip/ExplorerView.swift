import SwiftUI
import VoxClipCore

/// The v2 Explorer: a native plain List on the shell's flat chrome (impl-plan V2).
@MainActor struct ExplorerView: View {
    @Bindable var shell: WorkspaceShell

    static func acceptProjectVideoDrop(_ urls: [URL], open: (URL) -> Void) -> Bool {
        guard let video = urls.first(where: { $0.isFileURL && !$0.hasDirectoryPath && FileOpenRouter.supportsVideo($0) }) else { return false }
        open(video)
        return true
    }

    var body: some View {
        ExplorerList(shell: shell)
            .modifier(EditorPaneFocus(model: shell.editor, pane: .sidebar))
    }
}

/// Below 1,128 the Explorer over the editor on request (impl-plan §3.5): flat, the
/// Explorer's width on the chrome, with a 1 pt `line.strong` edge, the boundary a pane over
/// content needs (3:1), and no shadow. Escape or a click on a row hides it again.
@MainActor struct SidebarOverlay: View {
    @Bindable var shell: WorkspaceShell
    var body: some View {
        ExplorerList(shell: shell, overlay: true)
            .modifier(EditorPaneFocus(model: shell.editor, pane: .sidebar))
            .frame(width: shell.layout.explorerWidth)
            .frame(maxHeight: .infinity)
            .background(DesignValues.color("bg.window"))
            .overlay(alignment: .trailing) { Rectangle().fill(DesignValues.color("line.strong")).frame(width: 1) }
            .onExitCommand { shell.sidebarOverlay = false }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Explorer")
            .accessibilityIdentifier("voxclip.sidebar.overlay")
    }
}

/// Home, the open project's Full Take, kept clips, the Suggested group and the
/// actions, and on Home the recent projects. Selecting a row scopes the editor; Return
/// keeps a suggestion, renames a kept clip or opens a Recent row, and Delete dismisses
/// a suggestion or removes a kept clip. The selected row scrolls into view when the
/// editor moves it, for example after ⌥⌘K. After Find Clips the first new suggestion is
/// focused, not selected: Return keeps it, ⌫ dismisses it, and an arrow key selects it.
@MainActor private struct ExplorerList: View {
    @Bindable var shell: WorkspaceShell
    var overlay = false
    @FocusState private var listFocused: Bool
    @State private var filterText = ""
    @State private var scroll = ShelfScroll()
    private var highlightedRecent: URL? {
        if case .recent(let url) = shell.shelfFocus { return url }
        return nil
    }
    @State private var calendarRefresh = Date.now

    var body: some View {
        ScrollViewReader { rows in
            content
                // A rename ends, and keeps its text, when the selection changes.
                .onChange(of: shell.selection) { _, row in
                    shell.endRename()
                    shell.shelfFocus = nil
                    rows.scrollTo(row)
                }
                .accessibilityLabel("Explorer")
        }
    }
    /// The fixed Projects title, the one list, the pinned Import video action, then in the editor Voices and Exports.
    private var content: some View {
        VStack(spacing: 0) {
            ShelfTitle(shell: shell, showsNew: overlay)
            ShelfViewSwitch(shell: shell)
            filterBar
            if let undo = shell.recoveryUndo {
                HStack {
                    Text(undo.message).accessibilityIdentifier("voxclip.explorer.recovery.notice")
                    Button("Undo") { Task { await shell.undoRecovery() } }.help(undo.message).accessibilityIdentifier("voxclip.explorer.recovery.undo")
                }.font(.system(size: VCTokens.sizeShelfLabelText)).padding(.horizontal, 12)
            }
            if shell.app.recentProjects.libraryState == "recovery", shell.shelfFilter.query.isEmpty {
                Text("Projects need attention").accessibilityIdentifier("voxclip.explorer.recovery")
            }
            keys(list)
            let waiting = shell.reviewWaiting
            if let first = waiting.first {
                Divider()
                Button { Task { await shell.jumpToWaitingReview(first.row) } } label: {
                    HStack {
                        Image(systemName: "clock").foregroundStyle(DesignValues.color("status.warning"))
                        Text("Review waiting")
                        Spacer()
                        Text("\(waiting.count)")
                        Image(systemName: "chevron.right")
                    }.padding(.horizontal, 16).frame(height: 32).contentShape(Rectangle())
                }.buttonStyle(.plain).font(.system(size: VCTokens.sizeShelfRowText))
                    .accessibilityLabel("Review waiting, \(waiting.count) \(waiting.count == 1 ? "project" : "projects")")
                    .accessibilityHint("Open the next project waiting for review")
                    .accessibilityIdentifier("voxclip.explorer.reviewWaiting")
                    .columnLayoutEvidence("explorer.reviewWaiting", text: "Review waiting")
            }
            ShelfImportRow(shell: shell)
            if !shell.showsHome, let editor = shell.editor {
                ExplorerLibrarySections(shell: shell, editor: editor)
            }
        }
        .background(DesignValues.color("bg.window"))
    }
    private var filterBar: some View {
        HStack(spacing: 4) {
            TextField("Filter projects", text: $filterText).textFieldStyle(.plain)
                .accessibilityLabel("Filter projects").accessibilityIdentifier("voxclip.explorer.filter")
                .onKeyPress(.escape) {
                    if shell.repairID != nil { shell.repairID = nil; return .handled }
                    guard !filterText.isEmpty else { return .ignored }
                    filterText = ""
                    return .handled
                }
            if !shell.shelfFilter.query.isEmpty {
                Button("Clear") { filterText = "" }.buttonStyle(.plain)
                    .accessibilityLabel("Clear filter").accessibilityIdentifier("voxclip.explorer.filter.clear")
            }
        }.font(.system(size: VCTokens.sizeShelfRowText)).padding(.horizontal, 16).frame(height: 28)
        .onAppear { filterText = shell.shelfFilter.query }
        .onChange(of: filterText) { _, value in
            let bookmark = ShelfBookmark(focus: shell.shelfFocus, offset: scroll.offset)
            if let restore = shell.shelfFilter.update(value, bookmark: bookmark) {
                shell.shelfFocus = restore.focus
                Task { await Task.yield(); scroll.restore(restore.offset) }
            } else if !shell.shelfFilter.query.isEmpty { shell.shelfFocus = nil }
            if value != shell.shelfFilter.query { shell.repairID = nil }
        }
    }

    @ViewBuilder private var results: some View {
        let hits = shell.filteredShelf
        Text(hits.isEmpty ? "No matching projects" : hits.count == 1 ? "1 matching project" : "\(hits.count) matching projects")
            .font(.system(size: VCTokens.sizeShelfLabelText)).accessibilityIdentifier("voxclip.explorer.filter.status").selectionDisabled()
        ForEach(hits) { hit in
            ProjectShelfRow(row: hit.row, shell: shell, emphasized: listFocused && shell.shelfFocus == .shelf(hit.id), scope: "filter", occurrence: hit)
                .contextMenu { ProjectGroupMembershipMenu(shell: shell, project: hit.row.reference) }
                .tag(SidebarItem.shelf(hit.id)).modifier(ShelfRowInsets(level: 0))
        }
    }

    private var list: some View {
        let projection = shell.shelfProjection(now: calendarRefresh)
        let history: [URL] = shell.app.projectImports.compactMap { $0.reference.path.map { URL(fileURLWithPath: $0) } }
        let members: [ShelfReference] = shell.app.projectGroups.entries.flatMap(\.projects)
        let memberURLs: [URL] = members.compactMap { $0.path.map { URL(fileURLWithPath: $0) } }
        let refreshKey: [URL] = shell.app.recent + memberURLs + history
        return List(selection: Binding(get: { shell.shelfFocus ?? shell.activitySelection ?? shell.selection }, set: { row in
            if case .recent = row { shell.shelfFocus = row }
            else if case .shelf = row { shell.shelfFocus = row }
            else {
                shell.shelfFocus = nil
                if let row { shell.choose(row) }
            }
        })) {
            if shell.projectsView == .library && !shell.shelfFilter.query.isEmpty { results } else {
            if shell.showsHome {
                Label("Home", systemImage: "house").font(.system(size: VCTokens.sizeShelfRowText)).frame(height: ExplorerMetrics.rowHeight)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    .modifier(ExplorerRowForeground(emphasized: shell.selection == .home && listFocused)).modifier(ShelfHover())
                    .accessibilityIdentifier("voxclip.explorer.home").tag(SidebarItem.home)
                    .modifier(ShelfRowInsets(level: 0))
            }
            if shell.projectsView == .activity { activity } else {
            if !shell.showsHome, let document = shell.document, let editor = shell.editor {
                ProjectSection(shell: shell, document: document, editor: editor, listFocused: listFocused)
            }
            RecentSection(shell: shell, projection: projection, highlightedRecent: listFocused ? highlightedRecent : nil)
            ProjectGroupsSection(shell: shell, projection: projection)
            }
            }
        }
        .listStyle(.sidebar)
        .background(ShelfScrollReader(scroll: scroll))
        .task(id: refreshKey) {
            shell.app.recentProjects.refresh(shell.app.recent)
        }
        // Automatic sections follow the local calendar: midnight, a clock or time-zone change and window activation.
        .task(id: calendarRefresh) {
            let midnight = ProjectGroups.nextLocalMidnight(after: calendarRefresh, timeZone: .current)
            do {
                try await Task.sleep(for: .seconds(max(0, midnight.timeIntervalSinceNow)))
                calendarRefresh = .now
            } catch is CancellationError {} catch {}
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in calendarRefresh = .now }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in calendarRefresh = .now }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in calendarRefresh = .now }
        // A Recent row that failed to load is read again when the app becomes active or the panel appears.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in shell.app.recentProjects.recheckFailed() }
        .onAppear { shell.app.recentProjects.recheckFailed() }
        .onChange(of: shell.shelfKnownLocations, initial: true) { _, known in
            let cache = shell.app.recentProjects
            let candidates = known.filter { candidate in
                let members = shell.app.projectGroups.entries.flatMap(\.projects).filter { $0.id == candidate.id }
                return members.allSatisfy { member in
                    guard let path = member.path else { return true }
                    return cache.failed[URL(fileURLWithPath: path).standardizedFileURL] != nil
                }
            }
            shell.repairGroupPaths { groups in
                groups.repairPaths(from: candidates) { path in cache.items[URL(fileURLWithPath: path).standardizedFileURL]?.importedProject?.reference.id }
            }
        }
        .scrollContentBackground(.hidden)
        .background(DesignValues.color("bg.window"))
        .environment(\.defaultMinListRowHeight, ExplorerMetrics.outlineHeight)
        .contextMenu(forSelectionType: SidebarItem.self) { rows in
            if rows.count == 1, case .clip(let id) = rows.first, let editor = shell.editor {
                if let clip = editor.project.edits.clips.first(where: { $0.id == id }) {
                    ExplorerClipMenu(shell: shell, editor: editor, clip: clip, suggested: editor.isSuggestion(id))
                }
                Divider()
                Button("Keep Tab Open") { shell.pinExplorerRows(rows) }
            } else if rows.count == 1, case .outline(let position) = rows.first,
                      let editor = shell.editor, let entry = shell.outlineEntries.first(where: { $0.id == position }), entry.partID != nil {
                StoryOutlineMenu(shell: shell, editor: editor, entry: entry)
            } else if rows.count == 1, case .recent(let url) = rows.first {
                ProjectGroupMembershipMenu(shell: shell, project: shell.groupReference(for: url))
            } else if rows == [.fullTake], let current = shell.currentGroupedProject {
                ProjectGroupMembershipMenu(shell: shell, project: current.reference)
            }
        } primaryAction: { rows in shell.pinExplorerRows(rows) }
        .focused($listFocused)
        .onChange(of: listFocused) { _, focused in if focused { shell.editor?.focusedPane = .sidebar } }
    }

    /// Return, Escape, the arrow keys and Delete (design §6.2 and §3.7).
    @ViewBuilder private var activity: some View {
        let lanes = shell.activityLanes
        if lanes.isEmpty {
            if shell.shelfFilter.query.isEmpty {
                Text("Start with a take — Choose New or drop a video into the window.").selectionDisabled()
            } else {
                Text("No projects match “\(shell.shelfFilter.query)”.").selectionDisabled()
                Button("Clear") { filterText = "" }.accessibilityIdentifier("voxclip.explorer.filterClear").selectionDisabled()
            }
        }
        ForEach(lanes) { lane in
            let expanded = shell.app.bool(lane.key, fallback: true)
            let identifier = "explorer.header.activity." + lane.id
            Button { shell.app.set(lane.key, .bool(!expanded)) } label: {
                HStack {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").frame(width: 12)
                    Text(lane.title.uppercased())
                    Spacer()
                    Text("\(lane.rows.count)")
                }.font(.system(size: VCTokens.sizeShelfLabelText, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(height: 28).contentShape(Rectangle())
            }.buttonStyle(.plain).selectionDisabled().modifier(ShelfRowInsets(level: 0))
                .accessibilityLabel("\(lane.title), \(lane.rows.count)").accessibilityValue(expanded ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("voxclip.explorer.activity." + lane.id).columnLayoutEvidence(identifier, text: lane.title)
            if expanded {
                ForEach(lane.rows) { hit in
                    ProjectShelfRow(row: hit.row, shell: shell, emphasized: listFocused && shell.shelfFocus == .shelf(hit.id), scope: "activity", occurrence: hit)
                        .contextMenu { ProjectGroupMembershipMenu(shell: shell, project: hit.row.reference) }
                        .tag(SidebarItem.shelf(hit.id)).modifier(ShelfRowInsets(level: 0))
                }
            }
        }
        let count = lanes.reduce(0) { $0 + $1.rows.count }
        if count > 0, shell.shelfFilter.query.isEmpty {
            Text("\(count) \(count == 1 ? "project" : "projects") in this workspace")
                .font(.system(size: VCTokens.sizeShelfLabelText)).foregroundStyle(.secondary)
                .selectionDisabled().accessibilityIdentifier("voxclip.explorer.activity.count")
        }
    }

    private func keys(_ list: some View) -> some View {
        list
            .onKeyPress(.return) {
                guard shell.renaming == nil, shell.repairID == nil, let item = shell.shelfFocus, shell.invokeShelf(item) else { return .ignored }
                return .handled
            }
            .onKeyPress(.escape) {
                guard shell.renaming == nil else { return .ignored }
                if shell.repairID != nil { shell.repairID = nil; return .handled }
                if !shell.shelfFilter.query.isEmpty { filterText = ""; return .handled }
                if let editor = shell.editor, editor.finding { editor.findTask?.cancel(); return .handled }
                guard overlay else { return .ignored }
                shell.sidebarOverlay = false
                return .handled
            }
    }
}

@MainActor private struct ProjectSection: View {
    @Bindable var shell: WorkspaceShell
    @ObservedObject var document: VoxClipDocument
    let editor: EditorModel
    let listFocused: Bool
    @FocusState private var fullTakeFocused: Bool

    var body: some View {
        Group {
            Section {
                if shell.explorerExpanded(.take) {
                    // Needs review is the open project's live state only (#150 package 1).
                    let row = FullTakeRow(editor: editor, shell: shell, selectedFocused: shell.selection == .fullTake && listFocused,
                                          needsReview: editor.pendingDecisions > 0)
                        .modifier(ShelfHover())
                        .tag(SidebarItem.fullTake).id(SidebarItem.fullTake)
                    if let current = shell.currentGroupedProject {
                        row.focusable().focused($fullTakeFocused)
                            .draggable(shell.dragPayload(ProjectGroupDrag(project: current.reference, title: shell.projectTitle)) { fullTakeFocused = true })
                    } else { row }
                    // The connector's group suggestion sits under the project it acts on (design.md §3.4).
                    if let offer = shell.projectGroupOffer, offer.connectorID == shell.app.string("llm.connector") {
                        GroupOfferRow(shell: shell, offer: offer)
                    }
                }
            } header: {
                ExplorerHeader(shell: shell, section: .take, count: 1).padding(.bottom, VCTokens.spacingRowGap)
                    .contextMenu { if let current = shell.currentGroupedProject { ProjectGroupMembershipMenu(shell: shell, project: current.reference) } }
            }
            // Only the custom chevron collapses a section (design.md §3.4); the sidebar list adds no second disclosure.
            .collapsible(false)
            .accessibilityElement(children: .contain).accessibilityLabel(ExplorerSection.take.accessibilityLabel(count: 1, title: shell.projectTitle))
        }
        .modifier(ShelfRowInsets(level: 0))
    }
}

/// The Library view's row insets: content starts 16 from the pane edge, one nesting step adds 12 (design.md §3.4). The
/// sidebar list already insets each row by its 8 pt selection inset plus 8 of padding, so level 0 adds nothing.
struct ShelfRowInsets: ViewModifier {
    static let listInset: CGFloat = VCTokens.sizeShelfSelectionInset * 2
    let level: Int
    func body(content: Content) -> some View {
        content
            .listRowInsets(EdgeInsets(top: 0, leading: VCTokens.sizeShelfContentInset - Self.listInset + CGFloat(level) * VCTokens.sizeShelfNestStep,
                                      bottom: 0, trailing: VCTokens.sizeShelfContentInset - Self.listInset))
            .listRowSeparator(.hidden)
    }
}

/// The 20 pt gap before a section head (the sidebar list adds 16 between sections) and 8 after it; the trailing count
/// lines up with the rows' 16 pt edge.
struct ShelfSectionGap: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.top, VCTokens.spacingSectionGap - ShelfRowInsets.listInset).padding(.bottom, VCTokens.spacingRowGap)
            .padding(.trailing, VCTokens.spacingGroupGap)
    }
}

/// Hover: a `bg.muted` fill with the selection's 6 pt radius, inset like it; 90 ms, instant with Reduce Motion.
struct ShelfHover: ViewModifier {
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: VCTokens.radiusControl).fill(DesignValues.color("bg.muted"))
                    .padding(.horizontal, -VCTokens.sizeShelfSelectionInset).opacity(hovered ? 1 : 0)
            }
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: hovered)
    }
}

/// A disclosure chevron that turns: right when collapsed, down when expanded, in 120 ms (instant with Reduce Motion).
struct ShelfChevron: View {
    let expanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
            .rotationEffect(.degrees(expanded ? 90 : 0))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: expanded)
            .frame(width: 12)
            .accessibilityHidden(true)
    }
}

/// The fixed **Projects** title (16 semibold). It is not a selectable row; the breadcrumb goes Home. The compact overlay
/// has no title band, so it carries **New** here (frame 09).
@MainActor private struct ShelfTitle: View {
    let shell: WorkspaceShell
    let showsNew: Bool
    var body: some View {
        HStack(spacing: VCTokens.spacingRowGap) {
            Text("Projects").font(.system(size: VCTokens.sizeShelfTitleText, weight: .semibold))
                .foregroundStyle(DesignValues.color("text.primary"))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("voxclip.explorer.title")
                .columnLayoutEvidence("explorer.title", text: "Projects")
            Spacer(minLength: 0)
            if showsNew {
                Button { chooseFile(app: shell.app, moviesOnly: true) } label: {
                    Label("New", systemImage: "plus").font(.system(size: VCTokens.sizeShelfRowText, weight: .medium))
                }
                .buttonStyle(.accessoryBar)
                .help("New project from a video")
                .accessibilityLabel("New project")
                .accessibilityIdentifier("voxclip.explorer.new")
                .columnLayoutEvidence("explorer.new", text: "New")
            }
        }
        .frame(maxWidth: .infinity, minHeight: ExplorerMetrics.rowHeight, alignment: .leading)
        .padding(.leading, VCTokens.sizeShelfContentInset)
        .padding(.trailing, VCTokens.sizeShelfSelectionInset)
        .padding(.top, 4)
    }
}

/// **Import video**: a quiet one-line action pinned under the list. A click opens the movie picker; a drop imports the
/// first supported video and highlights the action while a file is over it.
@MainActor private struct ShelfImportRow: View {
    let shell: WorkspaceShell
    @State private var targeted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Button { chooseFile(app: shell.app, moviesOnly: true) } label: {
            HStack(spacing: VCTokens.spacingRowGap) {
                Image(systemName: "square.and.arrow.down").font(.system(size: VCTokens.sizeShelfRowText)).accessibilityHidden(true)
                Text("Import video").font(.system(size: VCTokens.sizeShelfRowText)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(DesignValues.color(targeted ? "tint.text" : "text.secondary"))
            .padding(.horizontal, VCTokens.sizeShelfSelectionInset)
            .frame(height: VCTokens.sizeShelfImportRow)
            .background(RoundedRectangle(cornerRadius: VCTokens.radiusControl).fill(DesignValues.color("tint.selection")).opacity(targeted ? 1 : 0))
            .overlay(RoundedRectangle(cornerRadius: VCTokens.radiusControl)
                .strokeBorder(DesignValues.color(targeted ? "tint.text" : "line.strong"), style: StrokeStyle(lineWidth: 1, dash: targeted ? [] : [4, 3])))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.09), value: targeted)
        .padding(.horizontal, VCTokens.sizeShelfSelectionInset)
        .padding(.vertical, VCTokens.spacingGroupGap)
        .dropDestination(for: URL.self) { urls, _ in
            ExplorerView.acceptProjectVideoDrop(urls) { url in Task { await shell.importVideo(url) } }
        } isTargeted: { targeted = $0 }
        .help("Import a video to start a project")
        .accessibilityLabel("Import video")
        .accessibilityIdentifier("voxclip.explorer.import")
        .columnLayoutEvidence("explorer.import", text: "Import video")
    }
}

/// A group, Import history or an import section: chevron, glyph, name in body type (names are items, not labels) and the
/// true member count. 28 pt.
@MainActor struct ShelfDisclosure: View {
    let title: String
    let symbol: String
    let count: Int
    let expanded: Bool
    let identifier: String
    var compact = false
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                ShelfChevron(expanded: expanded).foregroundStyle(DesignValues.color("text.secondary"))
                Image(systemName: symbol).font(.system(size: VCTokens.sizeShelfLabelText)).foregroundStyle(DesignValues.color("text.secondary"))
                    .frame(width: 16).accessibilityHidden(true)
                Text(title).font(.system(size: compact ? VCTokens.sizeShelfLabelText : VCTokens.sizeShelfRowText, weight: compact ? .medium : .regular))
                    .foregroundStyle(DesignValues.color(compact ? "text.secondary" : "text.primary"))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Text("\(count)").font(.system(size: VCTokens.sizeShelfLabelText)).monospacedDigit().foregroundStyle(DesignValues.color("text.secondary"))
            }
            .frame(height: ExplorerMetrics.rowHeight).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .selectionDisabled()
        .modifier(ShelfHover())
        .accessibilityLabel(title)
        .accessibilityValue("\(expanded ? "Expanded" : "Collapsed"), \(count) \(count == 1 ? "item" : "items")")
        .accessibilityIdentifier(identifier)
        .columnLayoutEvidence(identifier, text: title)
    }
}

/// A quiet 11 pt line in a section, such as the empty group hint.
struct ShelfNote: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: VCTokens.sizeShelfLabelText)).foregroundStyle(DesignValues.color("text.secondary"))
            .lineLimit(2).frame(maxWidth: .infinity, minHeight: ExplorerMetrics.outlineHeight, alignment: .leading)
            .selectionDisabled()
    }
}

/// A disclosure is a 24 pt target, with the same count in its visible and spoken names. One header system for every
/// section (design.md §3.4): a quiet uppercase 11 pt label in `text.secondary`, a chevron that turns, the trailing count,
/// and for Groups a + that adds a group.
/// Binds focus only when the caller passes a binding.
private struct OptionalFocus: ViewModifier {
    let binding: FocusState<Bool>.Binding?
    func body(content: Content) -> some View {
        if let binding { content.focused(binding) } else { content }
    }
}

@MainActor struct ExplorerHeader: View {
    @Bindable var shell: WorkspaceShell
    let section: ExplorerSection
    let count: Int
    var add: (() -> Void)? = nil
    /// Where Escape in the new-group field returns focus.
    var addFocus: FocusState<Bool>.Binding? = nil
    private var title: String { section == .take ? shell.projectTitle : section.title }
    private func outlineScope(_ editor: EditorModel) -> String {
        let name = editor.scopeName(shell.tabs.active.clipID)
        guard let parts = editor.activeClip?.parts else { return name }
        return "\(name) · \(parts.count) parts"
    }
    var accessibilityName: String { section.accessibilityLabel(count: count, title: title) }
    var body: some View {
        HStack(spacing: 4) {
            disclosure
            if let add {
                Button(action: add) {
                    Image(systemName: "plus").font(.system(size: VCTokens.sizeShelfLabelText, weight: .semibold))
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).foregroundStyle(DesignValues.color("text.secondary"))
                .help("New group")
                .accessibilityLabel("New group")
                .accessibilityIdentifier("voxclip.explorer.newGroup")
                .modifier(OptionalFocus(binding: addFocus))
            }
        }
        .selectionDisabled()
    }

    private var disclosure: some View {
        Button { shell.setExplorerExpanded(section, !shell.explorerExpanded(section)) } label: {
            HStack(spacing: 6) {
                ShelfChevron(expanded: shell.explorerExpanded(section))
                Text(title.uppercased()).font(.system(size: 11, weight: .semibold)).tracking(0.55)
                    .lineLimit(1).truncationMode(.tail).layoutPriority(1)
                    .columnLayoutEvidence("explorer.header.title.\(section.rawValue)", text: title.uppercased())
                Spacer(minLength: 0)
                if section == .outline, let editor = shell.editor {
                    ViewThatFits(in: .horizontal) {
                        Text(outlineScope(editor)).font(.system(size: 11)).fixedSize()
                            .columnLayoutEvidence("explorer.header.trailing.outline", text: outlineScope(editor))
                        Color.clear.frame(width: 0, height: 0)
                    }
                } else if section != .take {
                    Text("\(count)").font(.system(size: 11))
                        .columnLayoutEvidence("explorer.header.trailing.\(section.rawValue)", text: "\(count)")
                }
            }
            .foregroundStyle(DesignValues.color("text.secondary"))
            .frame(height: ExplorerMetrics.rowHeight).contentShape(Rectangle())
        }
        .buttonStyle(.plain).selectionDisabled()
        .help(section == .take ? shell.projectTitle : "")
        .accessibilityLabel(accessibilityName)
        .accessibilityValue(shell.explorerExpanded(section) ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("voxclip.explorer.\(section.rawValue)")
        .columnLayoutEvidence("explorer.header.\(section.rawValue)", text: accessibilityName)
    }
}

@MainActor struct ExplorerOutlineRow: View {
    let entry: ExplorerOutlineEntry
    var selectedFocused = false
    @Environment(\.controlActiveState) private var activeState
    var body: some View {
        let emphasized = selectedFocused && activeState == .key
        HStack(spacing: 8) {
            Text(entry.time).font(DesignValues.mono(11)).foregroundStyle(SidebarStyle.meta(emphasized)).fixedSize()
            Text(entry.title).font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            if entry.pendingHunk { Circle().fill(DesignValues.color("change.add")).frame(width: 5, height: 5).accessibilityHidden(true) }
            if entry.aiVoice { Circle().fill(DesignValues.color("ai.tint")).frame(width: 5, height: 5).accessibilityHidden(true) }
        }
        .frame(height: ExplorerMetrics.outlineHeight).contentShape(Rectangle())
        .modifier(ExplorerRowForeground(emphasized: emphasized))
        .accessibilityElement(children: .ignore).accessibilityLabel(entry.accessibilityLabel)
    }
}

/// Full Take's 28 pt row: 36×20 frame, title and edited length, or progress and Cancel.
@MainActor struct FullTakeRow: View {
    let editor: EditorModel
    var shell: WorkspaceShell? = nil
    var selectedFocused = false
    /// The open project has chat changes or questions waiting (design.md §3.4: review before job before meta).
    var needsReview = false
    @Environment(\.controlActiveState) private var activeState

    var body: some View {
        let emphasized = selectedFocused && activeState == .key
        // The editor's video state, Needs review, the running job, then the edited length (design.md §3.4).
        let line: ShelfLine = WorkspaceShell.openProjectLine(editor, needsReview: needsReview)
        HStack(spacing: 8) {
            ExplorerThumbnail(editor: editor, clip: nil, emphasized: emphasized)
            VStack(alignment: .leading, spacing: 2) {
                Text("Full Take").font(.system(size: VCTokens.sizeShelfRowText)).lineLimit(1)
                ShelfLineText(line: line, emphasized: emphasized, mono: line.kind == .meta && editor.transcribed)
            }
            Spacer(minLength: 0)
            if line.kind == .meta, editor.containsAISpeech() { ExplorerVoiceGlyph() }
            if editor.progress != nil {
                Button { editor.workTask?.cancel(); editor.progress = nil } label: { Text("Cancel").modifier(SidebarActionTarget()) }
                    .buttonStyle(.borderless).font(.system(size: VCTokens.sizeShelfLabelText))
            }
        }
        .frame(height: ExplorerMetrics.libraryRowHeight).contentShape(Rectangle())
        .modifier(ExplorerRowForeground(emphasized: emphasized))
        .help(exportStatus.label)
        .contextMenu {
            if let shell, let current = shell.currentGroupedProject {
                ProjectGroupMembershipMenu(shell: shell, project: current.reference)
            }
            if exportStatus == .failed { Button("Retry export") { editor.retryExport(target: .fullEdit) }.disabled(!editor.canExport) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spokenName)
    }
    /// Full Take's spoken name from the line it shows: a warning, Needs review or the job first, then the edited length (or
    /// "not transcribed"), the export state and "AI modified".
    static func spokenName(line: ShelfLine, transcribed: Bool, transcribing: Bool, duration: String, export: String?, aiModified: Bool) -> String {
        var parts: [String] = ["Full take"]
        if line.kind != .meta, !line.text.isEmpty { parts.append(line.text.lowercased()) }
        if transcribed { parts.append("\(duration) after cuts") } else if !transcribing { parts.append("not transcribed") }
        if let export, !export.isEmpty, !(line.kind == .job && line.text.caseInsensitiveCompare(export) == .orderedSame) { parts.append(export) }
        if aiModified { parts.append("AI modified") }
        return parts.joined(separator: ", ")
    }
    private var spokenName: String {
        let line: ShelfLine = WorkspaceShell.openProjectLine(editor, needsReview: needsReview)
        let duration: String = SidebarStyle.spokenDuration(editor.editedDuration(nil))
        let export: String? = exportStatus == .none ? nil : exportStatus.label
        return Self.spokenName(line: line, transcribed: editor.transcribed, transcribing: editor.progress != nil, duration: duration,
                               export: export, aiModified: editor.containsAISpeech())
    }
    private var exportStatus: ClipExportStatus { editor.exportRowStatus(target: .fullEdit) }
}

/// A kept clip or suggestion: number, 36×20 frame, title and mono duration in 28 pt.
/// The selected row, kept or suggested, always shows ✦ Rewrite and ⋯ More in the duration's
/// place, and hover or keyboard focus shows them on any row; the title truncates first. A
/// suggestion's Rewrite and Export keep it first (one undo step). Keep/Dismiss also live in
/// the clip bar. A focused suggestion draws the keyboard focus ring without becoming selected.
enum WorkspaceClipState: String {
    case pending = "Pending"
    case kept = "Kept"
    case exported = "Exported"
    case notHoldingTogether = "Not holding together"
}

extension EditorModel {
    func workspaceClipState(_ id: String) -> WorkspaceClipState {
        if project.edits.clips.first(where: { $0.id == id })?.listenThrough?.hasProblems == true { return .notHoldingTogether }
        if workspaceClipIsPending(id) { return .pending }
        return exportRowStatus(id) == .exported ? .exported : .kept
    }

    func workspaceClipSpokenLabel(_ clip: ClipRange, suggested: Bool, strip: Bool, number: Int, duration: Double) -> String {
        let title = clip.title ?? "Untitled clip"
        var label = "\(suggested ? "Suggested clip" : "Clip") \(number), \(title), \(SidebarStyle.spokenDuration(duration))"
        if strip { label += ", \(workspaceClipState(clip.id).rawValue)" }
        if containsAISpeech(clipID: clip.id) { label += ", AI modified" }
        return label
    }

    func actOnWorkspaceClip(_ id: String, keep: Bool) -> Bool {
        guard capabilities.edit, project.edits.clips.contains(where: { $0.id == id }) else { return false }
        if !isSuggestion(id) {
            guard !keep else { return false }
            removeClip(id)
            return true
        }
        focusedSuggestion = id
        return actOnFocusedSuggestion(keep: keep)
    }
}

@MainActor struct WorkspaceClipStrip: View {
    @Bindable var shell: WorkspaceShell
    let editor: EditorModel
    @State private var showsOutline = false
    @State private var showsActions = false
    @FocusState private var focusedClip: String?

    var body: some View {
        HStack(spacing: 8) {
            Button("Full Take") { shell.choose(.fullTake) }
                .disabled(shell.selection == .fullTake)
            Button("Outline", systemImage: "list.bullet.indent") { showsOutline.toggle() }
                .labelStyle(.iconOnly)
                .popover(isPresented: $showsOutline) { outline }
            Button("Clip actions", systemImage: "ellipsis.circle") { showsActions.toggle() }
                .labelStyle(.iconOnly)
                .popover(isPresented: $showsActions) { actions }
            ScrollViewReader { scroll in
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(editor.keptClips + editor.suggestedClips, id: \.id) { clip in
                            card(clip).id(clip.id)
                        }
                    }.padding(.vertical, 4)
                }
                .scrollIndicators(.hidden)
                .onChange(of: shell.selection, initial: true) { _, selection in
                    if case .clip(let id) = selection { scroll.scrollTo(id) }
                }
                .onChange(of: editor.focusedSuggestion, initial: true) { _, id in
                    if let id { scroll.scrollTo(id); focusedClip = id }
                }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(DesignValues.color("bg.window"))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Clips")
        .modifier(EditorPaneFocus(model: editor, pane: .clipStrip))
        .onChange(of: focusedClip) { _, id in if id != nil { editor.focusedPane = .clipStrip } }
    }

    private func card(_ clip: ClipRange) -> some View {
        let selected = editor.activeClip?.id == clip.id
        let row = ClipRow(shell: shell, editor: editor, clip: clip, suggested: editor.isSuggestion(clip.id), strip: true)
        return Group {
            if shell.renaming == clip.id { row }
            else {
                Button {
                    shell.choose(.clip(clip.id))
                } label: { row }
                .buttonStyle(.plain)
                .focused($focusedClip, equals: clip.id)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .onKeyPress(.return) { editor.actOnWorkspaceClip(clip.id, keep: true) ? .handled : .ignored }
                .onKeyPress(.delete) { editor.actOnWorkspaceClip(clip.id, keep: false) ? .handled : .ignored }
            }
        }
        .frame(width: 212)
        .padding(.horizontal, 8)
        .background(selected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08), in: .rect(cornerRadius: 6))
    }

    private var outline: some View {
        List(selection: Binding(get: { shell.selection }, set: { choice in
            if let choice { shell.choose(choice, byClick: false) }
        })) {
            if let heading = editor.storyRecordingHeading { Text(heading).fontWeight(.semibold) }
            ForEach(editor.activeClip == nil && editor.hasSeveralRecordings ? [] : shell.outlineEntries) { entry in
                Group {
                    if entry.partID != nil {
                        StoryOutlineRow(shell: shell, editor: editor, entry: entry)
                            .contextMenu { StoryOutlineMenu(shell: shell, editor: editor, entry: entry) }
                    } else {
                        ExplorerOutlineRow(entry: entry, selectedFocused: false)
                    }
                }.tag(SidebarItem.outline(entry.id))
                if editor.hasSeveralRecordings, let part = editor.activeClip?.parts?.first(where: { $0.id == entry.partID }) {
                    RecordingPartVersions(editor: editor, part: part).selectionDisabled()
                }
            }
            if editor.activeClip != nil {
                if editor.hasSeveralRecordings { OtherRecordingLines(editor: editor).selectionDisabled() }
                StoryOutlineAdd(editor: editor).selectionDisabled()
            } else {
                if editor.hasSeveralRecordings { RecordingStartOutline(editor: editor).selectionDisabled() }
                AddRecordingMenu(editor: editor).selectionDisabled()
            }
        }
        .frame(width: 330, height: 300)
        .accessibilityLabel("Outline")
        .onKeyPress(keys: [.upArrow, .downArrow]) { key in
            guard key.modifiers == [.option, .command], let id = focusedOutlinePart,
                  let parts = editor.activeClip?.parts, let position = parts.firstIndex(where: { $0.id == id }) else { return .ignored }
            let destination = position + (key.key == .upArrow ? -1 : 1)
            if parts.indices.contains(destination) {
                editor.moveStoryPart(id, to: destination)
                if let entry = shell.outlineEntries.first(where: { $0.partID == id }) { shell.choose(.outline(entry.id), byClick: false) }
            }
            return .handled
        }
        .onDeleteCommand { if let id = focusedOutlinePart { editor.removeStoryPart(id) } }
    }

    private var focusedOutlinePart: String? {
        guard case .outline(let index) = shell.selection else { return nil }
        return shell.outlineEntries.first(where: { $0.id == index })?.partID
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 6) {
            SidebarActions(editor: editor)
            if editor.showsClipsModeCard { ClipsModeCard(editor: editor) }
            if editor.claudeModeOn, editor.claudeMode.phase != .idle { ClaudeModeCard(editor: editor) }
            if editor.showsClipStyleCard { ClipStyleCard(editor: editor) }
            if let note = editor.fallbackNote, !editor.suggestedClips.isEmpty { FallbackNote(note: note) }
            ForEach(editor.findSkillNotices, id: \.self) { FallbackNote(note: $0) }
            if editor.finding { FindingRow(editor: editor) }
            if editor.clipError == EditorModel.noClipsMatched { NoMatchRow(editor: editor) }
            if editor.suggestedClips.count > 1, editor.capabilities.ai {
                MakeTopRow(editor: editor, count: min(3, editor.suggestedClips.count))
            }
            if !editor.suggestedClips.isEmpty {
                Button("Keep All") { editor.keepAll() }.disabled(!editor.capabilities.edit)
            }
        }.padding(12).frame(width: 300)
    }
}

@MainActor struct ClipRow: View {
    @Bindable var shell: WorkspaceShell
    let editor: EditorModel
    let clip: ClipRange
    let suggested: Bool
    var focused = false
    var selectedFocused = false
    var strip = false
    @State var hovering = false
    @FocusState private var editing: Bool
    @Environment(\.controlActiveState) private var activeState

    private var title: String { clip.title ?? "Untitled clip" }

    var body: some View {
        let number = editor.clipNumber(clip.id) ?? 0
        let emphasized = selectedFocused && activeState == .key
        let duration = editor.editedDuration(clip)
        let metadata = StoryClipPresentation.metadata(clip, editedDuration: duration)
        let exportStatus: ClipExportStatus = suggested ? .none : editor.exportRowStatus(clip.id)
        HStack(spacing: 8) {
            Text("\(number)").font(DesignValues.mono(10)).foregroundStyle(SidebarStyle.meta(emphasized)).fixedSize().frame(minWidth: 13).accessibilityHidden(true)
                .columnLayoutEvidence("explorer.clipNumber", text: "\(number)")
            ExplorerThumbnail(editor: editor, clip: clip, emphasized: emphasized)
            if shell.renaming == clip.id {
                TextField("Clip title", text: $shell.renameDraft)
                    .textFieldStyle(.plain).font(.system(size: 13)).focused($editing)
                    .onAppear { editing = true }.onSubmit { shell.endRename() }.onExitCommand { shell.endRename(keep: false) }
            } else {
                Text(title).font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
                    .columnLayoutEvidence("explorer.clipTitle", text: title)
            }
            Spacer(minLength: 0)
            if let badge = metadata.badge {
                Text(badge).font(DesignValues.mono(10)).fixedSize()
                    .foregroundStyle(SidebarStyle.meta(emphasized))
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(.secondary.opacity(0.13), in: RoundedRectangle(cornerRadius: 4))
                    .columnLayoutEvidence("explorer.clipParts", text: badge)
            }
            if editor.containsAISpeech(clipID: clip.id) { ExplorerVoiceGlyph() }
            let checkLabel = clip.listenThrough?.label ?? "Not checked"
            if !strip {
                Text(checkLabel).font(.system(size: 10)).lineLimit(1)
                    .foregroundStyle(SidebarStyle.meta(emphasized)).help(checkLabel)
            }
            if strip {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(metadata.length).font(DesignValues.mono(10))
                    Text(editor.workspaceClipState(clip.id).rawValue).font(.system(size: 10))
                }.foregroundStyle(.secondary).fixedSize().help(checkLabel)
            } else if showsActions, metadata.badge == nil {
                HStack(spacing: 2) {
                    if editor.showsMakeItPostable(clip.id) {
                        MakeItRowButton(model: editor, clipID: clip.id) { editor.makeItPostable(clip.id) }
                    }
                    if shell.canRewriteExplorerClip(clip.id) || editor.bringBackRewriteMenuItem(for: .clip(clip.id)) != nil {
                        RewriteAsMenu(model: editor, scope: .clip(clip.id), label: "Rewrite clip \(number) as", place: "explorer.\(clip.id)",
                                      choose: { shell.rewriteExplorerClip(clip.id, as: $0) }, compact: true)
                            .focusable(false)
                            .columnLayoutEvidence("explorer.clipRewriteAs", text: "Rewrite as")
                    }
                    Menu {
                        ExplorerClipMenu(shell: shell, editor: editor, clip: clip, suggested: suggested)
                    } label: {
                        Image(systemName: "ellipsis").font(.system(size: 12)).frame(width: 22, height: 20).contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().frame(width: 22, height: 20)
                    .focusable(false).help("More").accessibilityLabel("More")
                    .columnLayoutEvidence("explorer.clipMore", text: "More")
                }
                .fixedSize().foregroundStyle(SidebarStyle.meta(emphasized))
                .columnLayoutEvidence("explorer.clipActions")
            } else if metadata.badge == nil, let state = editor.claudeClipState(clip.id) {
                // Claude mode's pill stands in for the score and length while Claude makes this clip, and after.
                ClaudeClipPill(state: state)
            } else {
                if suggested, let score = editor.suggestionScore(clip) {
                    Text("\(score)").font(DesignValues.mono(10)).foregroundStyle(DesignValues.color("ai.tint")).fixedSize()
                        .help("Score \(score)/10").accessibilityHidden(true)
                        .columnLayoutEvidence("explorer.clipScore", text: "\(score)")
                }
                Text(metadata.length).font(DesignValues.mono(11)).foregroundStyle(SidebarStyle.meta(emphasized)).fixedSize()
                    .columnLayoutEvidence("explorer.clipDuration", text: metadata.length)
            }
        }
        .frame(height: ExplorerMetrics.rowHeight).contentShape(Rectangle())
        .overlay(alignment: .leading) {
            if suggested {
                Path { path in path.move(to: CGPoint(x: -5, y: 4)); path.addLine(to: CGPoint(x: -5, y: 24)) }
                    .stroke(DesignValues.color("clip.label"), style: StrokeStyle(lineWidth: 2, dash: [3, 2])).accessibilityHidden(true)
            }
        }
        .modifier(ExplorerRowForeground(emphasized: emphasized))
        .overlay {
            if focused { RoundedRectangle(cornerRadius: 3).strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 2).padding(-2) }
        }
        .onChange(of: editing) { _, editing in if !editing, shell.renaming == clip.id { shell.endRename() } }
        .onHover { hovering = $0 }
        .help(suggested ? reason : exportStatus.label)
        .contextMenu {
            ExplorerClipMenu(shell: shell, editor: editor, clip: clip, suggested: suggested)
            if strip {
                Divider()
                Button("Keep Tab Open") { shell.pinExplorerRows([.clip(clip.id)]) }
            }
        }
        .accessibilityElement(children: shell.renaming == clip.id ? .contain : .combine)
        .accessibilityLabel(editor.workspaceClipSpokenLabel(clip, suggested: suggested, strip: strip, number: number, duration: duration))
        .accessibilityHint((suggested ? reason : exportStatus.label) + (editor.containsAISpeech(clipID: clip.id) ? ", AI modified" : ""))
        .accessibilityActions {
            if editor.showsMakeItPostable(clip.id) {
                Button("Make It Postable") { editor.makeItPostable(clip.id) }
                    .disabled(!editor.canMakeItPostable(clip.id)).accessibilityHint(editor.makeItRecordingReason(clip.id) ?? "")
            }
            let rewriteReason = editor.storyRewriteReason(for: .clip(clip.id))
            if shell.canRewriteExplorerClip(clip.id) || rewriteReason != nil {
                Button("Rewrite Clip \(number)") { shell.rewriteExplorerClip(clip.id) }
                    .disabled(rewriteReason != nil).accessibilityHint(rewriteReason ?? "")
            }
            Button("Captions") { shell.captionExplorerClip(clip.id) }
            Button("Find More Clips") { shell.findMoreClips() }.disabled(!shell.canFindMoreClips)
            Button("Export Clip") { shell.exportExplorerClip(clip.id) }.disabled(!shell.canExportExplorerClip(clip.id))
                .accessibilityHint(editor.recordingRenderReason(for: .clip(clip.id)) ?? "")
            if suggested {
                Button("Keep") { editor.keep(clip.id) }.disabled(!editor.capabilities.edit)
                Button("Dismiss") { editor.dismiss(clip.id) }.disabled(!editor.capabilities.edit || editor.chatDecisionReason(clip.id) != nil)
                    .help(editor.chatDecisionReason(clip.id) ?? "")
            } else {
                Button("Rename") { shell.beginRename(clip.id) }.disabled(!editor.capabilities.edit)
                Button("Remove") { editor.removeClip(clip.id) }.disabled(!editor.capabilities.edit || editor.chatDecisionReason(clip.id) != nil)
                    .help(editor.chatDecisionReason(clip.id) ?? "")
                if exportStatus == .failed {
                    Button("Retry export") { editor.retryExport(clip.id) }.disabled(!shell.canExportExplorerClip(clip.id))
                }
            }
        }
    }

    var showsActions: Bool { shell.selection == .clip(clip.id) || hovering || focused || selectedFocused }

    /// A suggestion's reason and score, "8/10 · Strong hook, one idea"; the planner's score once Make it postable ran.
    private var reason: String {
        guard let found = editor.foundSuggestion(clip) else { return "" }
        return "\(editor.suggestionScore(clip) ?? found.score)/10 · \(found.reason)"
    }

}

@MainActor struct SuggestedClipCard: View {
    let shell: WorkspaceShell
    let editor: EditorModel
    let clip: ClipRange
    var focused = false
    var selectedFocused = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let details = editor.suggestedCardDetails(clip) {
                Text(details.badge).font(DesignValues.mono(10).weight(.semibold))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(DesignValues.color("ai.tint").opacity(0.15), in: Capsule())
                    .columnLayoutEvidence("suggested.shape", text: details.badge)
                clipRow
                Text(details.summary).foregroundStyle(.secondary)
                ProposalPartsStrip(parts: details.parts)
                if !details.reason.isEmpty { Text(details.reason).fixedSize(horizontal: false, vertical: true) }
                if let missing = details.missing {
                    Text(missing).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .columnLayoutEvidence("suggested.notInTake", text: missing)
                }
                if focused || shell.selection == .clip(clip.id) { actions }
            } else { clipRow }
        }
        .font(VCType.small.font())
        .padding(.vertical, 6)
        .columnLayoutEvidence("suggested.card")
    }

    private var clipRow: some View {
        ClipRow(shell: shell, editor: editor, clip: clip, suggested: true, focused: focused, selectedFocused: selectedFocused)
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Button("Keep") { editor.keep(clip.id) }.buttonStyle(.borderedProminent).disabled(!editor.capabilities.edit)
                Button("Dismiss") { editor.dismiss(clip.id) }.disabled(!editor.capabilities.edit || editor.chatDecisionReason(clip.id) != nil)
                    .help(editor.chatDecisionReason(clip.id) ?? "")
            }
            Button(editor.makeItTitle(clipID: clip.id)) { editor.makeItPostable(clip.id) }
                .disabled(!editor.canMakeItPostable(clip.id))
                .help(editor.makeItRecordingReason(clip.id) ?? "").accessibilityHint(editor.makeItRecordingReason(clip.id) ?? "")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }
}

@MainActor extension EditorModel {
    func suggestedCardDetails(_ clip: ClipRange) -> (badge: String, summary: String, parts: [ProposalStripPart], reason: String, missing: String?)? {
        guard let found = foundSuggestion(clip) else { return nil }
        guard let ranges = clip.playPartIndices(in: words) else { return nil }
        let proposalParts = zip(ranges, clip.playParts).map { range, part in
            let reason = part.takeReason ?? found.parts?.first { $0.startWordId == part.startWordId && $0.endWordId == part.endWordId }?.takeReason
            return ClipProposal.Part(startWord: range.lowerBound, endWord: range.upperBound, takeReason: reason)
        }
        let parts = ProposalStripPart.from(proposalParts, words: words, clock: recordingClock)
        let kind: ClipProposal.NewClip.Kind = parts.count == 1 ? .stretch : clip.kind == .showreel ? .showreel : .story
        let score = suggestionScore(clip) ?? found.score
        let locations = parts.count > 1 ? "in your order, from \(parts.count) places in the take" : parts.first.map { "\(durationLabel($0.start))–\(durationLabel($0.start + $0.duration))" }
        let summary = [durationLabel(editedDuration(clip)), "\(score)/10", locations].compactMap { $0 }.joined(separator: " · ")
        let missing = found.notInTake.flatMap { $0.isEmpty ? nil : "Not in this take: \($0)" }
        return (kind.cardLabel(parts: parts.count), summary, parts.count > 1 || parts.contains { $0.takeReason != nil } ? parts : [], found.reason, missing)
    }
}

/// One menu definition for the native List and the standalone DEBUG rows.
@MainActor private struct ExplorerClipMenu: View {
    let shell: WorkspaceShell
    let editor: EditorModel
    let clip: ClipRange
    let suggested: Bool
    var body: some View {
        let voiceReason = editor.recordingVoiceReason(for: .clip(clip.id))
        let rewriteReason = editor.storyRewriteReason(for: .clip(clip.id))
        if editor.showsMakeItPostable(clip.id) {
            Button(editor.makeItTitle(clipID: clip.id)) { editor.makeItPostable(clip.id) }
                .disabled(!editor.canMakeItPostable(clip.id)).help(editor.makeItRecordingReason(clip.id) ?? "")
        }
        let recovery = editor.bringBackRewriteMenuItem(for: .clip(clip.id))
        if shell.canRewriteExplorerClip(clip.id) || rewriteReason != nil || recovery != nil {
            Button("Rewrite Clip \(editor.clipNumber(clip.id) ?? 0)") { shell.rewriteExplorerClip(clip.id) }
                .disabled(!shell.canRewriteExplorerClip(clip.id)).help(rewriteReason ?? "").accessibilityHint(rewriteReason ?? "")
            Menu("Rewrite As") {
                RewriteAsMenuItems(model: editor, place: "explorerMenu.\(clip.id)", recovery: recovery,
                                   tonesEnabled: shell.canRewriteExplorerClip(clip.id)) { shell.rewriteExplorerClip(clip.id, as: $0) }
            }
            .disabled(rewriteReason != nil && recovery == nil).help(rewriteReason ?? "").accessibilityHint(rewriteReason ?? "")
        }
        if let parts = clip.parts {
            Button("Revoice Whole Clip, with Lip Sync") {}.disabled(true)
                .help(voiceReason ?? StoryClipPresentation.lipSyncReason(partCount: parts.count))
            Button("Voice Options") { editor.openExplorerWholeClipVoice(clip.id) }
        } else {
            Button("Revoice Whole Clip, with Lip Sync") { editor.openExplorerWholeClipVoice(clip.id) }
                .disabled(voiceReason != nil).help(voiceReason ?? "")
        }
        Button("Voice Only the Changed Phrases") { editor.openExplorerWholeClipVoice(clip.id, whole: false) }
            .disabled(clip.parts != nil || voiceReason != nil).help(voiceReason ?? (clip.parts == nil ? "" : StoryClipPresentation.rewriteReason))
        Button("Redo Voice and Lip Sync") { editor.openExplorerWholeClipVoice(clip.id) }
            .disabled(clip.parts != nil || voiceReason != nil).help(voiceReason ?? clip.parts.map { StoryClipPresentation.lipSyncReason(partCount: $0.count) } ?? "")
            .disabled(!WholeClipRevoice.isRevoiced(clipId: clip.id, in: editor.project))
        // ✦ Ask Claude on the whole clip (design.md §6.8): attaches the clip and focuses Chat.
        if editor.project.edits.clips.contains(where: { $0.id == clip.id }) {
            Button("Ask Claude\u{2026}") { shell.choose(.clip(clip.id), byClick: false); editor.openAskClaude(clip: clip.id) }
        }
        Button("Captions") { shell.captionExplorerClip(clip.id) }
        Button("Find More Clips") { shell.findMoreClips() }.disabled(!shell.canFindMoreClips)
        Button("Export Clip…") { shell.exportExplorerClip(clip.id) }.disabled(!shell.canExportExplorerClip(clip.id))
            .help(editor.recordingRenderReason(for: .clip(clip.id)) ?? "")
        Divider()
        let keepReason = editor.workspaceClipKeepReason(clip.id)
        Button("Keep Clip") { editor.keep(clip.id) }.disabled(keepReason != nil).help(keepReason ?? "")
        if suggested {
            Button("Dismiss") { editor.dismiss(clip.id) }.disabled(!editor.capabilities.edit || editor.chatDecisionReason(clip.id) != nil)
                .help(editor.chatDecisionReason(clip.id) ?? "")
        } else {
            if editor.exportRowStatus(clip.id) == .failed {
                Button("Retry export") { editor.retryExport(clip.id) }.disabled(!shell.canExportExplorerClip(clip.id))
                    .help(editor.recordingRenderReason(for: .clip(clip.id)) ?? "")
            }
            Button("Rename…") { shell.beginRename(clip.id) }.disabled(!editor.capabilities.edit)
            Button("Copy Text") { copyText(clipText) }
            Divider()
            Button("Remove Clip") { editor.removeClip(clip.id) }.disabled(!editor.capabilities.edit || editor.chatDecisionReason(clip.id) != nil)
                .help(editor.chatDecisionReason(clip.id) ?? "")
        }
    }
    private var clipText: String {
        guard let lower = editor.index(clip.startWordId), let upper = editor.index(clip.endWordId), lower <= upper else { return "" }
        return editor.words[lower...upper].filter { !editor.cutWordIDs.contains($0.id) }.map { editor.text($0) }.joined(separator: " ")
    }
}

/// AI voice has one meaning and retains a spoken label on the enclosing row.
private struct ExplorerVoiceGlyph: View {
    var body: some View {
        Image(systemName: "waveform").font(.system(size: 11)).foregroundStyle(DesignValues.color("ai.tint")).accessibilityHidden(true)
    }
}

/// "✦ Make top 3 postable" under Suggested: the best three by score, made postable one after another.
@MainActor private struct MakeTopRow: View {
    let editor: EditorModel
    let count: Int
    var body: some View {
        let eligible = editor.makeTopEligibleClips.count
        let count = eligible == 0 ? self.count : min(self.count, eligible)
        let reason = editor.makeTopRecordingReason
        Button { editor.makeTopPostable(count) } label: {
            HStack(spacing: VCTokens.spacingLabelGap) {
                Text("✦").font(.system(size: 12)).foregroundStyle(DesignValues.color("ai.tint"))
                Text("Make top \(count) postable").font(.system(size: 12, weight: .medium))
                Spacer(minLength: 0)
            }
            .modifier(SidebarActionTarget())
        }
        .buttonStyle(.borderless)
        .disabled(!editor.canMakeTopPostable)
        .help(reason ?? "Claude makes the \(count) best suggestions postable, one after another. Each keeps its own spend cap.")
        .accessibilityHint(reason ?? "")
        .accessibilityLabel("Make top \(count) postable")
        .columnLayoutEvidence("explorer.makeTop", text: "Make top \(count) postable")
    }
}

/// "Answered by {fallback} because {model} was busy." under Suggested after a run the
/// fallback model answered (ai.md §4.3).
@MainActor private struct FallbackNote: View {
    let note: String
    var body: some View {
        Text(note).font(.system(size: 11)).foregroundStyle(DesignValues.color("text.secondary"))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 2)
    }
}

/// "Finding clips…" under Suggested while a connector runs, with Cancel and the
/// connector line (design §6.2 and §13).
@MainActor private struct FindingRow: View {
    let editor: EditorModel
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(editor.findProgressLine).font(.system(size: 13))
                Spacer(minLength: 4)
                Button { editor.findTask?.cancel() } label: { Text("Cancel").modifier(SidebarActionTarget()) }.buttonStyle(.borderless).font(.system(size: 13))
            }
            Text("\(editor.findConnector?.label ?? "AI") · reading \(durationLabel(editor.editedDuration(nil))) of transcript")
                .font(.system(size: 11)).foregroundStyle(DesignValues.color("text.secondary")).lineLimit(1)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }
}

/// The connector's "nothing matched" message under Suggested, with Find Clips….
@MainActor private struct NoMatchRow: View {
    let editor: EditorModel
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(EditorModel.noClipsMatched).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            Button { editor.requestFindClips() } label: { Text("Find Clips…").modifier(SidebarActionTarget()) }.controlSize(.small)
        }
        .padding(.vertical, 4)
    }
}

/// The section footer's actions: borderless buttons, never rows or arrow-key stops.
/// Under them, the setup callout when no connector is chosen, or a failure with Retry.
@MainActor private struct SidebarActions: View {
    @Bindable var editor: EditorModel
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            let untranscribed = SidebarStyle.untranscribedReason(editor)
            SidebarAction(title: "New Clip from Selection", symbol: "plus", hint: "⌥⌘K", enabled: !editor.selectedIDs.isEmpty, reason: untranscribed) { editor.makeClip() }
            SidebarAction(title: "Find Clips with AI", symbol: "sparkles", hint: "⇧⌘K", enabled: !editor.words.isEmpty && !editor.finding, reason: untranscribed) { editor.requestFindClips() }
            if editor.showAISetup {
                SidebarCallout {
                    Text("Choose how VoxClip finds clips: your API key, a model on this computer, or an installed CLI.")
                    Button { openVoxClipSettings(pane: "ai") } label: { Text("Set Up AI…").modifier(SidebarActionTarget()) }.controlSize(.small)
                    Text("You can also select words and press ⌥⌘K to make a clip yourself.").font(.system(size: 11)).foregroundStyle(DesignValues.color("text.secondary"))
                }
            } else if let error = editor.clipError, error != EditorModel.noClipsMatched, !editor.finding {
                SidebarCallout {
                    Text(error)
                    Button { editor.retryFindClips() } label: { Text("Retry").modifier(SidebarActionTarget()) }.controlSize(.small)
                }
            }
        }
        .padding(.top, VCTokens.spacing3)
    }
}

@MainActor private struct SidebarCallout<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .font(.system(size: 13))
            .fixedSize(horizontal: false, vertical: true)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) { Rectangle().fill(DesignValues.color("line.default")).frame(width: 1) }
            .padding(.top, VCTokens.spacing3)
            .accessibilityElement(children: .contain)
    }
}

@MainActor private struct SidebarAction: View {
    let title: String
    let symbol: String
    let hint: String
    let enabled: Bool
    /// Why the action is unavailable, as its tooltip.
    var reason: String?
    let perform: () -> Void

    var body: some View {
        Button(action: perform) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 12)).frame(width: 16)
                    .foregroundStyle(DesignValues.color(enabled ? "text.secondary" : "text.tertiary").opacity(enabled ? 1 : 0.55))
                Text(title).font(.system(size: 13))
                    .foregroundStyle(enabled ? DesignValues.color("text.primary") : DesignValues.color("text.tertiary").opacity(0.55))
                Spacer(minLength: 4)
                Text(hint).font(DesignValues.mono(11)).foregroundStyle(DesignValues.color("text.secondary").opacity(enabled ? 1 : 0.55))
            }
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .help(reason ?? "")
        .accessibilityLabel(title)
        .accessibilityHint(reason ?? "")
    }
}

/// On Home: up to 12 recent projects other than the open one. A click, or Return on the
/// selected row, opens the project in place; a missing video reads "Not found" and opens
/// Locate….
@MainActor struct ProjectsRail: View {
    let shell: WorkspaceShell

    var body: some View {
        let recents = shell.app.recentProjects
        VStack(spacing: 10) {
            Button { shell.toggleSidebar() } label: { Label("Projects", systemImage: "sidebar.left").labelStyle(.iconOnly) }
                .accessibilityValue(shell.sidebarOverlay ? "Expanded" : "Collapsed")
                .help("Projects")
            ForEach(shell.app.recent.prefix(3), id: \.self) { url in
                let title = recents.items[url]?.title ?? url.deletingPathExtension().lastPathComponent
                Button { shell.invokeRecentShortcut(url) } label: {
                    MediaThumbnail(status: recents.status(url), sources: recents.sources(url, row: true), surface: .row,
                                   unread: recents.items[url] == nil, cornerRadius: 3).frame(width: 26, height: 18)
                }
                .accessibilityLabel(title).help(title)
            }
            Spacer(minLength: 0)
        }
        .buttonStyle(.plain)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DesignValues.color("bg.window"))
        .task(id: shell.app.recent) { recents.refresh(shell.app.recent) }
        .modifier(EditorPaneFocus(model: shell.editor, pane: .sidebar))
    }
}

@MainActor private struct RecentSection: View {
    let shell: WorkspaceShell
    let projection: ShelfProjection
    let highlightedRecent: URL?
    var body: some View {
        // Recent lists every file except the open one; groups never thin it.
        let urls: [URL] = shell.shelfRecentRowURLs(projection)
        if !urls.isEmpty {
            Section {
                if shell.explorerExpanded(.recent) {
                    ForEach(urls, id: \.self) { url in
                        ProjectShelfRow(row: shell.shelfRow(url: url), shell: shell, emphasized: highlightedRecent == url, scope: "recent")
                            .tag(SidebarItem.recent(url))
                            .modifier(ShelfRowInsets(level: 0))
                    }
                }
            } header: { ExplorerHeader(shell: shell, section: .recent, count: urls.count).modifier(ShelfSectionGap()) }
            .collapsible(false)
            .accessibilityElement(children: .contain).accessibilityLabel(ExplorerSection.recent.accessibilityLabel(count: urls.count))
        }
    }
}

/// One project row for Recent, group members and import sections (design.md §3.4): a 36 × 20 poster, or a film or
/// broken-file glyph, never an empty tile; a one-line title cut in the middle so a file name keeps its suffix; and one
/// second line with the status or "duration · day · N clips". Always 40 pt. A row that can't open stays focusable.
@MainActor struct ProjectShelfRow: View {
    @FocusState private var sourceFocused: Bool
    let row: ShelfRowModel
    let shell: WorkspaceShell
    let emphasized: Bool
    /// The row's section, so a project in Recent and in a group has two identifiers: "recent", "group.<id>" or "history.<id>".
    let scope: String
    /// The manual group a member is dragged out of.
    var groupID: String? = nil
    /// "Remove", for a missing member of a manual group.
    var remove: (label: String, action: () -> Void)? = nil
    var occurrence: ShelfOccurrence? = nil

    private var identifier: String {
        if let occurrence { return occurrence.id }
        if scope == "recent", let url = row.url { return shell.recentIdentifier(url) }
        return "explorer.row.\(scope).\(row.reference.id)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
        if row.drag.hasProjectID {
            content.draggable(shell.dragPayload(ProjectGroupDrag(project: row.drag, groupID: groupID, title: row.title)) { sourceFocused = true })
        } else {
            content
        }
        if row.file == .videoMissing || row.file == .videoUnreadable {
            Button("Locate…", action: open)
                .buttonStyle(.borderless)
                .help("Locate the source video in the editor.")
                .accessibilityIdentifier(identifier + ".recovery.relink")
        } else if shell.repairID == identifier {
            let source = occurrence?.source ?? groupID.map { "group." + $0 } ?? (scope.hasPrefix("history.") && shell.app.projectImports.contains { $0.reference == row.reference } ? "imports" : "recent")
            ShelfRepair(shell: shell, row: row, source: source, identifier: identifier)
        }
        }.onChange(of: shell.repairID) { old, new in
            if old == identifier && new == nil { sourceFocused = true }
        }
    }

    private var content: some View {
        HStack(spacing: 4) {
            Button(action: open) {
                HStack(spacing: VCTokens.spacingRowGap) {
                    poster
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title).font(.system(size: VCTokens.sizeShelfRowText)).lineLimit(1).truncationMode(.middle)
                        secondLine
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: ExplorerMetrics.libraryRowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focused($sourceFocused)
            .accessibilityLabel(row.spokenLabel)
            .accessibilityValue(row.spokenValue)
            .accessibilityIdentifier(identifier)
            .help(rowHelp)
            .overlay { if sourceFocused || emphasized { RoundedRectangle(cornerRadius: 4).strokeBorder(DesignValues.color("focus.ring"), lineWidth: 2) } }
            // The open project's member row cancels its transcription the same way Full Take does.
            if row.isOpen, let editor = shell.editor, editor.progress != nil {
                Button { editor.workTask?.cancel(); editor.progress = nil } label: { Text("Cancel").modifier(SidebarActionTarget()) }
                    .buttonStyle(.borderless).font(.system(size: VCTokens.sizeShelfLabelText))
                    .accessibilityLabel("Cancel transcribing \(row.title)")
                    .accessibilityIdentifier("\(identifier).cancel")
                    .columnLayoutEvidence("\(identifier).cancel", text: "Cancel")
            }
            if scope == "activity", row.isOpen, let editor = shell.editor, editor.progress == nil,
               editor.exporting || editor.existingAgentChat?.isRunning == true {
                Button("Cancel") {
                    if editor.exporting { editor.exportTask?.cancel() } else { editor.existingAgentChat?.stop() }
                }.buttonStyle(.borderless).font(.system(size: VCTokens.sizeShelfLabelText))
                    .accessibilityLabel("Cancel work on \(row.title)").accessibilityIdentifier(identifier + ".cancel")
            }
            if let remove {
                Button(action: remove.action) {
                    Image(systemName: "minus.circle").font(.system(size: VCTokens.sizeShelfRowText)).frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.borderless).foregroundStyle(DesignValues.color("text.secondary"))
                .help(remove.label).accessibilityLabel(remove.label)
                .accessibilityIdentifier("\(identifier).remove")
            }
        }
        .modifier(ExplorerRowForeground(emphasized: emphasized))
        .modifier(ShelfHover())
        .help(rowHelp)
        .columnLayoutEvidence(scope == "recent" ? "explorer.row.recent." + (row.reference.path ?? row.reference.id) : identifier, text: row.title)
    }

    private var rowHelp: String {
        let path = row.reference.path ?? row.title
        guard let names = occurrence?.memberships else { return path }
        return "Groups: " + names + "\n" + path
    }

    private func open() {
        shell.invokeShelf(row, id: identifier)
    }

    @ViewBuilder private var poster: some View {
        let size = ExplorerMetrics.thumbnailSize
        if row.item != nil, let url = row.url {
            MediaThumbnail(status: row.media, sources: shell.app.recentProjects.sources(url, row: true), surface: .row, unread: false, cornerRadius: 3)
                .frame(width: size.width, height: size.height)
        } else {
            let warning = [.projectMissing, .projectUnreadable, .unsaved].contains(row.file)
            RoundedRectangle(cornerRadius: 3).fill(DesignValues.color(warning ? "status.warningBackground" : "bg.muted"))
                .overlay {
                    Image(systemName: warning ? "doc.questionmark" : "film").font(.system(size: VCTokens.sizeShelfLabelText))
                        .foregroundStyle(DesignValues.color(warning ? "status.warning" : "text.secondary"))
                }
                .frame(width: size.width, height: size.height)
                .accessibilityHidden(true)
        }
    }

    private var secondLine: some View {
        let line = row.line.kind == .meta ? occurrence?.memberships.map { ShelfLine(kind: .meta, text: $0) } ?? row.line : row.line
        return ShelfLineText(line: line, emphasized: emphasized)
    }
}

/// A row's second line: a warning or Needs review in `status.warning` with its glyph, a job or the meta in the meta colour.
struct ShelfLineText: View {
    let line: ShelfLine
    let emphasized: Bool
    var mono = false
    var body: some View {
        switch line.kind {
        case .warning, .review:
            HStack(spacing: 4) {
                Image(systemName: line.kind == .review ? "clock" : "exclamationmark.triangle").accessibilityHidden(true)
                Text(line.text).lineLimit(1)
            }
            .font(.system(size: VCTokens.sizeShelfLabelText))
            .foregroundStyle(emphasized ? SidebarStyle.meta(true) : DesignValues.color("status.warning"))
        case .job, .meta:
            Text(line.text.isEmpty ? " " : line.text).font(mono ? DesignValues.mono(VCTokens.sizeShelfLabelText) : .system(size: VCTokens.sizeShelfLabelText)).monospacedDigit()
                .foregroundStyle(SidebarStyle.meta(emphasized)).lineLimit(1)
        }
    }
}

/// A row's thumbnail (design §3.4 and §5.4): the scope's first kept frame and its
/// caption card at sidebar size (no plates), between which VoxClipCore's precedence
/// picks. It regenerates when the scope's card, the caption style or the media changes.
@MainActor private struct ExplorerThumbnail: View {
    let editor: EditorModel
    let clip: ClipRange?
    let emphasized: Bool
    @State private var frame: CGImage?
    @State private var card: CGImage?
    @State private var drawn = CaptionCardText.none

    private struct Key: Equatable {
        let text: CaptionCardText
        let styleId: String
        let overrides: String
        let frameTime: Double?
        let source: String
        let ready: Bool
    }

    var body: some View {
        let app = editor.app
        let size = ExplorerMetrics.thumbnailSize
        let scope: CaptionCardScope = clip.map { .clip($0.id) } ?? .fullTake
        // Each clip's row shows its own caption look (design.md §6.6).
        let project = editor.project.resolvingCaptions(forClip: clip?.id)
        let key = Key(text: editor.cardText(scope, wordsVisible: app.bool("general.showPlaceholderWords", fallback: true)), styleId: app.cardStyle(for: project)?.id ?? "",
                      overrides: (try? String(decoding: JSONEncoder().encode(project.captions.overrides), as: UTF8.self)) ?? "",
                      frameTime: editor.firstKeptTime(clip), source: editor.sourceURL.path,
                      ready: editor.mediaResolved && !editor.mediaUnreadable && !editor.document.demo && project.media.source.video != nil)
        MediaThumbnail(status: status, sources: StandInSources(frame: frame, card: drawn, styleId: key.styleId, cardImage: card), surface: .row, cornerRadius: 3)
            .frame(width: size.width, height: size.height)
            .columnLayoutEvidence("explorer.thumbnail")
            .overlay {
                if emphasized { RoundedRectangle(cornerRadius: 3).strokeBorder(Color(nsColor: .alternateSelectedControlTextColor).opacity(0.55), lineWidth: 1) }
            }
            .task(id: key) { await load(key, size: size) }
    }

    /// Clip rows have no transcribing state: clips need words (§5.4.4 d).
    private var status: MediaStatus {
        if clip != nil, case .transcribing = editor.mediaStatus { return .none }
        return editor.mediaStatus
    }

    private func load(_ key: Key, size: CGSize) async {
        let app = editor.app, project = editor.project.resolvingCaptions(forClip: clip?.id)
        var image: CGImage?
        if let style = app.styles.first(where: { $0.id == key.styleId }) {
            image = await app.captions.card(CaptionCardInput(text: key.text, style: style, previewBackground: app.previewBackgrounds[style.id], overrides: project.captions.overrides,
                                                             language: project.transcript?.language, fit: .row()))
        }
        guard !Task.isCancelled else { return }
        card = image
        drawn = key.text
        guard key.ready else { frame = nil; return }
        let lower = clip.flatMap { range in editor.words.first { $0.id == range.startWordId }?.start } ?? 0
        let upper = clip.flatMap { range in editor.words.first { $0.id == range.endWordId }?.end } ?? project.media.source.durationSeconds
        let result = await ThumbnailCache.shared.frame(of: editor.sourceURL, contentKey: project.media.source.contentKey, at: key.frameTime ?? 0,
                                                       scope: lower...max(lower, upper), filling: size, cache: app.locations.cache)
        switch result {
        case .frame(let image)?: frame = image
        case .black?, .unreadable?: frame = nil
        case nil: break
        }
    }
}

@MainActor private struct ExplorerRowForeground: ViewModifier {
    let emphasized: Bool
    @Environment(\.controlActiveState) private var activeState

    func body(content: Content) -> some View {
        content.foregroundStyle(emphasized && activeState == .key ? Color(nsColor: .alternateSelectedControlTextColor) : DesignValues.color("text.primary"))
    }
}

@MainActor enum SidebarStyle {
    /// Meta text: text.tertiary, or the selected-text colour in a focused selected row.
    /// It is full strength, not the delta's 88%, so 11 pt meta reads at 4.5:1 on the
    /// dark accent selection.
    static func meta(_ emphasized: Bool) -> Color {
        emphasized ? Color(nsColor: .alternateSelectedControlTextColor) : DesignValues.color("text.tertiary")
    }
    /// Full Take's meta: its edited length, or "Not transcribed" (design C7).
    static func fullTakeMeta(_ editor: EditorModel) -> String {
        editor.transcribed ? durationLabel(editor.editedDuration(nil)) : "Not transcribed"
    }
    /// Why the clip actions are unavailable before transcription (design C7).
    static func untranscribedReason(_ editor: EditorModel) -> String? {
        editor.transcribed ? nil : "Transcribe the video to select words."
    }
    /// "2 minutes 10 seconds", "20 seconds".
    static func spokenDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded()), minutes = total / 60, rest = total % 60
        let parts = [minutes > 0 ? "\(minutes) \(minutes == 1 ? "minute" : "minutes")" : nil, rest > 0 || minutes == 0 ? "\(rest) \(rest == 1 ? "second" : "seconds")" : nil]
        return parts.compactMap { $0 }.joined(separator: " ")
    }
}

#if DEBUG
/// Production Explorer rows without a native List for the existing DEBUG row captures.
/// Captures obey the same unlocked, idle console gate as the window scenes.
@MainActor struct ExplorerRowsPreview: View {
    let shell: WorkspaceShell
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let document = shell.document, let editor = shell.editor {
                ProjectSection(shell: shell, document: document, editor: editor, listFocused: false).padding(.horizontal, 12)
            }
            Spacer(minLength: 0)
            if let editor = shell.editor { ExplorerLibrarySections(shell: shell, editor: editor) }
        }
        .frame(width: shell.layout.explorerWidth, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(DesignValues.color("bg.window"))
    }
}
#endif
