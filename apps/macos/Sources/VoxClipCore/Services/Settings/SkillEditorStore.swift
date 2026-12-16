import Foundation

public struct SkillEditorStore: Sendable {
    public struct Version: Identifiable, Sendable {
        public var id: Int { number }
        public let number: Int
        public let markdown: String
        public let modified: Date?
    }

    public struct EditError: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    public static let template = """
        ---
        name: my-skill
        description: Describe what this skill does
        category: Clips
        ---
        Write the recipe here.
        """

    private static let retained = 20
    private let shared: URL
    private let data: URL
    private var root: URL { data.appending(path: "skills") }
    private var shippedRoot: URL { shared.appending(path: "skills") }

    public init(shared: URL, data: URL) {
        self.shared = shared
        self.data = data
    }

    public func library() -> SkillLibrary { .load(shared: shared, data: data) }

    private var drafts: URL { root.appending(path: ".drafts") }
    private func draftFile(_ id: UUID) -> URL { drafts.appending(path: id.uuidString.lowercased() + ".md") }

    public func keepPaidDraft(_ id: UUID, markdown: String) throws {
        let file = draftFile(id)
        try checkLinks(file)
        try FileManager.default.createDirectory(at: drafts, withIntermediateDirectories: true)
        try markdown.write(to: file, atomically: true, encoding: .utf8)
    }

    public func paidDrafts() -> [(id: UUID, markdown: String)] {
        guard (try? checkLinks(drafts)) != nil,
              let files = try? FileManager.default.contentsOfDirectory(at: drafts, includingPropertiesForKeys: nil) else { return [] }
        return files.compactMap { file in
            guard file.pathExtension == "md", let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  (try? checkLinks(file)) != nil, let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            return (id, text)
        }
    }

    public func removePaidDraft(_ id: UUID) throws {
        let file = draftFile(id)
        try checkLinks(file)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }

    public func modified(_ entry: SkillLibrary.Entry) -> Date? {
        let file = (entry.isOverride ? root : shippedRoot).appending(path: entry.folder).appending(path: "SKILL.md")
        return try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    public func history(_ name: String) throws -> [Version] {
        try recoverVersions(name)
        return try versionFiles(name).map { number, file in
            Version(number: number, markdown: try String(contentsOf: file, encoding: .utf8),
                    modified: try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        }
    }

    public func validate(_ markdown: String, editing expectedName: String? = nil, creating: Bool = false) throws -> String {
        guard let name = SkillLibrary.draftName(markdown) else { throw EditError(message: "This skill has an invalid header.") }
        if creating || expectedName.map({ $0 != name }) == true {
            let destination = try folder(name)
            if FileManager.default.fileExists(atPath: destination.path) ||
                (try? FileManager.default.destinationOfSymbolicLink(atPath: destination.path)) != nil {
                throw EditError(message: "A skill folder named \(name) already exists.")
            }
        }
        if let expectedName, name != expectedName { throw EditError(message: "Keep the name of the skill you’re editing.") }
        let shipped = SkillLibrary.read(shippedRoot)
        var creator = SkillLibrary.read(root)
        if let existing = SkillLibrary(shipped: shipped, creator: creator).entries.first(where: { $0.name == name }) {
            if creating { throw EditError(message: "A skill with this name already exists.") }
            if existing.isOverride && existing.folder != name {
                throw EditError(message: "The skill folder must match its name before it can be edited.")
            }
        }
        creator[name] = markdown
        let draft = SkillLibrary(shipped: shipped, creator: creator).entries.first { $0.name == name }
        if let reason = draft?.reason { throw EditError(message: reason) }
        return name
    }

    @discardableResult
    public func save(_ markdown: String, editing expectedName: String? = nil, creating: Bool = false) throws -> String {
        let name = try validate(markdown, editing: expectedName, creating: creating)
        let file = try folder(name).appending(path: "SKILL.md")
        try checkLinks(file)
        let previous: String?
        let savedAt: Date?
        if FileManager.default.fileExists(atPath: file.path) {
            previous = try String(contentsOf: file, encoding: .utf8)
            savedAt = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        } else {
            let entry = library().entries.first { $0.name == name }
            previous = entry?.markdown
            savedAt = entry.flatMap { modified($0) }
        }
        try update(name, file: file, replacing: previous, with: markdown, savedAt: savedAt)
        return name
    }

    public func restore(_ name: String, version: Int) throws {
        guard let archived = try history(name).first(where: { $0.number == version }) else {
            throw EditError(message: "This version is no longer available.")
        }
        try save(archived.markdown, editing: name)
    }

    public func reset(_ name: String) throws {
        guard let entry = library().entries.first(where: { $0.name == name }), entry.hasShipped, entry.isOverride else { return }
        guard entry.folder == name else { throw EditError(message: "The skill folder must match its name before it can be edited.") }
        let file = try folder(name).appending(path: "SKILL.md")
        try checkLinks(file)
        try update(name, file: file, replacing: entry.markdown, with: nil, savedAt: modified(entry))
    }

    public func setPreference(_ name: String, _ preference: SkillLibrary.Preference) throws {
        guard library().entries.contains(where: { $0.name == name }) else { throw EditError(message: "This skill is no longer available.") }
        let file = root.appending(path: "preferences.json")
        try checkLinks(file)
        var preferences = try Self.readPreferences(file)
        if preference == SkillLibrary.Preference() { preferences.removeValue(forKey: name) }
        else { preferences[name] = preference }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try encoder.encode(preferences).write(to: file, options: .atomic)
    }

    static func readPreferences(_ file: URL) throws -> [String: SkillLibrary.Preference] {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey]
        if let values = try? file.resourceValues(forKeys: keys) {
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw EditError(message: "Invalid skill preferences file.") }
        }
        do { return try JSONDecoder().decode([String: SkillLibrary.Preference].self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
    }

    private func folder(_ name: String) throws -> URL {
        guard SkillLibrary.isSkillName(name) else { throw EditError(message: "This skill has an invalid name.") }
        return root.appending(path: name)
    }

    private func versionFiles(_ name: String) throws -> [(Int, URL)] {
        let directory = try folder(name).appending(path: "versions")
        try checkLinks(directory)
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey]
        let files: [URL]
        do { files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return [] }
        return files.compactMap { file in
            guard file.pathExtension == "md", let number = Int(file.deletingPathExtension().lastPathComponent),
                  number > 0, number < Int(Int32.max), file.lastPathComponent == "\(number).md",
                  let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true,
                  values.isSymbolicLink != true else { return nil }
            return (number, file)
        }.sorted { $0.0 > $1.0 }
    }

    private func checkLinks(_ file: URL) throws {
        let target = (try Self.finalPath(file) as NSString).pathComponents
        let creator = try Self.finalPath(root)
        let shipped = try Self.finalPath(shippedRoot)
        func contains(_ parent: String) -> Bool {
            target.starts(with: (parent as NSString).pathComponents) { $0.caseInsensitiveCompare($1) == .orderedSame }
        }
        guard !contains(shipped) else {
            throw EditError(message: "The creator library must not be the shipped skills folder.")
        }
        guard contains(creator) else { throw EditError(message: "The skills editor cannot write outside your skills folder.") }
        var item = file
        while true {
            if (try? FileManager.default.attributesOfItem(atPath: item.path)[.type] as? FileAttributeType) == .typeSymbolicLink {
                throw EditError(message: "The skills editor cannot follow symbolic links.")
            }
            if item.standardizedFileURL.path == data.standardizedFileURL.path { break }
            item = item.deletingLastPathComponent()
        }
    }

    private static func finalPath(_ file: URL) throws -> String {
        let path = file.standardizedFileURL.path
        if let resolved = realpath(path, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        guard errno == ENOENT, path != "/" else {
            throw EditError(message: "VoxClip couldn't resolve the skills folder.")
        }
        let parent = try finalPath(file.standardizedFileURL.deletingLastPathComponent())
        return (parent as NSString).appendingPathComponent(file.lastPathComponent)
    }

    private func update(_ name: String, file: URL, replacing previous: String?, with next: String?, savedAt: Date?) throws {
        try recoverVersions(name, forWrite: true)
        let files = FileManager.default
        let folder = file.deletingLastPathComponent()
        guard let previous, !Self.sameText(previous, next) else {
            if let next {
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                try next.write(to: file, atomically: true, encoding: .utf8)
            }
            return
        }
        let versions = try versionFiles(name)
        let directory = folder.appending(path: "versions")
        let number = (versions.first?.0 ?? 0) + 1
        let archived = directory.appending(path: "\(number).md")
        try checkLinks(archived)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let pending = directory.appending(path: ".pending-\(number).tmp")
        try checkLinks(pending)
        var retired: (original: URL, staged: URL)?
        do {
            if versions.count >= Self.retained, let (oldest, original) = versions.last {
                let staged = directory.appending(path: ".retired-\(oldest).tmp")
                try checkLinks(staged)
                do { try files.moveItem(at: original, to: staged) }
                catch { throw EditError(message: "VoxClip couldn't remove the oldest skill version.") }
                retired = (original, staged)
            }
            if let next {
                try previous.write(to: pending, atomically: true, encoding: .utf8)
                if let savedAt { try files.setAttributes([.modificationDate: savedAt], ofItemAtPath: pending.path) }
                try next.write(to: file, atomically: true, encoding: .utf8)
            } else {
                try files.moveItem(at: file, to: archived)
            }
        } catch {
            try? files.removeItem(at: pending)
            if let retired { try? files.moveItem(at: retired.staged, to: retired.original) }
            throw error
        }
        if next != nil, (try? files.moveItem(at: pending, to: archived)) == nil { return }
        if let retired { try? files.removeItem(at: retired.staged) }
    }

    private static func sameText(_ previous: String, _ current: String?) -> Bool {
        current.map { previous.utf8.elementsEqual($0.utf8) } ?? false
    }

    private func recoverVersions(_ name: String, forWrite: Bool = false) throws {
        let folder = try folder(name)
        let directory = folder.appending(path: "versions")
        try checkLinks(directory)
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let staged: [URL]
        do { staged = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return }
        func versions(withPrefix prefix: String) -> [(Int, URL)] {
            staged.compactMap { file in
                let stem = file.deletingPathExtension().lastPathComponent
                guard file.pathExtension == "tmp", stem.hasPrefix(prefix),
                      let number = Int(stem.dropFirst(prefix.count)), number > 0, number < Int(Int32.max),
                      stem == "\(prefix)\(number)", let values = try? file.resourceValues(forKeys: keys),
                      values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
                return (number, file)
            }
        }
        var cleanupError: (any Error)?
        var committed = false
        let pending = versions(withPrefix: ".pending-")
        if !pending.isEmpty {
            let file = folder.appending(path: "SKILL.md")
            try checkLinks(file)
            let current: String?
            if files.fileExists(atPath: file.path) { current = try String(contentsOf: file, encoding: .utf8) }
            else { current = library().entries.first { $0.name == name }?.markdown }
            for (number, temporary) in pending {
                let previous = try String(contentsOf: temporary, encoding: .utf8)
                if Self.sameText(previous, current) {
                    do { try files.removeItem(at: temporary) } catch { cleanupError = error }
                } else {
                    try files.moveItem(at: temporary, to: directory.appending(path: "\(number).md"))
                    committed = true
                }
            }
        }
        let retired = versions(withPrefix: ".retired-")
        if !retired.isEmpty {
            let rotated = try committed || versionFiles(name).count >= Self.retained
            for (number, temporary) in retired {
                if rotated {
                    do { try files.removeItem(at: temporary) } catch { cleanupError = error }
                } else {
                    try files.moveItem(at: temporary, to: directory.appending(path: "\(number).md"))
                }
            }
        }
        if forWrite, let cleanupError { throw cleanupError }
    }
}
