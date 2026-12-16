import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import VoxClipCore

struct ProjectGroupDrag: Codable, Transferable, Equatable {
    let project: ProjectGroupReference
    var groupID: String? = nil
    /// The row's title, for the inline note when a drop changes nothing.
    var title: String? = nil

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
        if !project.hasProjectID {
            Button("Add to Group") {}.disabled(true)
            Text("Open the project to verify it.")
        } else if groups.isEmpty {
            Button("Add to Group") {}.disabled(true)
            Text(Self.noGroupsHint)
        }
        ForEach(project.hasProjectID ? groups : []) { group in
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
    @FocusState private var createFocus: GroupEditFocus?
    @FocusState private var addFocused: Bool

    var body: some View {
        let groups = shell.app.projectGroups
        Group {
            Section {
                if shell.explorerExpanded(.groups) {
                    if let notice = shell.groupNotice { GroupNoticeRow(shell: shell, notice: notice).modifier(ShelfRowInsets(level: 0)) }
                    if let feedback = shell.groupFeedback { ShelfNote(text: feedback).modifier(ShelfRowInsets(level: 0)) }
                    if shell.creatingGroup { nameField(groups) }
                    ForEach(projection.groups) { section in
                        GroupHeaderRow(shell: shell, section: section).modifier(ShelfRowInsets(level: 0))
                        if section.expanded { members(section, manual: true) }
                    }
                    // Only while a member of a manual group is dragged (design.md §3.4).
                    if let drag = shell.projectDrag, let source = drag.groupID, groups.entries.contains(where: { $0.id == source }) { removeTarget(drag, source: source) }
                }
            } header: {
                ExplorerHeader(shell: shell, section: .groups, count: projection.groups.count, add: { newName = ""; shell.beginCreatingGroup(); createFocus = .name }, addFocus: $addFocused)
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

    /// The one row Groups + inserts: Return creates, Escape reverts and returns focus to +, and so does a click elsewhere.
    /// Create stays disabled with its reason until the name is nonempty and unique.
    private func nameField(_ groups: ProjectGroups) -> some View {
        let valid: Bool = groups.validName(newName) != nil
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                TextField("Group name", text: $newName)
                    .focused($createFocus, equals: .name)
                    .modifier(GroupInput(focused: createFocus == .name))
                    .onSubmit(create)
                    .onExitCommand { revertCreate(focusAdd: true) }
                    .accessibilityLabel("New group name")
                    .accessibilityIdentifier("voxclip.explorer.groupName")
                    .columnLayoutEvidence("explorer.groupName", text: "Group name")
                Button { create() } label: { Label("Create group", systemImage: "plus") }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                    .foregroundStyle(DesignValues.color(valid ? "tint.text" : "text.secondary"))
                    .frame(width: 24, height: 24)
                    .focused($createFocus, equals: .action)
                    .disabled(!valid)
                    .help(valid ? "Create group" : GroupNameReason.text)
            }
            if !valid { GroupNameReason() }
        }
        .frame(minHeight: ExplorerMetrics.rowHeight)
        .onAppear { newName = ""; createFocus = .name }
        .onChange(of: createFocus) { _, focus in
            if focus == nil, shell.creatingGroup { revertCreate(focusAdd: false) }
        }
        .selectionDisabled()
        .modifier(ShelfRowInsets(level: 0))
    }

    private func create() {
        if shell.commitNewGroup(newName) { newName = "" }
    }

    private func revertCreate(focusAdd: Bool) {
        newName = ""
        shell.cancelCreatingGroup()
        if focusAdd { addFocused = true }
    }

    /// Shown only while a member of a manual group is dragged; a drop removes it from that group only.
    private func removeTarget(_ drag: ProjectGroupDrag, source: String) -> some View {
        let groups: ProjectGroups = shell.app.projectGroups
        let name: String = groups.entries.first { $0.id == source }?.name ?? "group"
        let idle: String = "Drop here to remove from \(name)"
        return Group {
            if shell.dropTarget == .remove {
                GroupDropLabel(outcome: groups.dropOutcome(drag.project, title: drag.title ?? "", source: source, target: nil))
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "minus.circle").font(.system(size: VCTokens.sizeShelfRowText)).accessibilityHidden(true)
                    Text(idle).font(.system(size: VCTokens.sizeShelfLabelText)).lineLimit(2)
                }
                    .foregroundStyle(DesignValues.color("text.secondary"))
                    .padding(.horizontal, VCTokens.sizeShelfSelectionInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: ExplorerMetrics.libraryRowHeight)
                    .contentShape(Rectangle())
                    .overlay(RoundedRectangle(cornerRadius: VCTokens.radiusControl)
                        .strokeBorder(DesignValues.color("line.strong"), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    .columnLayoutEvidence("explorer.removeTarget", text: idle)
                    .padding(.horizontal, -VCTokens.sizeShelfSelectionInset)
            }
        }
        .dropDestination(for: ProjectGroupDrag.self) { items, _ in
            shell.drop(items, title: items.first?.title ?? "", on: nil)
            shell.endProjectDrag()
            return true
        } isTargeted: { targeted in shell.setDropTarget(.remove, targeted: targeted) }
        .accessibilityIdentifier("voxclip.explorer.removeTarget")
        .selectionDisabled()
        .modifier(ShelfRowInsets(level: 0))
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
            let key = "explorer.row.\(scope).\(reference.id)"
            ProjectShelfRow(row: row, shell: shell, emphasized: shell.shelfFocus == .shelf(key), scope: scope, groupID: groupID, remove: remove)
                .tag(SidebarItem.shelf(key))
                .contextMenu { ProjectGroupMembershipMenu(shell: shell, project: reference) }
                .modifier(ShelfRowInsets(level: 1))
        }
    }

    private func removeAction(_ title: String, _ id: String, from section: ShelfSection) -> (label: String, action: () -> Void) {
        let label: String = "Remove \(title) from \(section.name)"
        let groupID: String = section.id
        return (label, {
            guard let ref = section.rows.first(where: { $0.id == id }) else { return }
            Task { await shell.recover(shell.shelfRow(ref), source: "group." + groupID, remove: true) }
        })
    }
}

/// "Enter a unique group name.", under a create or rename field whose name can't be used.
private enum GroupEditFocus: Hashable { case name, action }

private struct GroupInput: ViewModifier {
    let focused: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: VCTokens.radiusControl)
        content.textFieldStyle(.plain).font(.system(size: VCTokens.sizeShelfRowText))
            .padding(.horizontal, 8).frame(height: ExplorerMetrics.rowHeight)
            .background(shape.fill(DesignValues.color("bg.input")))
            .overlay(shape.strokeBorder(DesignValues.color(focused ? "focus.ring" : "line.strong"), lineWidth: focused ? 2 : 1))
    }
}

private struct GroupNameReason: View {
    static let text = "Enter a unique group name."
    var body: some View {
        Text(Self.text).font(.system(size: VCTokens.sizeShelfLabelText)).foregroundStyle(DesignValues.color("text.secondary"))
            .columnLayoutEvidence("explorer.groupNameReason", text: Self.text)
    }
}

/// A manual group's header: the chevron toggles, a double-click on the name or F2 renames in place, and the context menu
/// holds Rename, Move Up, Move Down and Delete Group. While a drag is over it, it says what a drop does.
@MainActor private struct GroupHeaderRow: View {
    let shell: WorkspaceShell
    let section: ShelfSection
    @State private var name = ""
    @FocusState private var focused: GroupEditFocus?
    /// NSF2FunctionKey.
    private static let f2 = KeyEquivalent(Character(Unicode.Scalar(UInt32(0xF705))!))

    var body: some View {
        Group {
            if shell.renamingGroup == section.id {
                renameField
            } else {
                dropHeader
            }
        }
        .selectionDisabled()
    }

    private var dropHeader: some View {
        Group {
            if shell.dropTarget == .group(section.id), let drag = shell.projectDrag {
                GroupDropLabel(outcome: shell.app.projectGroups.dropOutcome(drag.project, title: drag.title ?? "", source: drag.groupID, target: section.id))
            } else {
                header
            }
        }
        .dropDestination(for: ProjectGroupDrag.self) { items, _ in
            guard shell.renamingGroup != section.id else { return false }
            shell.drop(items, title: items.first?.title ?? "", on: section.id)
            shell.endProjectDrag()
            return true
        } isTargeted: { targeted in shell.setDropTarget(.group(section.id), targeted: targeted) }
        .contextMenu { GroupHeaderMenu(shell: shell, groupID: section.id) }
    }

    private var header: some View {
        let identifier: String = "voxclip.explorer.group.\(section.id)"
        let toggle: () -> Void = { shell.setShelfGroupExpanded(section.id, !section.expanded) }
        let rename: () -> Void = { shell.beginRenamingGroup(section.id) }
        return HStack(spacing: 6) {
            Button(action: toggle) {
                HStack(spacing: 6) {
                    ShelfChevron(expanded: section.expanded).foregroundStyle(DesignValues.color("text.secondary"))
                    Image(systemName: "folder").font(.system(size: VCTokens.sizeShelfLabelText)).foregroundStyle(DesignValues.color("text.secondary"))
                        .frame(width: 16)
                }
                .frame(height: ExplorerMetrics.rowHeight).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onKeyPress(Self.f2) {
                rename()
                return .handled
            }
            Text(section.name).font(.system(size: VCTokens.sizeShelfRowText)).foregroundStyle(DesignValues.color("text.primary"))
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, minHeight: ExplorerMetrics.rowHeight, alignment: .leading).contentShape(Rectangle())
                .onTapGesture(count: 2, perform: rename)
                .onTapGesture(perform: toggle)
            Text("\(section.count)").font(.system(size: VCTokens.sizeShelfLabelText)).monospacedDigit().foregroundStyle(DesignValues.color("text.secondary"))
        }
        .frame(height: ExplorerMetrics.rowHeight)
        .modifier(ShelfHover())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(section.name)
        .accessibilityValue("\(section.expanded ? "Expanded" : "Collapsed"), \(section.count) \(section.count == 1 ? "item" : "items")")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle() }
        .accessibilityAction(named: "Rename", rename)
        .accessibilityIdentifier(identifier)
        .columnLayoutEvidence(identifier, text: section.name)
    }

    /// Return commits a unique name, Escape or a click elsewhere reverts.
    private var renameField: some View {
        let valid: Bool = shell.app.projectGroups.validName(name, excluding: section.id) != nil
        let typed: Bool = !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                TextField("Group name", text: $name)
                    .focused($focused, equals: .name)
                    .modifier(GroupInput(focused: focused == .name))
                    .onSubmit { _ = shell.commitGroupRename(name) }
                    .onExitCommand { shell.cancelGroupRename() }
                    .accessibilityLabel("Name for \(section.name)")
                    .accessibilityIdentifier("voxclip.explorer.groupRename.\(section.id)")
                    .columnLayoutEvidence("explorer.groupRename.\(section.id)", text: section.name)
                Button { _ = shell.commitGroupRename(name) } label: { Label("Rename group", systemImage: "checkmark") }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).disabled(!valid)
                    .focused($focused, equals: .action)
                    .help(valid ? "Rename group" : GroupNameReason.text)
            }
            if typed, !valid { GroupNameReason() }
        }
        .frame(minHeight: ExplorerMetrics.rowHeight)
        .onAppear {
            name = section.name
            focused = .name
        }
        .onChange(of: focused) { _, now in if now == nil, shell.renamingGroup == section.id { shell.cancelGroupRename() } }
    }
}

/// A group header's context menu, from `ProjectGroups.headerMenu`: disabled moves stay with their reason.
@MainActor struct GroupHeaderMenu: View {
    let shell: WorkspaceShell
    let groupID: String

    var body: some View {
        ForEach(shell.app.projectGroups.headerMenu(for: groupID), id: \.title) { item in
            if item.title == "Delete Group" { Divider() }
            Button(item.title) { shell.runGroupMenu(item.title, group: groupID) }.disabled(!item.enabled)
            if let reason = item.reason { Text(reason) }
        }
    }
}

/// The line under Groups after a delete or move (with Undo) or a drop that changed nothing. It goes away on the next change
/// or after a few seconds.
@MainActor private struct GroupNoticeRow: View {
    let shell: WorkspaceShell
    let notice: GroupNotice

    var body: some View {
        HStack(spacing: 8) {
            Text(notice.text).font(.system(size: VCTokens.sizeShelfLabelText)).foregroundStyle(DesignValues.color("text.secondary"))
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                .columnLayoutEvidence("explorer.groupNotice", text: notice.text)
            Spacer(minLength: 0)
            if notice.canUndo {
                Button("Undo") { shell.undoGroupEdit() }
                    .buttonStyle(.borderless).font(.system(size: VCTokens.sizeShelfLabelText, weight: .semibold))
                    .foregroundStyle(DesignValues.color("tint.text"))
                    .accessibilityIdentifier("voxclip.explorer.groupUndo")
                    .columnLayoutEvidence("explorer.groupUndo", text: "Undo")
            }
        }
        .frame(minHeight: ExplorerMetrics.rowHeight)
        .selectionDisabled()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("voxclip.explorer.groupNotice")
        .onChange(of: notice.id, initial: true) { _, _ in AccessibilityNotification.Announcement(notice.text).post() }
    }
}

/// A drop target while a drag is over it: `tint.text` outline, `tint.selection` fill, a + or − glyph and what the drop does.
@MainActor private struct GroupDropLabel: View {
    let outcome: GroupDropOutcome

    var body: some View {
        let symbol: String = outcome.glyph == "plus" ? "plus.circle.fill" : outcome.glyph == "minus" ? "minus.circle.fill" : "checkmark.circle"
        let prefix = outcome.glyph == "plus" ? "Add to " : outcome.glyph == "minus" ? "Remove from " : "Already in "
        HStack(spacing: 6) {
            Image(systemName: symbol).font(.system(size: VCTokens.sizeShelfRowText)).foregroundStyle(DesignValues.color("tint.text"))
                .accessibilityHidden(true)
            HStack(spacing: 0) {
                Text(prefix).fixedSize()
                Text(String(outcome.label.dropFirst(prefix.count))).lineLimit(1).truncationMode(.tail)
            }
            .font(.system(size: VCTokens.sizeShelfRowText)).foregroundStyle(DesignValues.color("text.primary"))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, VCTokens.sizeShelfSelectionInset)
        .frame(height: outcome.glyph == "minus" ? ExplorerMetrics.libraryRowHeight : ExplorerMetrics.rowHeight)
        .background(RoundedRectangle(cornerRadius: VCTokens.radiusControl).fill(DesignValues.color("tint.selection")))
        .overlay(RoundedRectangle(cornerRadius: VCTokens.radiusControl).strokeBorder(DesignValues.color("tint.text"), lineWidth: 1))
        .accessibilityElement(children: .ignore).accessibilityLabel(outcome.label)
        .columnLayoutEvidence("explorer.dropTarget", text: outcome.label)
        .padding(.horizontal, -VCTokens.sizeShelfSelectionInset)
    }
}

/// The connector's "Add to <name>" suggestion, under the project it acts on (beneath Full Take). Acceptance and its
/// billing guard are unchanged; it stays disabled with its reason when the project is already in that group.
@MainActor struct GroupOfferRow: View {
    let shell: WorkspaceShell
    let offer: ProjectGroupOffer

    var body: some View {
        let groups: ProjectGroups = shell.app.projectGroups
        let present: Bool = shell.currentGroupedProject.map { current in
            groups.entries.contains { $0.name.caseInsensitiveCompare(offer.name) == .orderedSame && $0.projects.contains { ProjectGroups.matches($0, current.reference) } }
        } ?? false
        Button { shell.acceptProjectGroupOffer(offer) } label: { Label("Add to \(offer.name)", systemImage: "plus") }
            .buttonStyle(.bordered).disabled(present).help(present ? "This project is already in the group." : "Suggested group")
            .padding(.leading, VCTokens.sizeShelfNestStep)
            .columnLayoutEvidence("explorer.groupOffer", text: "Add to \(offer.name)")
            .selectionDisabled()
    }
}
