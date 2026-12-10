import Foundation

public struct StyleKitLibrary: Sendable {
    private let directory: URL
    private var defaultFile: URL { directory.appending(path: ".default") }

    public init(data: URL) { directory = data.appending(path: "kits", directoryHint: .isDirectory) }

    public func migrate(_ style: ClipStyle) throws {
        guard !FileManager.default.fileExists(atPath: defaultFile.path) else { return }
        if try kit(id: StyleKit.migrationID) == nil {
            try save(StyleKit(id: StyleKit.migrationID, name: "My style", clipStyle: style))
        }
        try setDefault(id: StyleKit.migrationID)
    }

    public var defaultID: String? {
        guard let id = try? String(contentsOf: defaultFile, encoding: .utf8), StyleKit.validID(id) else { return nil }
        return id
    }

    public func list() -> [StyleKit] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { try? kit(id: $0.deletingPathExtension().lastPathComponent) }
            .sorted { $0.id < $1.id }
    }

    public func kit(id: String) throws -> StyleKit? {
        let file = try url(id: id)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let value = try StyleKit.read(contentsOf: file)
        guard value.id == id else { throw StyleKitError(field: "id") }
        return value
    }

    public func save(_ kit: StyleKit) throws {
        let data = try kit.data()
        let destination = try url(id: kit.id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
    }

    public func update(_ kit: StyleKit) throws -> StyleKit {
        guard let stored = try self.kit(id: kit.id), stored.version == kit.version, stored.version < Int(Int32.max) else {
            throw StyleKitError(field: "version")
        }
        var next = kit
        next.version += 1
        try save(next)
        return next
    }

    public func setDefault(id: String) throws {
        guard try kit(id: id) != nil else { throw StyleKitError(field: "id") }
        try Data(id.utf8).write(to: defaultFile, options: .atomic)
    }

    public func remove(id: String) throws {
        if id == defaultID {
            guard let replacement = list().first(where: { $0.id != id }) else { throw StyleKitError(field: "Keep one default kit") }
            try setDefault(id: replacement.id)
        }
        try FileManager.default.removeItem(at: url(id: id))
    }

    public func importing(contentsOf file: URL) throws -> StyleKit {
        try importing(StyleKit.read(contentsOf: file))
    }

    public func importing(_ data: Data) throws -> StyleKit {
        try importing(StyleKit.read(data))
    }

    private func importing(_ kit: StyleKit) throws -> StyleKit {
        var value = kit
        if FileManager.default.fileExists(atPath: try url(id: value.id).path) { value.id = "kit-" + UUID().uuidString.lowercased() }
        try save(value)
        return value
    }

    private func url(id: String) throws -> URL {
        guard StyleKit.validID(id) else { throw StyleKitError(field: "id") }
        return directory.appending(path: id + ".json")
    }
}
