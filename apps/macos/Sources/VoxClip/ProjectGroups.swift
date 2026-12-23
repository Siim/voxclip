import AppKit
import VoxClipCore

/// A group member: the project ID and its last known file (the Core's shelf reference, design.md §3.4).
typealias ProjectGroupReference = ShelfReference

extension ShelfReference {
    var hasProjectID: Bool { !id.isEmpty && id != path }
}

enum GroupProjectFile: Equatable {
    case available(String)
    case unsaved
    case missing
}

struct ProjectGroupOffer: Equatable {
    let projectID: String
    let connectorID: String
    let name: String
}

/// One item of a group header's context menu: disabled items keep their place and say why.
struct GroupMenuItem: Equatable {
    let title: String
    let enabled: Bool
    let reason: String?
}

/// What dropping a project on a group, or on the remove target, does and says (design.md §3.4).
struct GroupDropOutcome: Equatable {
    let label: String
    /// "plus", "minus", or nil when the drop changes nothing.
    let glyph: String?
    let changes: Bool
    /// Said inline under Groups when the drop changes nothing.
    let notice: String?
}

/// What a drag inside the panel is over: a manual group's header, or the remove target.
enum GroupDropTarget: Equatable {
    case group(String)
    case remove
}

/// The short line under Groups after a delete, a move or a drop that changed nothing; Undo restores `undo`.
struct GroupNotice: Equatable {
    let id = UUID()
    let text: String
    var undo: ProjectGroups?
    var after: ProjectGroups
    var canUndo: Bool { undo != nil }
}

struct ProjectGroup: Identifiable, Equatable {
    let id: String
    var name: String
    var projects: [ProjectGroupReference] = []
}

struct ProjectGroups: Equatable {
    static let key = "ui.projectGroups"
    static let importsKey = "ui.projectImports"
    private(set) var entries: [ProjectGroup] = []

    init(_ value: JSONValue?) {
        guard case let .array(groups) = value else { return }
        var reserved = Set(groups.compactMap { group -> String? in
            guard case let .object(fields) = group, case let .string(id) = fields["id"],
                  case .string = fields["name"], case .array = fields["projects"] else { return nil }
            return id
        })
        var seen: Set<String> = []
        entries = groups.compactMap { (group: JSONValue) -> ProjectGroup? in
            guard case let .object(fields) = group, case let .string(id) = fields["id"],
                  case let .string(name) = fields["name"], case let .array(projects) = fields["projects"] else { return nil }
            var key = id
            if !seen.insert(id).inserted {
                var suffix = 2
                repeat { key = "\(id)-\(suffix)"; suffix += 1 } while !reserved.insert(key).inserted
            }
            return ProjectGroup(id: key, name: name, projects: projects.compactMap { project in
                guard case let .object(fields) = project, case let .string(id) = fields["id"] else { return nil }
                if case let .string(path) = fields["path"] { return ProjectGroupReference(id: id, path: path) }
                return ProjectGroupReference(id: id, path: nil)
            })
        }
    }

    var value: JSONValue {
        .array(entries.map { group in
            .object(["id": .string(group.id), "name": .string(group.name), "projects": .array(group.projects.map {
                .object(["id": .string($0.id), "path": $0.path.map(JSONValue.string) ?? .null])
            })])
        })
    }

    func validName(_ input: String, excluding id: String? = nil) -> String? {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !entries.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return nil }
        return name
    }

    /// A group header's context menu (design.md §3.4): Rename, Move Up, Move Down and Delete Group. The move items stay at
    /// the ends, disabled with their reason.
    func headerMenu(for id: String) -> [GroupMenuItem] {
        guard let index = index(id) else { return [] }
        let first: Bool = index == 0, last: Bool = index == entries.count - 1
        return [
            GroupMenuItem(title: "Rename", enabled: true, reason: nil),
            GroupMenuItem(title: "Move Up", enabled: !first, reason: first ? "This is the first group." : nil),
            GroupMenuItem(title: "Move Down", enabled: !last, reason: last ? "This is the last group." : nil),
            GroupMenuItem(title: "Delete Group", enabled: true, reason: nil),
        ]
    }

    /// What dropping `project`, dragged out of group `source` or from anywhere else, on group `target` does; a nil target is
    /// the remove target, which takes it out of its source group only. A drop that changes nothing says so.
    func dropOutcome(_ project: ProjectGroupReference, title: String, source: String?, target: String?) -> GroupDropOutcome {
        guard project.hasProjectID else {
            let reason = "Open the project to verify it."
            return GroupDropOutcome(label: reason, glyph: nil, changes: false, notice: reason)
        }
        guard let target else {
            let group: ProjectGroup? = source.flatMap { id in entries.first { $0.id == id } }
            let member: Bool = group?.projects.contains { Self.matches($0, project) } ?? false
            return GroupDropOutcome(label: "Remove from \(group?.name ?? "group")", glyph: "minus", changes: member, notice: nil)
        }
        guard let group = entries.first(where: { $0.id == target }) else {
            return GroupDropOutcome(label: "", glyph: nil, changes: false, notice: nil)
        }
        if group.projects.contains(where: { Self.matches($0, project) }) {
            return GroupDropOutcome(label: "Already in \(group.name)", glyph: nil, changes: false, notice: "“\(title)” is already in \(group.name).")
        }
        return GroupDropOutcome(label: "Add to \(group.name)", glyph: "plus", changes: true, notice: nil)
    }

    mutating func create(_ input: String) -> String? {
        guard let name = validName(input) else { return nil }
        let id = UUID().uuidString.lowercased()
        entries.append(ProjectGroup(id: id, name: name))
        return id
    }

    mutating func rename(_ id: String, to input: String) -> Bool {
        guard let index = index(id), let name = validName(input, excluding: id), entries[index].name != name else { return false }
        entries[index].name = name
        return true
    }

    mutating func move(_ id: String, by offset: Int) -> Bool {
        guard let index = index(id), entries.indices.contains(index + offset), offset != 0 else { return false }
        let entry = entries.remove(at: index)
        entries.insert(entry, at: index + offset)
        return true
    }

    mutating func delete(_ id: String) -> Bool {
        guard let index = index(id) else { return false }
        entries.remove(at: index)
        return true
    }

    mutating func add(_ project: ProjectGroupReference, to id: String) -> Bool {
        guard project.hasProjectID, let index = index(id), !entries[index].projects.contains(where: { Self.matches($0, project) }) else { return false }
        entries[index].projects.append(project)
        return true
    }

    mutating func acceptSuggestion(_ name: String, project: ProjectGroupReference) -> Bool {
        guard let id = entries.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.id ?? create(name) else { return false }
        return add(project, to: id)
    }

    mutating func remove(_ projectID: String, from id: String) -> Bool {
        guard let index = index(id), let row = entries[index].projects.firstIndex(where: { $0.id == projectID }) else { return false }
        entries[index].projects.remove(at: row)
        return true
    }

    static func matches(_ first: ProjectGroupReference, _ second: ProjectGroupReference) -> Bool {
        if first.hasProjectID && second.hasProjectID { return first.id == second.id }
        return first.path != nil && first.path == second.path
    }

    static func memberFile(_ project: ProjectGroupReference, resolvedPath: String?) -> GroupProjectFile {
        resolvedPath.map(GroupProjectFile.available) ?? (project.path == nil ? .unsaved : .missing)
    }

    /// Gives each member the path `moved` has for it; the others stay as they are.
    mutating func repairMembers(_ moved: (ProjectGroupReference) -> String?) -> Bool {
        var changed = false
        for index in entries.indices {
            for (row, member) in entries[index].projects.enumerated() {
                guard let path = moved(member) else { continue }
                entries[index].projects[row] = ProjectGroupReference(id: member.id, path: path)
                changed = true
            }
        }
        return changed
    }

    private func index(_ id: String) -> Int? { entries.firstIndex { $0.id == id } }

    mutating func replaceMembers(_ stores: ShelfRecovery.Stores) {
        for index in entries.indices {
            if let members = stores["group." + entries[index].id] { entries[index].projects = members }
        }
    }

    struct Imported: Decodable, Equatable, Sendable {
        let reference: ProjectGroupReference
        let created: Date
        let folder: String?

        init(reference: ProjectGroupReference, created: Date, folder: String?) {
            self.reference = reference
            self.created = created
            self.folder = folder
        }

        init(project: Project, url: URL?) {
            let source = project.media.source.absolutePath
            let folder = source.hasPrefix("/") ? URL(fileURLWithPath: source, isDirectory: false).deletingLastPathComponent().path : nil
            self.init(reference: .init(id: project.id, path: url?.standardizedFileURL.path), created: project.createdAt, folder: folder)
        }
    }

    static func nextLocalMidnight(after now: Date, timeZone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone
        return calendar.dateInterval(of: .day, for: now)?.end ?? now.addingTimeInterval(60)
    }

    static func readImports(_ value: JSONValue?) -> [Imported] {
        guard case let .array(records) = value else { return [] }
        return records.compactMap { record in
            guard case let .object(fields) = record, case let .object(reference) = fields["reference"],
                  case let .string(id) = reference["id"], case let .string(path) = reference["path"],
                  case let .number(created) = fields["created"], created.isFinite,
                  case let .string(folder) = fields["folder"] else { return nil }
            return Imported(reference: .init(id: id, path: path), created: Date(timeIntervalSince1970: created), folder: folder)
        }
    }

    static func encodeImports(_ imports: [Imported]) -> JSONValue {
        .array(imports.map { item in
            .object(["reference": .object(["id": .string(item.reference.id), "path": item.reference.path.map(JSONValue.string) ?? .null]),
                     "created": .number(item.created.timeIntervalSince1970), "folder": item.folder.map(JSONValue.string) ?? .null])
        })
    }

    static func automaticProjects(imports: [Imported], recent: [Imported]) -> [Imported] {
        var known = Set(imports.map(\.reference.id))
        return imports + recent.filter { known.insert($0.reference.id).inserted }
    }

    static func automatic(_ projects: [Imported], now: Date = .now, timeZone: TimeZone = .current) -> [ProjectGroup] {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone
        let week = calendar.dateInterval(of: .weekOfYear, for: now)
        let ordered = projects.sorted { $0.created == $1.created ? $0.reference.id < $1.reference.id : $0.created > $1.created }
        var sections = [ProjectGroup(id: "week", name: "This week", projects: ordered.filter { project in
            week.map { $0.start <= project.created && project.created < $0.end } ?? false
        }.map(\.reference))]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "MMM d"
        for project in ordered {
            guard let folder = project.folder, folder != "/" else { continue }
            let key = "\(calendar.startOfDay(for: project.created).timeIntervalSince1970)|\(folder)"
            if let index = sections.firstIndex(where: { $0.id == key }) {
                sections[index].projects.append(project.reference)
            } else {
                let name = URL(fileURLWithPath: folder, isDirectory: true).lastPathComponent
                sections.append(ProjectGroup(id: key, name: "\(name) · \(formatter.string(from: project.created))", projects: [project.reference]))
            }
        }
        return sections
    }
}

extension AppModel {
    var projectGroups: ProjectGroups {
        get { ProjectGroups(settings.values[ProjectGroups.key]) }
        set { set(ProjectGroups.key, newValue.value) }
    }

    var projectImports: [ProjectGroups.Imported] { ProjectGroups.readImports(settings.values[ProjectGroups.importsKey]) }

    func recordProjectImport(_ project: Project, at url: URL, folder: URL) {
        let entry = ProjectGroups.Imported(reference: .init(id: project.id, path: url.standardizedFileURL.path),
                                           created: project.createdAt, folder: folder.standardizedFileURL.path)
        set(ProjectGroups.importsKey, ProjectGroups.encodeImports(projectImports.filter { $0.reference.id != project.id } + [entry]))
    }

    func updateProjectImportPath(id: String, to url: URL) {
        var imports = projectImports
        let path = url.standardizedFileURL.path
        guard let index = imports.firstIndex(where: { $0.reference.id == id }), imports[index].reference.path != path else { return }
        let entry = imports[index]
        imports[index] = .init(reference: .init(id: id, path: path), created: entry.created, folder: entry.folder)
        set(ProjectGroups.importsKey, ProjectGroups.encodeImports(imports))
    }
}

@MainActor extension WorkspaceShell {
    var currentGroupedProject: ProjectGroups.Imported? {
        guard let document, !document.demo else { return nil }
        return .init(project: document.project, url: document.fileURL)
    }

    func groupReference(for url: URL) -> ProjectGroupReference {
        let file = url.standardizedFileURL
        if let id = app.recentProjects.knownProjectID(file) { return .init(id: id, path: file.path) }
        let saved = app.projectGroups.entries.flatMap(\.projects) + app.projectImports.map(\.reference)
        let ids = Set(saved.filter { $0.hasProjectID && $0.path.map { URL(fileURLWithPath: $0, isDirectory: false).standardizedFileURL } == file }.map(\.id))
        return .init(id: ids.count == 1 ? ids.first! : "", path: file.path)
    }

    func cancelCreatingGroup() { creatingGroup = false }

    /// Return in the field Groups + inserts: a nonempty, unique name creates the group and closes the field.
    @discardableResult func commitNewGroup(_ name: String) -> Bool {
        guard editGroups({ $0.create(name) != nil }) else { return false }
        creatingGroup = false
        return true
    }

    /// F2, a double-click on the name or the header's Rename edits the name in place.
    func beginRenamingGroup(_ id: String) {
        creatingGroup = false
        renamingGroup = id
    }

    /// Return in the rename field: a unique name (or the same one) ends the edit; anything else keeps it open.
    @discardableResult func commitGroupRename(_ name: String) -> Bool {
        guard let id = renamingGroup, let valid = app.projectGroups.validName(name, excluding: id) else { return false }
        if app.projectGroups.entries.first(where: { $0.id == id })?.name != valid { editGroups { $0.rename(id, to: valid) } }
        renamingGroup = nil
        return true
    }

    func cancelGroupRename() { renamingGroup = nil }

    /// Runs an item of the group header's context menu (`ProjectGroups.headerMenu`).
    func runGroupMenu(_ title: String, group id: String) {
        switch title {
        case "Rename": beginRenamingGroup(id)
        case "Move Up": moveGroup(id, by: -1)
        case "Move Down": moveGroup(id, by: 1)
        case "Delete Group": deleteGroup(id)
        default: break
        }
    }

    func beginProjectDrag(_ drag: ProjectGroupDrag) {
        endProjectDrag()
        projectDrag = drag
        dropTarget = nil
    }

    func endProjectDrag() {
        if let dragEscapeMonitor { NSEvent.removeMonitor(dragEscapeMonitor) }
        dragEscapeMonitor = nil
        restoreDragSource = nil
        dragWatch?.cancel()
        dragWatch = nil
        projectDrag = nil
        dropTarget = nil
    }

    func setDropTarget(_ target: GroupDropTarget, targeted: Bool) {
        if targeted { dropTarget = target } else if dropTarget == target { dropTarget = nil }
    }

    /// A row's drag payload. SwiftUI builds it when the drag starts and reports no end, so the drag counts as over once the
    /// mouse button is up and any drop has landed.
    func cancelProjectDrag() {
        let restore = restoreDragSource
        endProjectDrag()
        restore?()
    }

    func dragPayload(_ drag: ProjectGroupDrag, restore: @escaping () -> Void = {}) -> ProjectGroupDrag {
        beginProjectDrag(drag)
        let window = NSApp.keyWindow
        let owner = window?.firstResponder
        restoreDragSource = { [weak window, weak owner] in
            guard let window, window.isKeyWindow, window.firstResponder == nil || window.firstResponder === owner || window.firstResponder === window else { return }
            restore()
        }
        dragEscapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            self?.cancelProjectDrag()
            return event
        }
        dragWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled, self?.projectDrag == drag {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, NSEvent.pressedMouseButtons & 1 == 0, self?.dropTarget == nil else { continue }
                self?.cancelProjectDrag()
                return
            }
        }
        return drag
    }

    /// Deletes a group from the header's menu. Every project and Recent stay; an inline Undo line follows.
    func deleteGroup(_ id: String) {
        renamingGroup = nil
        let before: ProjectGroups = app.projectGroups
        guard let name = before.entries.first(where: { $0.id == id })?.name, editGroups({ $0.delete(id) }) else { return }
        showGroupNotice("Deleted “\(name)”.", undo: before)
    }

    /// Moves a group up (-1) or down (1) from the header's menu, with an inline Undo line.
    func moveGroup(_ id: String, by offset: Int) {
        let before: ProjectGroups = app.projectGroups
        guard let name = before.entries.first(where: { $0.id == id })?.name, editGroups({ $0.move(id, by: offset) }) else { return }
        showGroupNotice("Moved “\(name)” \(offset < 0 ? "up" : "down").", undo: before)
    }

    func undoGroupEdit() {
        guard let notice = groupNotice, let before = notice.undo else { return }
        clearGroupNotice()
        guard app.projectGroups == notice.after else { return }
        app.projectGroups = before
    }

    /// Drops projects on a manual group (adds; the source membership stays) or, with a nil target, on the remove target
    /// (removes from the source group only). A drop that changes nothing says so inline.
    @discardableResult func drop(_ items: [ProjectGroupDrag], title: String, on target: String?) -> Bool {
        var notice: String?
        let changed: Bool = editGroups { groups in
            var changed = false
            for item in items {
                let outcome: GroupDropOutcome = groups.dropOutcome(item.project, title: item.title ?? title, source: item.groupID, target: target)
                guard outcome.changes else {
                    notice = notice ?? outcome.notice
                    continue
                }
                if let target {
                    if groups.add(item.project, to: target) { changed = true }
                } else if let source = item.groupID, groups.remove(item.project.id, from: source) {
                    changed = true
                }
            }
            return changed
        }
        if !changed, let notice { showGroupNotice(notice, undo: nil) }
        return changed
    }

    /// The line under Groups goes away on the next change or after a few seconds.
    private func showGroupNotice(_ text: String, undo: ProjectGroups?) {
        if undo == nil, groupNotice?.canUndo == true {
            groupFeedback = text
            return
        }
        clearGroupNotice()
        let notice = GroupNotice(text: text, undo: undo, after: app.projectGroups)
        groupNotice = notice
        groupNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled, self?.groupNotice?.id == notice.id { self?.clearGroupNotice() }
        }
    }

    func clearGroupNotice() {
        groupNoticeTask?.cancel()
        groupNoticeTask = nil
        groupNotice = nil
        groupFeedback = nil
    }

    /// The verified copy that stands for a group or import member (`ShelfRecovery.verifiedPath`), judged by the latest read of its
    /// own file. Worked out each time and never saved, so the row goes back to its own file when that is there again.
    func verifiedPath(_ member: ProjectGroupReference) -> String? {
        guard member.hasProjectID else { return nil }
        let cache = app.recentProjects
        let file = member.path.map { URL(fileURLWithPath: $0, isDirectory: false).standardizedFileURL }
        let found = file.flatMap { cache.items[$0]?.importedProject?.reference.id }
        var read = found == nil ? "pending" : "read"
        if let failure = file.flatMap({ cache.failed[$0] }) { read = failure == .projectMissing ? "notFound" : "readError" }
        return ShelfRecovery.verifiedPath(member, read: read, foundID: found, verified: shelfKnownLocations)
    }

    /// The one way a group takes a moved project's path (design.md §3.4), run when the user has opened that project and its editor is
    /// here: each member that names it at another path is read there again, and takes this path when its file is gone or holds
    /// another project. A member that has changed since is left alone.
    func followOpenProject() {
        guard let document, !document.isVersion, let opened = currentGroupedProject?.reference, let file = opened.path else { return }
        for member in Set(app.projectGroups.entries.flatMap(\.projects)) where member.id == opened.id && member.path != file {
            Task {
                let found = if let path = member.path { await app.recentProjects.readProject(URL(fileURLWithPath: path, isDirectory: false)) } else { ProjectRead("notFound", nil) }
                guard ShelfRecovery.verifiedPath(member, read: found.read, foundID: found.id, verified: [opened]) != nil else { return }
                // A Locate or removal that is saving writes the groups it started from.
                while recoverySaving { try? await Task.sleep(for: .milliseconds(20)) }
                guard currentGroupedProject?.reference == opened else { return }
                repairGroupPaths { $0.repairMembers { $0 == member ? file : nil } }
            }
        }
    }

    func repairGroupPaths(_ repair: (inout ProjectGroups) -> Bool) {
        var groups = app.projectGroups
        var notice = groupNotice
        guard repair(&groups) else { return }
        if var before = notice?.undo {
            _ = repair(&before)
            notice?.undo = before
        }
        notice?.after = groups
        groupNotice = notice
        app.projectGroups = groups
    }

    @discardableResult func editGroups(_ edit: (inout ProjectGroups) -> Bool) -> Bool {
        guard !recoverySaving else { return false }
        recoveryUndo = nil
        var groups = app.projectGroups
        guard edit(&groups) else { return false }
        clearGroupNotice()
        app.projectGroups = groups
        return true
    }
}
