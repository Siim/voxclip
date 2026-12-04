import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

struct ProjectGroupDrag: Codable, Transferable {
    let project: ProjectGroupReference
    var groupID: String? = nil

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "com.voxconvo.voxclip.group-project", conformingTo: .data))
    }
}

@MainActor struct ProjectGroupMembershipMenu: View {
    let shell: WorkspaceShell
    let project: ProjectGroupReference

    var body: some View {
        let groups = shell.app.projectGroups.entries
        if groups.isEmpty {
            Button("Add to Group") {}.disabled(true)
            Text("Create a group in Projects first.")
        }
        ForEach(groups) { group in
            if let member = group.projects.first(where: { ProjectGroups.matches($0, project) }) {
                Button("Remove from \(group.name)") { shell.editGroups { $0.remove(member.id, from: group.id) } }
            } else {
                Button("Add to \(group.name)") { shell.editGroups { $0.add(project, to: group.id) } }
            }
        }
    }
}

@MainActor struct ProjectGroupsSection: View {
    let shell: WorkspaceShell
    @State private var newName = ""
    @State private var collapsed: Set<String> = []
    @State private var calendarRefresh = Date.now

    private var knownLocations: [ProjectGroupReference] {
        [shell.currentGroupedProject?.reference].compactMap { $0 }
            + shell.app.recent.compactMap { shell.app.recentProjects.items[$0]?.importedProject?.reference }
    }

    private var automatic: [ProjectGroup] {
        let current = shell.currentGroupedProject
        let recent = shell.app.recent.compactMap { shell.app.recentProjects.items[$0]?.importedProject }
        let projects = current.map { selected in [selected] + recent.filter { !ProjectGroups.matches(selected.reference, $0.reference) } } ?? recent
        return ProjectGroups.automatic(ProjectGroups.automaticProjects(imports: shell.app.projectImports, recent: projects), now: calendarRefresh)
    }

    var body: some View {
        let groups = shell.app.projectGroups
        Group {
            if let offer = shell.projectGroupOffer, offer.connectorID == shell.app.string("llm.connector") {
                let present = shell.currentGroupedProject.map { current in
                    groups.entries.contains { $0.name.caseInsensitiveCompare(offer.name) == .orderedSame && $0.projects.contains { ProjectGroups.matches($0, current.reference) } }
                } ?? false
                Button { shell.acceptProjectGroupOffer(offer) } label: { Label("Add to \(offer.name)", systemImage: "plus") }
                    .buttonStyle(.bordered).disabled(present).help(present ? "This project is already in the group." : "Suggested group")
            }
            HStack {
                TextField("Group name", text: $newName).onSubmit(create)
                Button { create() } label: { Label("Create group", systemImage: "plus") }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .disabled(groups.validName(newName) == nil)
                    .help(groups.validName(newName) == nil ? "Enter a unique group name." : "Create group")
            }
            ForEach(automatic.prefix(1)) { section in
                disclosure(section)
                if !collapsed.contains(section.id) { rows(section, manual: false) }
            }
            ForEach(Array(groups.entries.enumerated()), id: \.element.id) { index, group in
                disclosure(group)
                    .dropDestination(for: ProjectGroupDrag.self) { items, _ in
                        shell.editGroups { groups in
                            var changed = false
                            for item in items where groups.add(item.project, to: group.id) { changed = true }
                            return changed
                        }
                    }
                if !collapsed.contains(group.id) {
                    GroupControls(shell: shell, group: group, canMoveUp: index > 0, canMoveDown: index + 1 < groups.entries.count)
                    rows(group, manual: true)
                }
            }
            ForEach(automatic.dropFirst()) { section in
                disclosure(section)
                if !collapsed.contains(section.id) { rows(section, manual: false) }
            }
            Label("Drop here to remove from group", systemImage: "minus.circle")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading).contentShape(Rectangle())
                    .opacity(groups.entries.isEmpty ? 0.5 : 1)
                    .help(groups.entries.isEmpty ? "Create a group in Projects first." : "Drag a project here from its group.")
                    .dropDestination(for: ProjectGroupDrag.self) { items, _ in
                        shell.editGroups { groups in
                            var changed = false
                            for item in items {
                                if let group = item.groupID, groups.remove(item.project.id, from: group) { changed = true }
                            }
                            return changed
                        }
                    }
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12))
        .listRowSeparator(.hidden)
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
        .onChange(of: knownLocations, initial: true) { _, known in
            shell.editGroups { $0.repairPaths(from: known, exists: FileManager.default.fileExists(atPath:)) }
        }
    }

    private func create() {
        if shell.editGroups({ $0.create(newName) != nil }) { newName = "" }
    }

    private func disclosure(_ group: ProjectGroup) -> some View {
        let isCollapsed = collapsed.contains(group.id)
        return Button {
            if isCollapsed { collapsed.remove(group.id) } else { collapsed.insert(group.id) }
        } label: {
            Text("▸ \(group.name)").font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(group.name)
        .accessibilityValue(isCollapsed ? "Collapsed" : "Expanded")
    }

    private func rows(_ group: ProjectGroup, manual: Bool) -> some View {
        Group {
            if group.projects.isEmpty {
                Text(manual ? "Drop a project here or use its context menu." : "No projects yet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(group.projects, id: \.id) { project in
                let path = ProjectGroups.resolvePath(project, known: knownLocations, exists: FileManager.default.fileExists(atPath:))
                let resolved = ProjectGroupReference(id: project.id, path: path ?? project.path)
                let drag = ProjectGroupDrag(project: resolved, groupID: manual ? group.id : nil)
                Group {
                    if let current = shell.currentGroupedProject, ProjectGroups.matches(current.reference, project) {
                        Button(shell.projectTitle) { shell.choose(.fullTake) }
                            .buttonStyle(.plain).draggable(drag)
                    } else {
                        switch ProjectGroups.memberFile(project, resolvedPath: path) {
                        case .available(let path):
                            let url = URL(fileURLWithPath: path)
                            let recents = shell.app.recentProjects
                            if manual || recents.items[url] != nil || shell.app.recent.contains(url) {
                                RecentRow(url: url, item: recents.items[url], sources: recents.sources(url, row: true), status: recents.status(url),
                                          shell: shell, emphasized: false, groupDrag: drag)
                            } else {
                                Button(url.deletingPathExtension().lastPathComponent) { Task { await shell.openRecent(url) } }
                                    .buttonStyle(.plain).draggable(drag)
                            }
                        case .missing:
                            HStack {
                                let title = project.path.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? "Project"
                                Text("\(title) · Missing project").foregroundStyle(.secondary).draggable(drag)
                                if manual {
                                    Button("Remove") { shell.editGroups { $0.remove(project.id, from: group.id) } }
                                        .buttonStyle(.borderless)
                                        .accessibilityLabel("Remove \(title) from \(group.name)")
                                }
                            }
                        case .unsaved:
                            Text("Unsaved project · unavailable").foregroundStyle(.secondary).draggable(drag)
                        }
                    }
                }
                .contextMenu { ProjectGroupMembershipMenu(shell: shell, project: project) }
            }
        }
    }
}

@MainActor private struct GroupControls: View {
    let shell: WorkspaceShell
    let group: ProjectGroup
    let canMoveUp: Bool
    let canMoveDown: Bool
    @State private var name = ""

    var body: some View {
        let valid = shell.app.projectGroups.validName(name, excluding: group.id)
        let canRename = valid != nil && valid != group.name
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                TextField("Group name", text: $name).onSubmit(rename)
                action("Rename group", "checkmark", enabled: canRename, reason: "Enter a different, unique group name.", run: rename)
            }
            HStack {
                action("Move group up", "arrow.up", enabled: canMoveUp, reason: "This is the first group.") { shell.editGroups { $0.move(group.id, by: -1) } }
                action("Move group down", "arrow.down", enabled: canMoveDown, reason: "This is the last group.") { shell.editGroups { $0.move(group.id, by: 1) } }
                action("Delete group", "trash", enabled: true, reason: "Delete group only; projects are kept.") { shell.editGroups { $0.delete(group.id) } }
            }
        }
        .onChange(of: group.name, initial: true) { _, value in name = value }
    }

    private func rename() { shell.editGroups { $0.rename(group.id, to: name) } }

    private func action(_ title: String, _ symbol: String, enabled: Bool, reason: String, run: @escaping () -> Void) -> some View {
        Button(action: run) { Label(title, systemImage: symbol) }
            .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(!enabled).help(enabled && symbol != "trash" ? title : reason)
    }
}
