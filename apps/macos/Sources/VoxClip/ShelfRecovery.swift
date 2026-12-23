import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VoxClipCore

@MainActor final class ShelfScroll {
    weak var table: NSTableView?
    var offset: CGPoint? { table?.enclosingScrollView?.contentView.bounds.origin }
    func restore(_ point: CGPoint?) {
        guard let point, let scroll = table?.enclosingScrollView else { return }
        scroll.layoutSubtreeIfNeeded()
        scroll.contentView.scroll(to: point)
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}

struct ShelfScrollReader: NSViewRepresentable {
    let scroll: ShelfScroll
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        Task { @MainActor [weak view] in
            func find(_ root: NSView) -> NSTableView? {
                if let table = root as? NSTableView { return table }
                for child in root.subviews { if let table = find(child) { return table } }
                return nil
            }
            var parent = view?.superview
            while let next = parent {
                if let table = find(next) { scroll.table = table; break }
                parent = next.superview
            }
        }
    }
}

struct ShelfBookmark {
    let focus: SidebarItem?
    let offset: CGPoint?
}

struct ShelfOccurrence: Identifiable {
    var row: ShelfRowModel
    let source: String
    var id: String
    var memberships: String?
    var candidate: ShelfCandidate {
        ShelfCandidate(id: row.reference.hasProjectID ? row.reference.id : nil, path: row.reference.path, title: row.title)
    }
}

struct ShelfUndo {
    let id = UUID()
    let message: String
    let before: ShelfRecovery.Stores
    let after: ShelfRecovery.Stores
    let imports: [ProjectGroups.Imported]
    let opened: RecentOpenHistory
    let focus: SidebarItem?
}

extension WorkspaceShell {
    func invokeRecentShortcut(_ url: URL) {
        invokeShelf(shelfRow(url: url), id: recentIdentifier(url), revealing: true)
    }

    func recentIdentifier(_ url: URL) -> String {
        let ref = groupReference(for: url)
        let key = ref.hasProjectID ? ref.id : url.standardizedFileURL.path
        let base = "explorer.row.recent." + key
        guard ref.hasProjectID, let first = app.recent.first(where: { groupReference(for: $0).id == key }),
              first.standardizedFileURL != url.standardizedFileURL else { return base }
        return base + ".file." + ShelfSearch.encode(url.standardizedFileURL.path)
    }

    var shelfOccurrences: [ShelfOccurrence] {
        var rows = app.recent.map { ShelfOccurrence(row: shelfRow(url: $0), source: "recent", id: recentIdentifier($0)) }
        for group in app.projectGroups.entries {
            let source = "group." + group.id
            for ref in group.projects {
                rows.append(.init(row: shelfRow(ref), source: source, id: "explorer.row.\(source).\(ref.id)"))
            }
        }
        for section in shelfAutomaticSections(now: .now) {
            for ref in section.projects {
                let source = app.projectImports.contains { $0.reference == ref } ? "imports" : "recent"
                rows.append(.init(row: shelfRow(ref), source: source, id: "explorer.row.history.\(section.id).\(ref.id)"))
            }
        }
        return rows
    }

    var filteredShelf: [ShelfOccurrence] {
        let rows = shelfOccurrences
        let groups = app.projectGroups.entries.map { ShelfMembership(id: $0.id, name: $0.name, ids: $0.projects.map(\.id)) }
        return ShelfSearch.match(shelfFilter.query, rows.map(\.candidate), groups).map { hit in
            var result = rows[hit.index]
            result.id = result.candidate.filterID
            result.memberships = hit.secondary
            return result
        }
    }

    func invokeShelf(_ item: SidebarItem) -> Bool {
        switch item {
        case .recent(let url): invokeShelf(shelfRow(url: url), id: recentIdentifier(url))
        case .shelf(let key):
            let rows = projectsView == .activity ? activityLanes.flatMap(\.rows) : (shelfFilter.query.isEmpty ? shelfOccurrences : filteredShelf)
            if let row = rows.first(where: { $0.id == key }) { invokeShelf(row.row, id: key) }
        default: return false
        }
        return true
    }

    /// A click on a listed project. `revealing` shows the Projects panel for a repair when the click came from a menu.
    func invokeShelf(_ row: ShelfRowModel, id: String, revealing: Bool = false) {
        cancelOpening(except: row.url)
        if id.hasPrefix("explorer.row.activity."), row.line.kind == .review {
            if let url = row.url, !row.isOpen { openListed(url) { await self.jumpToWaitingReview(row) } } else { Task { await jumpToWaitingReview(row) } }
            return
        }
        if row.isOpen {
            choose(.fullTake)
            if row.file == .videoMissing || row.file == .videoUnreadable, let url = row.url { Task { await locateMedia(for: url) } }
            return
        }
        if row.file == .projectMissing || row.file == .projectUnreadable || row.file == .unsaved {
            showRepair(id, for: row.url, revealing: revealing)
            return
        }
        guard let url = row.url else { return }
        openListed(url) { [self] in
            // The click reads the project file itself, so it works while the row is still loading.
            let found = await app.recentProjects.readProject(url)
            guard !Task.isCancelled else { return }
            let expected = row.expectedProjectID ?? row.item?.importedProject?.reference.id
            switch ShelfRecovery.opening(found.read, foundID: found.id, expectedID: expected, member: row.expectedProjectID != nil) {
            case "open": await openRecent(url)
            case "recheck": app.recentProjects.recheckFailed()
            default:
                if found.id == nil { app.recentProjects.fail(url, read: found.read) }
                showRepair(id, for: url, revealing: revealing)
            }
        }
    }

    /// Runs the open a click asked for. A second click on a file that is still opening does nothing.
    private func openListed(_ url: URL, _ open: @escaping @MainActor () async -> Void) {
        if let opening = openingListed, opening.url == url, !opening.click.isCancelled { return }
        openingListed = (url, Task {
            await open()
            if !Task.isCancelled { openingListed = nil }
        })
    }

    /// The last click wins: a click on another row, or another way of opening a file, cancels a listed file that is still opening.
    func cancelOpening(except url: URL? = nil) {
        if let opening = openingListed, opening.url != url?.standardizedFileURL { opening.click.cancel() }
    }

    private func showRepair(_ id: String, for url: URL?, revealing: Bool) {
        var id = id
        if revealing, let url {
            if !sidebarShown { toggleSidebar() }
            if projectsView == .activity { app.set("ui.explorer.activity.needsYou", .bool(true)) }
            else if !explorerExpanded(.recent) { setExplorerExpanded(.recent, true) }
            shelfFocus = .recent(url)
        }
        // An Activity row's identifier names its lane, which a failed read changes to Needs you.
        if let url, projectsView == .activity, !id.hasPrefix("home."), let row = activityLanes.flatMap(\.rows).first(where: { $0.row.reference.path == url.path }) {
            id = row.id
            if revealing { shelfFocus = .shelf(id) }
        }
        repairError = nil
        repairID = id
    }

    var recoveryStores: ShelfRecovery.Stores {
        var result = ["recent": app.recent.map { groupReference(for: $0) }, "imports": app.projectImports.map(\.reference)]
        for group in app.projectGroups.entries { result["group." + group.id] = group.projects }
        return result
    }

    func recover(_ row: ShelfRowModel, source: String, candidate: URL? = nil, remove: Bool = false) async {
        guard !recoverySaving else { return }
        let target = row.reference
        let owner = repairID
        let decoded: String?
        if let candidate {
            guard target.hasProjectID else { repairError = "The original project ID is unknown."; return }
            decoded = await Task.detached(priority: .userInitiated) { try? JSONProjectStore.decode(Data(contentsOf: candidate)).id }.value
        } else { decoded = nil }
        let before = recoveryStores
        guard owner == repairID, before[source]?.contains(target) == true, !recoverySaving else { return }
        var after = before
        let message: String
        if remove {
            let name = app.projectGroups.entries.first { "group." + $0.id == source }?.name ?? ""
            guard let edit = ShelfRecovery.remove(&after, source: source, target: target, title: row.title, group: name) else { return }
            message = edit.notice
        } else {
            guard let candidate else { return }
            if let error = ShelfRecovery.locate(&after, source: source, target: target, path: candidate.standardizedFileURL.path, decodedID: decoded) {
                repairError = error
                return
            }
            message = "Located “\(row.title)”."
        }
        let undo = ShelfUndo(message: message, before: before, after: after, imports: app.projectImports, opened: openHistory, focus: shelfFocus)
        // A Recent file keeps its "last opened" date through Locate, and Undo brings a removed one back.
        var opened = undo.opened
        opened.follow(from: recentPaths(before), to: recentPaths(after))
        guard await persistShelf(after, imports: undo.imports, opened: opened) else { return }
        clearGroupNotice()
        repairID = nil
        repairError = nil
        recoveryUndo = undo
        recoveryTimer?.cancel()
        recoveryTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if self?.recoveryUndo?.id == undo.id { self?.recoveryUndo = nil }
        }
    }

    func undoRecovery() async {
        guard let edit = recoveryUndo, !recoverySaving else { return }
        var stores = recoveryStores
        guard ShelfRecovery.undo(&stores, before: edit.before, after: edit.after) else { recoveryUndo = nil; return }
        var opened = openHistory
        opened.restore(edit.opened, paths: Set(recentPaths(edit.before)).symmetricDifference(recentPaths(edit.after)))
        guard await persistShelf(stores, imports: app.projectImports + edit.imports, opened: opened) else { return }
        recoveryUndo = nil
        if shelfFocus == nil || shelfFocus == edit.focus { shelfFocus = edit.focus }
    }

    private var openHistory: RecentOpenHistory { RecentOpenHistory(app.settings.values[RecentOpenHistory.settingsKey]) }
    private func recentPaths(_ stores: ShelfRecovery.Stores) -> [String] { (stores["recent"] ?? []).compactMap(\.path) }

    private func persistShelf(_ stores: ShelfRecovery.Stores, imports: [ProjectGroups.Imported], opened: RecentOpenHistory) async -> Bool {
        recoverySaving = true
        defer { recoverySaving = false }
        var groups = app.projectGroups
        groups.replaceMembers(stores)
        let records = (stores["imports"] ?? []).compactMap { ref -> ProjectGroups.Imported? in
            guard let old = imports.first(where: { $0.reference.id == ref.id }) else { return nil }
            return .init(reference: ref, created: old.created, folder: old.folder)
        }
        let urls = recentPaths(stores).map { URL(fileURLWithPath: $0, isDirectory: false) }
        var changes = [ProjectGroups.key: groups.value, ProjectGroups.importsKey: ProjectGroups.encodeImports(records)]
        if opened != openHistory { changes[RecentOpenHistory.settingsKey] = opened.encoded() }
        do {
            try await app.saveShelf(changes, recent: urls)
            return true
        } catch { repairError = "Settings could not be saved."; return false }
    }
}

@MainActor struct ShelfRepair: View {
    let shell: WorkspaceShell
    let row: ShelfRowModel
    let source: String
    let identifier: String
    @FocusState private var action: String?

    var body: some View {
        let url = row.reference.path.map { URL(fileURLWithPath: $0, isDirectory: false).standardizedFileURL }
        let parent = url.flatMap { shell.app.recentProjects.parents[$0] }
        let group = shell.app.projectGroups.entries.first { "group." + $0.id == source }
        let key = identifier + ".recovery"
        VStack(alignment: .leading, spacing: 6) {
            if let url {
                Button("Locate…") {
                    guard let selected = chooseFileURL(projectsOnly: true) else { return }
                    Task { await shell.recover(row, source: source, candidate: selected); action = "locate" }
                }.disabled(!row.reference.hasProjectID).focused($action, equals: "locate").accessibilityIdentifier(key + ".locate")
                if !row.reference.hasProjectID { Text("The original project ID is unknown.") }
                Button("Show in Finder") {
                    Task {
                        if let directory = await Task.detached(operation: { RecentProjects.parent(url) }).value {
                            NSWorkspace.shared.open(URL(fileURLWithPath: directory, isDirectory: true))
                        } else { shell.repairError = "No parent folder is reachable." }
                    }
                }.disabled(parent == nil).focused($action, equals: "reveal").accessibilityIdentifier(key + ".reveal")
                if parent == nil { Text("No parent folder is reachable.") }
            } else { Text("This project hasn't been saved.") }
            Button(group.map { "Remove from " + $0.name } ?? "Remove from list") {
                Task { await shell.recover(row, source: source, remove: true) }
            }.focused($action, equals: "remove")
                .accessibilityIdentifier(key + (group.map { ".removeGroup." + $0.id } ?? ".removeList"))
                .help(source == "recent" ? "Remove from Recent" : group.map { "Remove from " + $0.name } ?? "Remove from Import history")
            if let error = shell.repairError { Text(error).accessibilityIdentifier(key + ".error") }
        }
        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        .font(.system(size: VCTokens.sizeShelfRowText)).padding(.vertical, 6)
        .disabled(shell.recoverySaving).accessibilityElement(children: .contain)
        .accessibilityLabel("Recovery for " + row.title).accessibilityIdentifier(key)
        .onAppear { action = url != nil && row.reference.hasProjectID ? "locate" : parent != nil ? "reveal" : "remove" }
        .onKeyPress(.escape) { shell.repairID = nil; return .handled }
    }
}
