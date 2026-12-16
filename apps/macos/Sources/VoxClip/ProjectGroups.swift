import Foundation
import VoxClipCore

/// A group member: the project ID and its last known file (the Core's shelf reference, design.md §3.4).
typealias ProjectGroupReference = ShelfReference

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
    static let importsKey = "ui.projectImports"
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
                entries[index].projects[row] = ProjectGroupReference(id: projectID, path: path)
                changed = true
            }
        }
        return changed
    }

    static func matches(_ first: ProjectGroupReference, _ second: ProjectGroupReference) -> Bool {
        first.id == second.id || (first.path != nil && first.path == second.path)
    }

    private struct ProjectIdentity: Decodable { let id: String }

    static func projectID(atPath path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return nil }
        return (try? JSONDecoder().decode(ProjectIdentity.self, from: data))?.id
    }

    static func resolvePath(_ project: ProjectGroupReference, known: [ProjectGroupReference],
                            projectIDAtPath: (String) -> String? = ProjectGroups.projectID(atPath:)) -> String? {
        func matches(_ path: String) -> Bool { projectIDAtPath(path) == project.id }
        return known.lazy.filter { $0.id == project.id }.compactMap(\.path).first(where: matches)
            ?? project.path.flatMap { matches($0) ? $0 : nil }
    }

    static func memberFile(_ project: ProjectGroupReference, resolvedPath: String?) -> GroupProjectFile {
        resolvedPath.map(GroupProjectFile.available) ?? (project.path == nil ? .unsaved : .missing)
    }

    /// Why a member's last known file can't open: no file there is Project missing; a file that can't be read or decoded is
    /// Can't read project; a readable project with another ID means the member moved, so it is missing too (design.md §3.4).
    static func unavailableState(atPath path: String, projectIDAtPath: (String) -> String? = ProjectGroups.projectID(atPath:)) -> ShelfFileState {
        guard FileManager.default.fileExists(atPath: path) else { return .projectMissing }
        return projectIDAtPath(path) == nil ? .projectUnreadable : .projectMissing
    }

    mutating func repairPaths(from known: [ProjectGroupReference],
                              projectIDAtPath: (String) -> String? = ProjectGroups.projectID(atPath:)) -> Bool {
        var changed = false
        for id in Set(entries.flatMap(\.projects).map(\.id)) {
            if let path = Self.resolvePath(.init(id: id, path: nil), known: known, projectIDAtPath: projectIDAtPath), updatePath(for: id, to: path) {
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
        let path: String = url.standardizedFileURL.path
        // A row whose file failed to load keeps the project ID it last loaded with.
        return app.recentProjects.items[url]?.importedProject?.reference ?? .init(id: app.recentProjects.knownProjectID(url) ?? path, path: path)
    }

    @discardableResult func editGroups(_ edit: (inout ProjectGroups) -> Bool) -> Bool {
        var groups = app.projectGroups
        guard edit(&groups) else { return false }
        app.projectGroups = groups
        return true
    }
}
