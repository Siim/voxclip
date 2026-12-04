import Foundation
import VoxClipCore

struct ProjectGroupReference: Codable, Equatable, Sendable {
    let id: String
    var path: String?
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

struct ProjectGroup: Identifiable, Equatable {
    let id: String
    var name: String
    var projects: [ProjectGroupReference] = []
}

struct ProjectGroups: Equatable {
    static let key = "ui.projectGroups"
    private(set) var entries: [ProjectGroup] = []

    init(_ value: JSONValue?) {
        guard case let .array(groups) = value else { return }
        entries = groups.compactMap { group in
            guard case let .object(fields) = group, case let .string(id) = fields["id"],
                  case let .string(name) = fields["name"], case let .array(projects) = fields["projects"] else { return nil }
            return ProjectGroup(id: id, name: name, projects: projects.compactMap { project in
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
        guard let index = index(id), !entries[index].projects.contains(where: { Self.matches($0, project) }) else { return false }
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

    mutating func updatePath(for projectID: String, to path: String) -> Bool {
        var changed = false
        for index in entries.indices {
            if let row = entries[index].projects.firstIndex(where: { $0.id == projectID }), entries[index].projects[row].path != path {
                entries[index].projects[row].path = path
                changed = true
            }
        }
        return changed
    }

    static func matches(_ first: ProjectGroupReference, _ second: ProjectGroupReference) -> Bool {
        first.id == second.id || (first.path != nil && first.path == second.path)
    }

    static func resolvePath(_ project: ProjectGroupReference, known: [ProjectGroupReference], exists: (String) -> Bool) -> String? {
        known.lazy.filter { $0.id == project.id }.compactMap(\.path).first(where: exists)
            ?? project.path.flatMap { exists($0) ? $0 : nil }
    }

    static func memberFile(_ project: ProjectGroupReference, resolvedPath: String?) -> GroupProjectFile {
        resolvedPath.map(GroupProjectFile.available) ?? (project.path == nil ? .unsaved : .missing)
    }

    mutating func repairPaths(from known: [ProjectGroupReference], exists: (String) -> Bool) -> Bool {
        var changed = false
        for id in Set(entries.flatMap(\.projects).map(\.id)) {
            if let path = Self.resolvePath(.init(id: id, path: nil), known: known, exists: exists), updatePath(for: id, to: path) {
                changed = true
            }
        }
        return changed
    }

    private func index(_ id: String) -> Int? { entries.firstIndex { $0.id == id } }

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
            let folder = source.hasPrefix("/") ? URL(fileURLWithPath: source).deletingLastPathComponent().path : nil
            self.init(reference: .init(id: project.id, path: url?.standardizedFileURL.path), created: project.createdAt, folder: folder)
        }
    }

    static func nextLocalMidnight(after now: Date, timeZone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone
        return calendar.dateInterval(of: .day, for: now)?.end ?? now.addingTimeInterval(60)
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
                let name = URL(fileURLWithPath: folder).lastPathComponent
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
}

@MainActor extension WorkspaceShell {
    var currentGroupedProject: ProjectGroups.Imported? {
        guard let document, !document.demo else { return nil }
        return .init(project: document.project, url: document.fileURL)
    }

    func groupReference(for url: URL) -> ProjectGroupReference {
        app.recentProjects.items[url]?.importedProject?.reference ?? .init(id: url.standardizedFileURL.path, path: url.standardizedFileURL.path)
    }

    @discardableResult func editGroups(_ edit: (inout ProjectGroups) -> Bool) -> Bool {
        var groups = app.projectGroups
        guard edit(&groups) else { return false }
        app.projectGroups = groups
        return true
    }
}
