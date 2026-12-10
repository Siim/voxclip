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

    public func modified(_ entry: SkillLibrary.Entry) -> Date? {
        let file = (entry.isOverride ? root : shippedRoot).appending(path: entry.folder).appending(path: "SKILL.md")
        return try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    public func history(_ name: String) throws -> [Version] {
        try versionFiles(name).map { number, file in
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
        try update(name, replacing: previous, savedAt: savedAt) {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try markdown.write(to: file, atomically: true, encoding: .utf8)
        }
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
        try update(name, replacing: entry.markdown, savedAt: modified(entry)) { try FileManager.default.removeItem(at: file) }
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
        let target = try Self.finalPath(file)
        let creator = try Self.finalPath(root)
        let shipped = try Self.finalPath(shippedRoot)
        func contains(_ parent: String) -> Bool {
            target.caseInsensitiveCompare(parent) == .orderedSame ||
                target.range(of: parent + "/", options: [.anchored, .caseInsensitive]) != nil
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

    private func update(_ name: String, replacing previous: String?, savedAt: Date?, write: () throws -> Void) throws {
        let versions = try versionFiles(name)
        let directory = try folder(name).appending(path: "versions")
        clearRetiredVersions(in: directory)
        guard let previous else { try write(); return }
        let archived = directory.appending(path: "\((versions.first?.0 ?? 0) + 1).md")
        try checkLinks(archived)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        var retired: [(original: URL, staged: URL)] = []
        var wroteArchive = false
        do {
            for (_, original) in versions.dropFirst(Self.retained - 1) {
                let staged = directory.appending(path: "\(Self.retiredPrefix)\(UUID().uuidString).tmp")
                do { try files.moveItem(at: original, to: staged) }
                catch { throw EditError(message: "VoxClip couldn't remove the oldest skill version.") }
                retired.append((original, staged))
            }
            try previous.write(to: archived, atomically: true, encoding: .utf8)
            wroteArchive = true
            if let savedAt { try files.setAttributes([.modificationDate: savedAt], ofItemAtPath: archived.path) }
            try write()
        } catch {
            if wroteArchive { try? files.removeItem(at: archived) }
            for (original, staged) in retired.reversed() { try files.moveItem(at: staged, to: original) }
            throw error
        }
        for (_, staged) in retired { try? files.removeItem(at: staged) }
    }

    private static let retiredPrefix = ".retired-"

    private func clearRetiredVersions(in directory: URL) {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let staged = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        for file in staged where file.pathExtension == "tmp" {
            let name = file.deletingPathExtension().lastPathComponent
            guard name.hasPrefix(Self.retiredPrefix), UUID(uuidString: String(name.dropFirst(Self.retiredPrefix.count))) != nil,
                  let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            try? files.removeItem(at: file)
        }
    }
}
