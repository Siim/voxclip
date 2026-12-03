import SwiftUI
import VoxClipCore

/// Home in the main window (design §7).
@MainActor struct HomeView: View {
    let shell: WorkspaceShell
    @State private var sortByName = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var readiness: ConnectorStatus? { app.detectedConnectorStatus[app.string("llm.connector")] }
    private var app: AppModel { shell.app }
    private static let types = "MOV, MP4, M4V"
    private static let dashedStroke = StrokeStyle(lineWidth: 1.5, dash: [6, 4])
    static let noRecentProjects = "No recent projects yet"
    static let recentProjectsDetail = "Projects you make or open will appear here."
    private static let startID = "home-start"
    /// Open and Import wait for a running import; the inline progress row above says why.
    private var importing: Bool { shell.importProgress != nil }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                notices
                if shell.showsStartScreen {
                    HomeStartView(dropTargeted: shell.dropTargeted, connectorReady: readiness == .ready, choose: choose)
                        .disabled(importing).id(Self.startID)
                    startRecents.padding(.top, VCTokens.spacing5)
                    HomeStartTools().padding(.top, VCTokens.spacing5)
                    callouts
                } else {
                    dropBar
                    if shell.cardImport.folder != nil { CardImportView(shell: shell).padding(.top, VCTokens.spacing5) }
                    else { callouts }
                    recentHeader.padding(.top, VCTokens.spacing7)
                    recentGrid.padding(.top, VCTokens.spacingGroupGap)
                }
            }
            .padding(.horizontal, VCTokens.spacing8)
            .padding(.top, VCTokens.spacing7)
            .padding(.bottom, VCTokens.spacing8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The start screen's source card is the drop target, so bring it into view while a file is dragged over.
        .onChange(of: shell.dropTargeted) { _, targeted in
            // While importing, the progress row and Cancel at the top stay in view instead.
            guard targeted, shell.showsStartScreen, !importing else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo(Self.startID, anchor: .top) }
        }
        }
        .background(DesignValues.color("bg.surface"))
        .task { shell.cardImport.removableCards() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in shell.cardImport.removableCards() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in shell.cardImport.removableCards() }
        .task(id: app.recent) { app.recentProjects.refresh(app.recent) }
        .onChange(of: app.bool("general.showPlaceholderWords", fallback: true)) { app.recentProjects.refresh(app.recent) }
        .onChange(of: app.string("captions.defaultStyleId", fallback: "vox-highlight")) { app.recentProjects.refresh(app.recent) }
    }

    @ViewBuilder private var notices: some View {
        if let progress = shell.importProgress {
            HStack { ProgressView().controlSize(.small); Text(progress); Button("Cancel") { shell.cancelImport() } }.padding(.bottom, 12)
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

    private var dropBar: some View {
        HStack(spacing: VCTokens.spacing4) {
            Image(systemName: "square.and.arrow.down").font(.system(size: 17)).foregroundStyle(DesignValues.color("text.secondary"))
            Text("Drop a talking-head video or a folder, or")
            HomeFileButtons(choose: choose).disabled(importing)
            Spacer(minLength: VCTokens.spacing4)
            Label("\(Self.types) · stays on this Mac", systemImage: "lock")
                .font(.system(size: 11)).foregroundStyle(DesignValues.color("text.secondary")).lineLimit(1)
        }
        .font(.system(size: 13))
        .padding(.leading, VCTokens.spacing6).padding(.trailing, 18)
        .frame(height: 64)
        .background(DesignValues.color("bg.sunken"), in: .rect(cornerRadius: VCTokens.radiusSheet))
        .overlay(RoundedRectangle(cornerRadius: VCTokens.radiusSheet).strokeBorder(DesignValues.color("line.strong"), style: Self.dashedStroke))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Import a video or folder. You can also drop one anywhere in this window.")
    }

    private var startRecents: some View {
        VStack(alignment: .leading, spacing: 8) {
            recentHeader
            if shown.isEmpty && shell.homeQuery.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "folder")
                        .foregroundStyle(DesignValues.color("text.secondary"))
                        .frame(width: 40, height: 39)
                        .background(DesignValues.color("bg.surface"), in: .rect(cornerRadius: 6))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(Self.noRecentProjects).font(.system(size: 12, weight: .semibold))
                        Text(Self.recentProjectsDetail).font(.system(size: 11))
                            .foregroundStyle(DesignValues.color("text.secondary"))
                    }
                    Spacer(minLength: 0)
                    Button(HomeFileAction.openProject.title) { choose(.openProject) }.buttonStyle(.bordered).disabled(importing)
                }
                .padding(8)
                .frame(minHeight: 61)
                .background(DesignValues.color("bg.window"), in: .rect(cornerRadius: VCTokens.radiusSheet))
                .overlay(RoundedRectangle(cornerRadius: VCTokens.radiusSheet).strokeBorder(DesignValues.color("line.edge")))
            } else {
                recentGrid
            }
        }
        .accessibilityElement(children: .contain)
    }

    static func showsHarnessSignIn(readiness: ConnectorStatus?, result: String?) -> Bool { readiness == .cliSignedOut || result != nil }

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
            .accessibilityElement(children: .contain).accessibilityLabel("AI sign-in")
        }
        if let update = app.update {
            HomeCallout(text: "VoxClip \(update.version) is available.", action: "Download") { NSWorkspace.shared.open(update.htmlURL) }
                .padding(.top, VCTokens.spacing5)
        }
        if let callout = aiCallout {
            HomeCallout(text: callout.text, action: callout.action, perform: callout.perform).padding(.top, VCTokens.spacing5)
        }
    }

    /// The four readiness variants of design §7; hidden when the connector is ready.
    private var aiCallout: (text: String, action: String, perform: () -> Void)? {
        guard let provider = app.providers.first(where: { $0.id == app.string("llm.connector") }) else {
            return ("Find Clips with AI isn't set up yet. You can still make clips by hand.", "Set Up AI…", { openVoxClipSettings(pane: "ai") })
        }
        switch readiness {
        case .cliSignedOut: return nil // The harness row below owns the instructions, action and result.
        case .needsKey:
            return ("Add your \(provider.label) key to use Find Clips with AI. You can still make clips by hand.", "Set Up AI…", { openVoxClipSettings(pane: "ai") })
        case .notRunning:
            return ("\(provider.label) isn't running, so Find Clips with AI can't run.", "Set Up AI…", { openVoxClipSettings(pane: "ai") })
        default:
            return nil
        }
    }

    private var recentHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Recent projects").font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Spacer()
            if shell.showsStartScreen {
                let count = existingRecents.count
                Text(count == 0 ? "On this Mac" : "\(count) \(count == 1 ? "project" : "projects") on this Mac")
                    .font(.system(size: 11)).foregroundStyle(DesignValues.color("text.secondary"))
            }
            if !shell.showsStartScreen || !app.recent.isEmpty {
                Menu {
                    Picker("Sort projects", selection: $sortByName) {
                        Text("Last Opened").tag(false)
                        Text("Name").tag(true)
                    }.pickerStyle(.inline).labelsHidden()
                } label: { Text(sortByName ? "Name" : "Last Opened") }
                    .menuStyle(.borderlessButton).fixedSize().font(.system(size: 12))
                    .tint(DesignValues.color("text.secondary"))
                    .accessibilityLabel("Sort recent projects")
            }
        }
    }

    private var existingRecents: [URL] {
        app.recent.filter { app.recentProjects.items[$0] != nil || FileManager.default.fileExists(atPath: $0.path) }
    }

    private var shown: [URL] {
        let recents = app.recentProjects
        let urls = existingRecents
        let named = urls.map { (url: $0, title: recents.items[$0]?.title ?? $0.deletingPathExtension().lastPathComponent) }
        return Self.matchingProjects(named, query: shell.homeQuery, sortByName: sortByName, limited: shell.showsStartScreen)
    }

    static func matchingProjects(_ projects: [(url: URL, title: String)], query: String, sortByName: Bool, limited: Bool) -> [URL] {
        let matches = query.isEmpty ? projects : projects.filter { $0.title.localizedCaseInsensitiveContains(query) }
        let ordered = sortByName ? matches.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending } : matches
        return limited ? ordered.prefix(4).map(\.url) : ordered.map(\.url)
    }

    @ViewBuilder private var recentGrid: some View {
        let urls = shown, recents = app.recentProjects
        if urls.isEmpty && !shell.homeQuery.isEmpty {
            Text("No projects match “\(shell.homeQuery)”.").foregroundStyle(DesignValues.color("text.secondary")).padding(.top, VCTokens.spacing3)
        } else {
            let compact = shell.showsStartScreen
            LazyVGrid(columns: [GridItem(.adaptive(minimum: compact ? 190 : 200, maximum: 280), spacing: compact ? 8 : VCTokens.spacing5)], alignment: .leading, spacing: compact ? 8 : 18) {
                ForEach(urls, id: \.self) { url in
                    RecentCard(url: url, item: recents.items[url], sources: recents.sources(url), status: recents.status(url),
                               isOpen: shell.document?.fileURL?.standardizedFileURL == url.standardizedFileURL, compact: compact, shell: shell)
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

/// A recent project's card (design §7 and §5.4): its stand-in with the status and
/// duration chips, the title and a meta line. The open project reads "Open now"; a
/// missing or unreadable video offers Locate…, and a transcription offers Cancel.
@MainActor private struct RecentCard: View {
    let url: URL
    let item: RecentProject?
    let sources: StandInSources
    let status: MediaStatus
    let isOpen: Bool
    let compact: Bool
    let shell: WorkspaceShell
    private var title: String { item?.title ?? url.deletingPathExtension().lastPathComponent }
    private var transcription: EditorModel? {
        guard isOpen, let editor: EditorModel = shell.editor else { return nil }
        return editor.transcriptionStatus != nil ? editor : nil
    }
    private var shownStatus: MediaStatus { transcription?.transcriptionStatus ?? status }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { Task { await shell.openProject(at: url) } } label: {
                let layout = compact ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(alignment: .leading, spacing: VCTokens.spacing3))
                layout {
                    MediaThumbnail(status: shownStatus, sources: sources, unread: item == nil, duration: compact ? nil : item?.duration)
                        .aspectRatio(16 / 9, contentMode: .fit).frame(width: compact ? 76 : nil)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                            .foregroundStyle(DesignValues.color("text.primary"))
                        if compact, let item {
                            Text("\(RecentProjects.relativeDay(item.modified)) · \(durationLabel(item.duration)) source")
                                .font(.system(size: 11)).foregroundStyle(DesignValues.color("text.secondary"))
                                .lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: compact ? .infinity : nil, minHeight: compact ? 44 : nil, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            meta.font(.system(size: 11)).padding(.top, VCTokens.spacing1)
        }
        .padding(compact ? 8 : 0)
        .background(compact ? DesignValues.color("bg.window") : .clear, in: .rect(cornerRadius: VCTokens.radiusSheet))
        .overlay(RoundedRectangle(cornerRadius: VCTokens.radiusSheet).strokeBorder(compact ? DesignValues.color("line.edge") : .clear))
        .contextMenu {
            Button("Open") { Task { await shell.openProject(at: url) } }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("Remove from List") { removeFromList() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(shownStatus.spokenState.map { "\(title), \($0)" } ?? title)
        .accessibilityHint(item.map { "\(durationLabel($0.duration)), \($0.keptClips) clips, opened \(RecentProjects.relativeDay($0.modified))" } ?? "")
        .accessibilityActions {
            if shownStatus == .missing || shownStatus == .unreadable { Button("Locate the video for \(title)", action: locate) }
            if transcription != nil { Button("Cancel transcription", action: cancelTranscription) }
        }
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
                    .buttonStyle(.link).underline().foregroundStyle(DesignValues.color("text.primary"))
            }
        case .loading: Text("Loading…").foregroundStyle(DesignValues.color("text.secondary"))
        default:
            if !compact, let item {
                let clips = item.keptClips == 0 ? "No clips yet" : item.keptClips == 1 ? "1 clip" : "\(item.keptClips) clips"
                Text("\(clips) · \(isOpen ? "Open now" : RecentProjects.relativeDay(item.modified))")
                    .foregroundStyle(DesignValues.color("text.secondary")).monospacedDigit()
            }
        }
    }

    private func warning(_ text: String) -> some View {
        HStack(spacing: 6) {
            Label(text, systemImage: "exclamationmark.triangle").labelStyle(.titleAndIcon)
            Button("Locate…", action: locate)
                .buttonStyle(.link).underline()
                .accessibilityLabel("Locate the video for \(title)")
        }
        .foregroundStyle(DesignValues.color("status.warning"))
    }

    private func removeFromList() {
        let app = shell.app
        app.recent.removeAll { $0 == url }
        NSDocumentController.shared.clearRecentDocuments(nil)
        for remaining in app.recent.reversed() { NSDocumentController.shared.noteNewRecentDocumentURL(remaining) }
    }
}
