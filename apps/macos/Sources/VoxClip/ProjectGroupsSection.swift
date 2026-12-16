import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import VoxClipCore

struct ProjectGroupDrag: Codable, Transferable {
    let project: ProjectGroupReference
    var groupID: String? = nil

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "com.voxconvo.voxclip.group-project", conformingTo: .data))
    }
}

@MainActor struct ProjectGroupMembershipMenu: View {
    static let noGroupsHint = "Create a group with + next to Groups."
    let shell: WorkspaceShell
    let project: ProjectGroupReference

    var body: some View {
        let groups = shell.app.projectGroups.entries
        if groups.isEmpty {
            Button("Add to Group") {}.disabled(true)
            Text(Self.noGroupsHint)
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

/// Groups and Import history in the Library view (design.md §3.4). Manual groups start collapsed and only count their
/// members; an open group lists every member, also those Recent lists. Import history holds This week and each folder · day
/// section, hides empty ones and starts collapsed. The name field shows only after Groups +, and the remove target only
/// while a member of a manual group is dragged.
@MainActor struct ProjectGroupsSection: View {
    let shell: WorkspaceShell
    let projection: ShelfProjection
    @State private var newName = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        let groups = shell.app.projectGroups
        Group {
            if let offer = shell.projectGroupOffer, offer.connectorID == shell.app.string("llm.connector") {
                let present = shell.currentGroupedProject.map { current in
                    groups.entries.contains { $0.name.caseInsensitiveCompare(offer.name) == .orderedSame && $0.projects.contains { ProjectGroups.matches($0, current.reference) } }
                } ?? false
                Button { shell.acceptProjectGroupOffer(offer) } label: { Label("Add to \(offer.name)", systemImage: "plus") }
                    .buttonStyle(.bordered).disabled(present).help(present ? "This project is already in the group." : "Suggested group")
                    .modifier(ShelfRowInsets(level: 0))
            }
            Section {
                if shell.explorerExpanded(.groups) {
                    if shell.creatingGroup { nameField(groups) }
                    ForEach(Array(projection.groups.enumerated()), id: \.element.id) { index, section in
                        ShelfDisclosure(title: section.name, symbol: "folder", count: section.count, expanded: section.expanded,
                                        identifier: "voxclip.explorer.group.\(section.id)") {
                            shell.setShelfGroupExpanded(section.id, !section.expanded)
                        }
                        .dropDestination(for: ProjectGroupDrag.self) { items, _ in
                            shell.editGroups { groups in
                                var changed = false
                                for item in items where groups.add(item.project, to: section.id) { changed = true }
                                return changed
                            }
                        }
                        .modifier(ShelfRowInsets(level: 0))
                        if section.expanded, let group = groups.entries.first(where: { $0.id == section.id }) {
                            GroupControls(shell: shell, group: group, canMoveUp: index > 0, canMoveDown: index + 1 < groups.entries.count)
                                .modifier(ShelfRowInsets(level: 1))
                            members(section, manual: true)
                        }
                    }
                    if projection.groups.contains(where: \.expanded) { removeTarget }
                }
            } header: {
                ExplorerHeader(shell: shell, section: .groups, count: projection.groups.count, add: { shell.beginCreatingGroup() })
                    .modifier(ShelfSectionGap())
            }
            .collapsible(false)
            .accessibilityElement(children: .contain).accessibilityLabel(ExplorerSection.groups.accessibilityLabel(count: projection.groups.count))
            if projection.historyCount > 0 {
                ShelfDisclosure(title: ExplorerSection.history.title, symbol: "archivebox", count: projection.historyCount, expanded: projection.historyExpanded,
                                identifier: "voxclip.explorer.history") {
                    shell.setExplorerExpanded(.history, !projection.historyExpanded)
                }
                .padding(.top, VCTokens.spacingGroupGap)
                .overlay(alignment: .top) { Rectangle().fill(DesignValues.color("line.default")).frame(height: 1).padding(.top, VCTokens.spacingGroupGap / 2) }
                .modifier(ShelfRowInsets(level: 0))
                if projection.historyExpanded {
                    ForEach(projection.history) { section in
                        ShelfDisclosure(title: section.name, symbol: section.id == "week" ? "calendar" : "folder", count: section.count, expanded: section.expanded,
                                        identifier: "voxclip.explorer.history.\(section.id)", compact: true) {
                            shell.setShelfHistoryExpanded(section.id, !section.expanded)
                        }
                        .modifier(ShelfRowInsets(level: 0))
                        if section.expanded { members(section, manual: false) }
                    }
                }
            }
        }
    }

    /// The field Groups + inserts: Return creates, Escape cancels; Create is disabled with its reason until the name is
    /// unique.
    private func nameField(_ groups: ProjectGroups) -> some View {
        HStack {
            TextField("Group name", text: $newName).font(.system(size: VCTokens.sizeShelfRowText)).focused($nameFocused).onSubmit(create)
                .onExitCommand { newName = ""; shell.creatingGroup = false }
                .columnLayoutEvidence("explorer.groupName", text: "Group name")
            Button { create() } label: { Label("Create group", systemImage: "plus") }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .disabled(groups.validName(newName) == nil)
                .help(groups.validName(newName) == nil ? "Enter a unique group name." : "Create group")
        }
        .frame(minHeight: ExplorerMetrics.rowHeight)
        .onAppear { nameFocused = true }
        .modifier(ShelfRowInsets(level: 0))
    }

    private func create() {
        if shell.editGroups({ $0.create(newName) != nil }) {
            newName = ""
            shell.creatingGroup = false
        }
    }

    /// Package 2 shows it only during a member drag; until then it shows only while a manual group is open.
    private var removeTarget: some View {
        Label("Drop here to remove from group", systemImage: "minus.circle")
            .font(.system(size: VCTokens.sizeShelfLabelText)).foregroundStyle(DesignValues.color("text.secondary"))
            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: ExplorerMetrics.outlineHeight, alignment: .leading).contentShape(Rectangle())
            .help("Drag a project here from its group.")
            .dropDestination(for: ProjectGroupDrag.self) { items, _ in
                shell.editGroups { groups in
                    var changed = false
                    for item in items {
                        if let group = item.groupID, groups.remove(item.project.id, from: group) { changed = true }
                    }
                    return changed
                }
            }
            .selectionDisabled()
            .modifier(ShelfRowInsets(level: 1))
    }

    @ViewBuilder private func members(_ section: ShelfSection, manual: Bool) -> some View {
        if section.count == 0 {
            ShelfNote(text: "Drop a project here or use its context menu.").modifier(ShelfRowInsets(level: 1))
        }
        ForEach(section.rows, id: \.id) { reference in
            let row: ShelfRowModel = shell.shelfRow(reference)
            let removable: Bool = manual && (row.file == .projectMissing || row.file == .projectUnreadable)
            let groupID: String? = manual ? section.id : nil
            let remove: (label: String, action: () -> Void)? = removable ? removeAction(row.title, reference.id, from: section) : nil
            let scope: String = (manual ? "group." : "history.") + section.id
            ProjectShelfRow(row: row, shell: shell, emphasized: false, scope: scope, groupID: groupID, remove: remove)
                .contextMenu { ProjectGroupMembershipMenu(shell: shell, project: reference) }
                .modifier(ShelfRowInsets(level: 1))
        }
    }

    private func removeAction(_ title: String, _ id: String, from section: ShelfSection) -> (label: String, action: () -> Void) {
        let label: String = "Remove \(title) from \(section.name)"
        let groupID: String = section.id
        return (label, { shell.editGroups { $0.remove(id, from: groupID) } })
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
