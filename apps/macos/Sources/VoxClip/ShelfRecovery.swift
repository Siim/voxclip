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
    let row: ShelfRowModel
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
    let focus: SidebarItem?
}

extension WorkspaceShell {
    func invokeRecentShortcut(_ url: URL) {
        let row = shelfRow(url: url)
        if row.file == .projectMissing || row.file == .projectUnreadable {
            if !sidebarShown { toggleSidebar() }
            if !explorerExpanded(.recent) { setExplorerExpanded(.recent, true) }
            shelfFocus = .recent(url)
        }
        invokeShelf(row, id: recentIdentifier(url))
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
            let rows = shelfFilter.query.isEmpty ? shelfOccurrences : filteredShelf
            if let row = rows.first(where: { $0.id == key }) { invokeShelf(row.row, id: key) }
        default: return false
        }
        return true
    }

    func invokeShelf(_ row: ShelfRowModel, id: String) {
        if row.isOpen {
            choose(.fullTake)
            if row.file == .videoMissing || row.file == .videoUnreadable, let url = row.url { Task { await locateMedia(for: url) } }
            return
        }
        if row.file == .projectMissing || row.file == .projectUnreadable || row.file == .unsaved {
            repairError = nil
            repairID = id
            return
        }
        guard let url = row.url, row.item != nil else { return }
        Task { await openRecent(url, expectedProjectID: row.expectedProjectID ?? row.item?.importedProject?.reference.id) }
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
        let undo = ShelfUndo(message: message, before: before, after: after, imports: app.projectImports, focus: shelfFocus)
        guard await persistShelf(after, imports: undo.imports) else { return }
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
        for (key, original) in edit.before where original != edit.after[key] {
            guard let expected = edit.after[key], var current = stores[key] else { return }
            for (index, old) in original.enumerated() where !expected.contains(old) {
                if original.count > expected.count {
                    if !current.contains(old) { current.insert(old, at: min(index, current.count)) }
                } else {
                    guard let position = current.firstIndex(of: expected[index]) else { return }
                    current[position] = old
                }
            }
            stores[key] = current
        }
        guard await persistShelf(stores, imports: app.projectImports + edit.imports) else { return }
        recoveryUndo = nil
        if shelfFocus == nil || shelfFocus == edit.focus { shelfFocus = edit.focus }
    }

    private func persistShelf(_ stores: ShelfRecovery.Stores, imports: [ProjectGroups.Imported]) async -> Bool {
        recoverySaving = true
        defer { recoverySaving = false }
        var groups = app.projectGroups
        groups.replaceMembers(stores)
        let records = (stores["imports"] ?? []).compactMap { ref -> ProjectGroups.Imported? in
            guard let old = imports.first(where: { $0.reference.id == ref.id }) else { return nil }
            return .init(reference: ref, created: old.created, folder: old.folder)
        }
        let urls = (stores["recent"] ?? []).compactMap { $0.path.map { URL(fileURLWithPath: $0) } }
        do {
            try await app.saveShelf([ProjectGroups.key: groups.value, ProjectGroups.importsKey: ProjectGroups.encodeImports(records)], recent: urls)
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
        let url = row.reference.path.map { URL(fileURLWithPath: $0).standardizedFileURL }
        let parent = url.flatMap { shell.app.recentProjects.parents[$0] }
        let group = shell.app.projectGroups.entries.first { "group." + $0.id == source }
        let key = identifier + ".recovery"
        VStack(alignment: .leading, spacing: 6) {
            if let url {
                Button("Locate…") {
                    let picker = NSOpenPanel()
                    picker.allowedContentTypes = [.voxclipProject]
                    picker.canChooseDirectories = false
                    picker.allowsMultipleSelection = false
                    guard picker.runModal() == .OK, let selected = picker.url else { return }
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
