import CryptoKit
import Foundation

public struct ImportedLUTLibrary: Sendable, Hashable {
    public struct Entry: Equatable, Sendable {
        public let id: String
        public let label: String
    }

    private let directory: URL

    private var dLogMPreference: URL { directory.appendingPathComponent("d-log-m-default") }

    public var dLogMDefault: String? {
        guard let id = try? String(contentsOf: dLogMPreference, encoding: .utf8), Self.isID(id) else { return nil }
        return id
    }

    public func setDLogMDefault(_ id: String) throws {
        _ = try load(id: id)
        try Data(id.utf8).write(to: dLogMPreference, options: .atomic)
    }
    private static let maxBytes = 32 * 1024 * 1024

    public init(dataDirectory: URL = DataLocations().root) {
        directory = dataDirectory.appendingPathComponent("luts", isDirectory: true)
    }

    public static func isID(_ id: String?) -> Bool {
        guard let id, id.utf8.count == 40, id.hasPrefix("lut") else { return false }
        return id.utf8.dropFirst(3).allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    @discardableResult public func importFile(at source: URL) throws -> Entry {
        let data = try Self.read(source)
        let table = try Self.parse(data)
        let id = Self.identifier(data)
        let title = table.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = String((title.isEmpty ? source.deletingPathExtension().lastPathComponent : title).prefix(120))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file(id), options: .atomic)
        try Data(label.utf8).write(to: directory.appendingPathComponent("\(id).label"), options: .atomic)
        return Entry(id: id, label: label)
    }

    public func entries() -> [Entry] {
        let names = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return names.compactMap { url -> Entry? in
            let id = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "cube", Self.isID(id) else { return nil }
            let labelURL = directory.appendingPathComponent("\(id).label")
            let label = (try? String(contentsOf: labelURL, encoding: .utf8)) ?? "Imported LUT"
            return Entry(id: id, label: label)
        }.sorted { ($0.label, $0.id) < ($1.label, $1.id) }
    }

    public func load(id: String) throws -> CubeLUT {
        guard Self.isID(id) else { throw CocoaError(.fileReadInvalidFileName) }
        let data = try Self.read(file(id))
        guard Self.identifier(data) == id else { throw CocoaError(.fileReadCorruptFile) }
        return try Self.parse(data)
    }

    private func file(_ id: String) -> URL { directory.appendingPathComponent("\(id).cube") }

    private static func identifier(_ data: Data) -> String {
        "lut" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(37)
    }

    private static func read(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
        guard data.count <= maxBytes else { throw CocoaError(.fileReadTooLarge) }
        return data
    }

    private static func parse(_ data: Data) throws -> CubeLUT {
        guard let text = String(data: data, encoding: .utf8) else { throw CubeLUT.ParseError(line: 1) }
        return try CubeLUT.parse(text)
    }
}
