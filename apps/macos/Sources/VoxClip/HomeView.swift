import SwiftUI
import VoxClipCore

/// Home in the main window (design.md §7, issue #151): "Your workspace" with projects,
/// or First run ("Drop a video. Get a post.") when no projects exist yet.
@MainActor struct HomeView: View {
    let shell: WorkspaceShell
    @State private var sortByName = false
    @State private var contentWidth: CGFloat = 960
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var readiness: ConnectorStatus? { app.detectedConnectorStatus[app.string("llm.connector")] }
    private var app: AppModel { shell.app }
    private static let startID = "home-start"
    /// Open and Import wait for a running import; the inline progress row above says why.
    private var importing: Bool { shell.importProgress != nil }

    static let workspaceEyebrow = "VoxClip Home"
    static let workspaceHeadline = "Your workspace"
    static let workspaceSubtitle = "Pick up a cut or start with a new take."
    static let continueEyebrow = "Continue editing"
    static let recentSectionTitle = "Recent projects"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    notices
                    if let undo = shell.recoveryUndo {
                        HStack { Text(undo.message); Button("Undo") { Task { await shell.undoRecovery() } } }
                    }
                    if shell.showsFirstRun {
                        HomeStartView(dropTargeted: shell.dropTargeted, connectorReady: readiness == .ready, choose: choose)
                            .disabled(importing)
                            .id(Self.startID)
                        callouts
                    } else {
                        workspaceHeader
                        if shell.cardImport.folder != nil {
                            CardImportView(shell: shell)
                                .padding(.top, VCTokens.spacing5)
                        } else {
                            callouts
                            if app.recentProjects.libraryState == "recovery" { Text("Projects need attention").font(.headline) }
                            ForEach(shell.shelfOccurrences.filter { occurrence in
                                let row = occurrence.row
                                return row.file == .projectMissing || row.file == .projectUnreadable || row.file == .unsaved
                            }) { occurrence in
                                let home = ShelfOccurrence(row: occurrence.row, source: occurrence.source, id: "home." + occurrence.id)
                                ProjectShelfRow(row: home.row, shell: shell, emphasized: false, scope: "home", occurrence: home).disabled(importing)
                            }
                            if let featured = partition.featured {
                                ContinueEditingCard(
                                    url: featured,
                                    item: app.recentProjects.items[featured],
                                    lastOpenedAt: app.lastOpenedAt(for: featured),
                                    sources: app.recentProjects.sources(featured),
                                    status: app.recentProjects.status(featured),
                                    isOpen: shell.document?.fileURL?.standardizedFileURL == featured.standardizedFileURL,
                                    importing: importing,
                                    shell: shell
                                )
                                .padding(.top, VCTokens.spacing6)
                            }
                        }
                        if showsRecentSection {
                            recentHeader
                                .padding(.top, VCTokens.spacing7)
                            recentGrid
                                .padding(.top, VCTokens.spacing4)
                        }
                    }
                }
                .padding(.horizontal, VCTokens.spacing8)
                .padding(.top, VCTokens.spacing7)
                .padding(.bottom, VCTokens.spacing8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
            }
            .onChange(of: shell.dropTargeted) { _, targeted in
                guard targeted, shell.showsStartScreen, !importing else { return }
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo(Self.startID, anchor: .top) }
            }
        }
        .background(DesignValues.color("bg.surface"))
        .task { shell.cardImport.removableCards() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in shell.cardImport.removableCards(); app.recentProjects.recheckFailed() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in shell.cardImport.removableCards() }
        .task(id: app.recent) { app.recentProjects.refresh(app.recent) }
        // Projects without a file watch are read again here, also while the Projects panel is hidden.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in app.recentProjects.recheckFailed() }
        .onChange(of: app.bool("general.showPlaceholderWords", fallback: true)) { app.recentProjects.refresh(app.recent) }
        .onChange(of: app.string("captions.defaultStyleId", fallback: "vox-highlight")) { app.recentProjects.refresh(app.recent) }
    }

    @ViewBuilder private var notices: some View {
        if let progress = shell.importProgress {
            HStack {
                ProgressView().controlSize(.small)
                Text(progress)
                Button("Cancel") { shell.cancelImport() }
            }
            .padding(.bottom, 12)
        }
        if let notice = shell.notice { InlineNotice(text: notice) }
        if let error = app.startupError { InlineNotice(text: UserMessages.message(error)) }
        if let notice = app.notice { InlineNotice(text: notice) }
    }

    private func choose(_ action: HomeFileAction) {
        action.perform { projectsOnly, moviesOnly in
            chooseFile(app: app, projectsOnly: projectsOnly, moviesOnly: moviesOnly)
        }
    }

    private var workspaceHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom, spacing: 16) {
                workspaceHeaderText
                Spacer(minLength: 12)
                openProjectButton
            }
            VStack(alignment: .leading, spacing: 12) {
                workspaceHeaderText
                openProjectButton
            }
        }
    }

    private var workspaceHeaderText: some View {
        VStack(alignment: .leading, spacing: 6) {
            HomeEyebrow(text: Self.workspaceEyebrow)
            Text(Self.workspaceHeadline)
                .font(.system(size: 40, weight: .bold))
                .tracking(-1.4)
                .foregroundStyle(DesignValues.color("text.primary"))
                .accessibilityAddTraits(.isHeader)
            Text(Self.workspaceSubtitle)
                .font(.system(size: 13))
                .foregroundStyle(DesignValues.color("text.secondary"))
        }
    }

    private var openProjectButton: some View {
        Button { choose(.openProject) } label: {
            Label(HomeFileAction.openProject.title, systemImage: "folder")
        }
        .buttonStyle(.bordered)
        .disabled(importing)
        .fixedSize()
    }

    static func showsHarnessSignIn(readiness: ConnectorStatus?, result: String?) -> Bool {
        readiness == .cliSignedOut || result != nil
    }

    @ViewBuilder private var callouts: some View {
        if let provider = app.providers.first(where: { $0.id == app.string("llm.connector") }),
           provider.cli != nil,
           Self.showsHarnessSignIn(readiness: readiness, result: app.harnessSignIn.message(for: provider)) {
            VStack(alignment: .leading, spacing: 6) {
                Text(readiness == .cliSignedOut ? "Sign in to \(provider.shortName) in the AI picker to use Find Clips with AI." : "Who does the work")
                HomeHarnessPicker(app: app).frame(width: 200, height: HarnessPicker.height)
                if let result = app.harnessSignIn.message(for: provider) { Text(result).font(VCType.small.font()) }
            }
            .padding(.top, VCTokens.spacing5)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("AI sign-in")
        }
        if let update = app.update {
            HomeCallout(text: "VoxClip \(update.version) is available.", action: "Download") {
                NSWorkspace.shared.open(update.htmlURL)
            }
            .padding(.top, VCTokens.spacing5)
        }
        if let callout = aiCallout {
            HomeCallout(text: callout.text, action: callout.action, perform: callout.perform)
                .padding(.top, VCTokens.spacing5)
        }
    }

    /// The four readiness variants of design §7; hidden when the connector is ready.
    private var aiCallout: (text: String, action: String, perform: () -> Void)? {
        guard let provider = app.providers.first(where: { $0.id == app.string("llm.connector") }) else {
            return ("Find Clips with AI isn't set up yet. You can still make clips by hand.", "Set Up AI…", { openVoxClipSettings(pane: "ai") })
        }
        switch readiness {
        case .cliSignedOut: return nil
        case .needsKey:
            return ("Add your \(provider.label) key to use Find Clips with AI. You can still make clips by hand.", "Set Up AI…", { openVoxClipSettings(pane: "ai") })
        case .notRunning:
            return ("\(provider.label) isn't running, so Find Clips with AI can't run.", "Set Up AI…", { openVoxClipSettings(pane: "ai") })
        default:
            return nil
        }
    }

    private var existingRecents: [URL] {
        app.recent.filter { app.recentProjects.failed[$0.standardizedFileURL] == nil }
    }

    private var trimmedQuery: String {
        shell.homeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool { !trimmedQuery.isEmpty }

    private var partition: (featured: URL?, grid: [URL]) {
        let recents = app.recentProjects
        let named = existingRecents.map { (url: $0, title: recents.items[$0]?.title ?? $0.deletingPathExtension().lastPathComponent) }
        return Self.workspaceProjects(named, query: shell.homeQuery, sortByName: sortByName)
    }

    private var showsRecentSection: Bool {
        isSearching || !partition.grid.isEmpty
    }

    /// Splits recent projects into the featured Continue editing card and the Recent projects grid.
    /// While searching, Continue editing hides and every matching project appears in the grid.
    static func workspaceProjects(
        _ projects: [(url: URL, title: String)],
        query: String,
        sortByName: Bool
    ) -> (featured: URL?, grid: [URL]) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !needle.isEmpty {
            let matches = projects.filter { $0.title.localizedCaseInsensitiveContains(needle) }
            let ordered = sortByName ? matches.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending } : matches
            return (nil, ordered.map(\.url))
        }
        guard let first = projects.first else { return (nil, []) }
        let rest = Array(projects.dropFirst())
        let ordered = sortByName ? rest.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending } : rest
        return (first.url, ordered.map(\.url))
    }

    private var recentHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(Self.recentSectionTitle)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(DesignValues.color("text.primary"))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Menu {
                Picker("Sort projects", selection: $sortByName) {
                    Text("Last opened").tag(false)
                    Text("Name").tag(true)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                Label(sortByName ? "Name" : "Last opened", systemImage: "clock")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .font(.system(size: 12))
            .tint(DesignValues.color("text.secondary"))
            .accessibilityLabel("Sort recent projects")
        }
    }

    private var gridColumns: [GridItem] {
        let available = max(200, contentWidth - VCTokens.spacing8 * 2)
        let count = available >= 740 ? 3 : available >= 460 ? 2 : 1
        return Array(repeating: GridItem(.flexible(minimum: 180), spacing: 16, alignment: .top), count: count)
    }

    @ViewBuilder private var recentGrid: some View {
        let urls = partition.grid
        let recents = app.recentProjects
        if urls.isEmpty && isSearching {
            HStack(spacing: 12) {
                Text("No projects match “\(trimmedQuery)”.")
                    .font(.system(size: 13))
                    .foregroundStyle(DesignValues.color("text.secondary"))
                Button("Clear") { shell.homeQuery = "" }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Clear search")
                    .accessibilityIdentifier("voxclip.home.search.clear")
            }
            .padding(.top, VCTokens.spacing2)
        } else {
            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 16) {
                ForEach(urls, id: \.self) { url in
                    RecentCard(
                        url: url,
                        item: recents.items[url],
                        lastOpenedAt: app.lastOpenedAt(for: url),
                        sources: recents.sources(url),
                        status: recents.status(url),
                        isOpen: shell.document?.fileURL?.standardizedFileURL == url.standardizedFileURL,
                        importing: importing,
                        shell: shell
                    )
                }
            }
        }
    }
}

/// One informational callout row on Home (design §7, macOS).
@MainActor private struct HomeCallout: View {
    let text: String
    let action: String
    let perform: () -> Void
    var body: some View {
        HStack(spacing: VCTokens.spacingRowGap) {
            Image(systemName: "sparkles").foregroundStyle(DesignValues.color("text.secondary"))
            Text(text).foregroundStyle(DesignValues.color("text.primary"))
            Spacer(minLength: VCTokens.spacing4)
            Button(action, action: perform)
        }
        .font(.system(size: 13))
        .padding(.leading, VCTokens.spacing4).padding(.trailing, VCTokens.spacing3)
        .frame(minHeight: 40)
        .background(DesignValues.color("status.infoBackground"), in: .rect(cornerRadius: VCTokens.radiusPane))
        .accessibilityElement(children: .contain)
    }
}

/// Featured "Continue editing" card for the most recently opened project (mockup frame 01).
@MainActor private struct ContinueEditingCard: View {
    let url: URL
    let item: RecentProject?
    let lastOpenedAt: Date?
    let sources: StandInSources
    let status: MediaStatus
    let isOpen: Bool
    let importing: Bool
    let shell: WorkspaceShell

    private var title: String { item?.title ?? url.deletingPathExtension().lastPathComponent }
    private var transcription: EditorModel? {
        guard isOpen, let editor: EditorModel = shell.editor else { return nil }
        return editor.transcriptionStatus != nil ? editor : nil
    }
    private var shownStatus: MediaStatus { transcription?.transcriptionStatus ?? status }
    private var fullTakeTag: String {
        RecentOpenHistory.fullTakeTag(durationSeconds: item.map { $0.editedDuration ?? $0.duration })
    }
    private var openedLine: String? {
        guard let item else { return nil }
        return RecentOpenHistory.continueOpenedLine(
            lastOpenedAt: lastOpenedAt,
            modifiedAt: item.modified,
            isOpen: isOpen,
            relativeDay: { RecentProjects.relativeDay($0, now: $1) }
        )
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                still
                    .frame(minWidth: 340, maxWidth: 540, minHeight: 268, maxHeight: 296)
                details
                    .frame(minWidth: 260, maxWidth: .infinity, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 0) {
                still
                    .aspectRatio(16 / 9, contentMode: .fill)
                details
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(DesignValues.color("bg.window"))
        .clipShape(.rect(cornerRadius: VCTokens.radiusLg))
        .overlay {
            RoundedRectangle(cornerRadius: VCTokens.radiusLg)
                .strokeBorder(DesignValues.color("line.edge"))
        }
        .contextMenu {
            Button("Open") { open() }.disabled(importing)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Remove from List") { removeFromList() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(shownStatus.spokenState.map { "Continue editing, \(title), \($0)" } ?? "Continue editing, \(title)")
    }

    private var still: some View {
        Button { open() } label: {
            MediaThumbnail(status: shownStatus, sources: sources, unread: item == nil, duration: nil, cornerRadius: 0)
                .overlay(alignment: .bottomLeading) {
                    MediaChip(text: fullTakeTag, icon: "film")
                        .padding(12)
                }
                .clipped()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(importing)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(HomeView.continueEyebrow)
                .textCase(.uppercase)
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.55)
                .foregroundStyle(DesignValues.color("text.secondary"))
            Text(title)
                .font(.system(size: 26, weight: .bold))
                .tracking(-0.5)
                .foregroundStyle(DesignValues.color("text.primary"))
                .lineLimit(2)
            statusSummary
            Button { open() } label: {
                Label("Open project", systemImage: "arrow.right")
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(importing)
            .padding(.top, 8)
        }
        .padding(28)
    }

    @ViewBuilder private var statusSummary: some View {
        switch shownStatus {
        case .missing:
            warning("Video not found.")
        case .unreadable:
            warning("Can't read video.")
        case .transcribing:
            HStack(spacing: 8) {
                Text("Transcribing on this Mac")
                    .font(.system(size: 13))
                    .foregroundStyle(DesignValues.color("text.secondary"))
                Button("Cancel", action: cancelTranscription)
                    .buttonStyle(.link)
                    .underline()
                    .foregroundStyle(DesignValues.color("text.primary"))
            }
        case .loading:
            Text("Loading…")
                .font(.system(size: 13))
                .foregroundStyle(DesignValues.color("text.secondary"))
        default:
            if let item {
                VStack(alignment: .leading, spacing: 3) {
                    Text(RecentOpenHistory.continueSummary(
                        keptClips: item.keptClips,
                        editedDuration: item.editedDuration,
                        sourceDuration: item.duration
                    ))
                    .font(.system(size: 13))
                    .foregroundStyle(DesignValues.color("text.secondary"))
                    .monospacedDigit()
                    if let openedLine {
                        Text(openedLine)
                            .font(.system(size: 13))
                            .foregroundStyle(DesignValues.color("text.secondary"))
                    }
                }
            }
        }
    }

    private func warning(_ text: String) -> some View {
        HStack(spacing: 6) {
            Label(text, systemImage: "exclamationmark.triangle").labelStyle(.titleAndIcon)
            Button("Locate…", action: locate)
                .buttonStyle(.link)
                .underline()
                .disabled(importing)
                .accessibilityLabel("Locate the video for \(title)")
        }
        .font(.system(size: 13))
        .foregroundStyle(DesignValues.color("status.warning"))
    }

    private func open() { shell.invokeShelf(shell.shelfRow(url: url), id: "home." + shell.recentIdentifier(url)) }
    private func locate() { Task { await shell.locateMedia(for: url) } }
    private func cancelTranscription() { transcription?.workTask?.cancel(); transcription?.progress = nil }
    private func removeFromList() { HomeRecentRemoval.remove(url, app: shell.app) }
}

/// A recent project's card in the 3-column Recent projects grid (design §7, mockup frame 01).
@MainActor private struct RecentCard: View {
    let url: URL
    let item: RecentProject?
    let lastOpenedAt: Date?
    let sources: StandInSources
    let status: MediaStatus
    let isOpen: Bool
    let importing: Bool
    let shell: WorkspaceShell

    private var title: String { item?.title ?? url.deletingPathExtension().lastPathComponent }
    private var transcription: EditorModel? {
        guard isOpen, let editor: EditorModel = shell.editor else { return nil }
        return editor.transcriptionStatus != nil ? editor : nil
    }
    private var shownStatus: MediaStatus { transcription?.transcriptionStatus ?? status }
    private var displayDate: Date? { lastOpenedAt ?? item?.modified }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { shell.invokeShelf(shell.shelfRow(url: url), id: "home." + shell.recentIdentifier(url)) } label: {
                VStack(alignment: .leading, spacing: 0) {
                    MediaThumbnail(status: shownStatus, sources: sources, unread: item == nil, duration: item?.duration, cornerRadius: 0)
                        .aspectRatio(16 / 9, contentMode: .fill)
                        .clipped()
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                            .foregroundStyle(DesignValues.color("text.primary"))
                        meta
                            .font(.system(size: 11))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(importing)
        }
        .background(DesignValues.color("bg.window"))
        .clipShape(.rect(cornerRadius: VCTokens.radiusPane))
        .overlay {
            RoundedRectangle(cornerRadius: VCTokens.radiusPane)
                .strokeBorder(DesignValues.color("line.edge"))
        }
        .contextMenu {
            Button("Open") { shell.invokeShelf(shell.shelfRow(url: url), id: "home." + shell.recentIdentifier(url)) }.disabled(importing)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Remove from List") { HomeRecentRemoval.remove(url, app: shell.app) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(shownStatus.spokenState.map { "\(title), \($0)" } ?? title)
        .accessibilityHint(accessibilityHintText)
        .accessibilityActions {
            if shownStatus == .missing || shownStatus == .unreadable {
                Button("Locate the video for \(title)", action: locate)
            }
            if transcription != nil {
                Button("Cancel transcription", action: cancelTranscription)
            }
        }
    }

    private var accessibilityHintText: String {
        guard let item, let date = displayDate else { return "" }
        let label = lastOpenedAt != nil ? "last opened" : "edited"
        return "\(durationLabel(item.duration)), \(RecentOpenHistory.clipPhrase(item.keptClips)), \(label) \(RecentProjects.relativeDay(date))"
    }

    private func locate() { Task { await shell.locateMedia(for: url) } }
    private func cancelTranscription() { transcription?.workTask?.cancel(); transcription?.progress = nil }

    @ViewBuilder private var meta: some View {
        switch shownStatus {
        case .missing: warning("Video not found.")
        case .unreadable: warning("Can't read video.")
        case .transcribing:
            HStack(spacing: 6) {
                Text("Transcribing on this Mac").foregroundStyle(DesignValues.color("text.secondary"))
                Button("Cancel", action: cancelTranscription)
                    .buttonStyle(.link)
                    .underline()
                    .foregroundStyle(DesignValues.color("text.primary"))
            }
        case .loading:
            Text("Loading…").foregroundStyle(DesignValues.color("text.secondary"))
        default:
            if let item, let date = displayDate {
                Text(RecentOpenHistory.cardMeta(
                    keptClips: item.keptClips,
                    day: RecentProjects.relativeDay(date),
                    isOpen: isOpen
                ))
                .foregroundStyle(DesignValues.color("text.secondary"))
                .monospacedDigit()
                .lineLimit(1)
            }
        }
    }

    private func warning(_ text: String) -> some View {
        HStack(spacing: 6) {
            Label(text, systemImage: "exclamationmark.triangle").labelStyle(.titleAndIcon)
            Button("Locate…", action: locate)
                .buttonStyle(.link)
                .underline()
                .disabled(importing)
                .accessibilityLabel("Locate the video for \(title)")
        }
        .foregroundStyle(DesignValues.color("status.warning"))
    }
}

@MainActor private enum HomeRecentRemoval {
    static func remove(_ url: URL, app: AppModel) {
        Task { await app.shell.recover(app.shell.shelfRow(url: url), source: "recent", remove: true) }
    }
}
