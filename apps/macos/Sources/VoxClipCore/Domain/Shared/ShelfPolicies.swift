import Foundation

public struct ShelfCandidate: Sendable {
    public let id: String?
    public let path: String?
    public let title: String?
    public init(id: String?, path: String?, title: String?) {
        self.id = id
        self.path = path
        self.title = title
    }

    public var filterID: String {
        if let id { return "explorer.row.filter." + id }
        return "explorer.row.filterPath." + ShelfSearch.encode(path ?? "")
    }
}

public struct ShelfMembership: Sendable {
    let id: String
    let name: String
    let ids: [String]
    public init(id: String, name: String, ids: [String]) {
        self.id = id
        self.name = name
        self.ids = ids
    }
}

public enum ShelfSearch {
    public struct Hit: Sendable {
        public let index: Int
        public let groups: [String]
        public let secondary: String?
    }

    public static func encode(_ path: String) -> String {
        path.utf8.map { byte in
            switch byte {
            case 45, 48...57, 65...90, 95, 97...122: String(UnicodeScalar(byte))
            default: String(format: "%%%02X", byte)
            }
        }.joined()
    }

    private static func fold(_ text: String) -> String {
        var result = ""
        for scalar in text.decomposedStringWithCanonicalMapping.unicodeScalars where scalar.properties.generalCategory != .nonspacingMark {
            let upper = scalar.properties.uppercaseMapping
            result.unicodeScalars.append(upper.unicodeScalars.count == 1 ? upper.unicodeScalars.first! : scalar)
        }
        return result
    }

    public static func match(_ query: String, _ files: [ShelfCandidate], _ manual: [ShelfMembership]) -> [Hit] {
        let needle = fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !needle.isEmpty else { return [] }
        var index: [String: [ShelfMembership]] = [:]
        var indexed = Set<String>()
        for group in manual where indexed.insert(group.id).inserted {
            for id in Set(group.ids) { index[id, default: []].append(group) }
        }
        var seen = Set<Data>()
        var hits = [Hit]()
        for (position, file) in files.enumerated() {
            let groups = file.id.flatMap { index[$0] } ?? []
            let leaf = file.path?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
            let fields = [ProjectShelf.title(saved: file.title, path: file.path), leaf] + groups.map(\.name)
            guard fields.contains(where: { fold($0).range(of: needle, options: .literal) != nil }) else { continue }
            let key = file.id.map { "id:" + $0 } ?? "path:" + (file.path ?? "")
            guard seen.insert(Data(key.utf8)).inserted else { continue }
            hits.append(Hit(index: position, groups: groups.map(\.id), secondary: groups.isEmpty ? nil : groups.map(\.name).joined(separator: " · ")))
        }
        return hits
    }
}

public struct ShelfFilterSession<Bookmark> {
    public private(set) var query = ""
    private var original: Bookmark?
    public init() {}
    public mutating func update(_ text: String, bookmark: @autoclosure () -> Bookmark) -> Bookmark? {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            query = ""
            defer { original = nil }
            return original
        }
        if query.isEmpty { original = bookmark() }
        query = text
        return nil
    }
}

public struct ShelfDiagnosis: Sendable, Equatable {
    public let state: String
    public let cause: String?
    public let warning: String?
    public let action: String
    public init(read: String?, decode: String? = nil, media: String? = nil) {
        switch read {
        case nil: (state, cause, warning, action) = ("unsaved", "unsaved", "Unsaved project", "explain")
        case "pending": (state, cause, warning, action) = ("checking", nil, nil, "wait")
        case "notFound": (state, cause, warning, action) = ("projectMissing", read, "Project missing", "repair")
        case "read" where decode == "valid":
            switch media {
            case "notFound": (state, cause, warning, action) = ("videoMissing", "mediaNotFound", "Video not found", "openAndRelinkMedia")
            case "ready": (state, cause, warning, action) = ("available", nil, nil, "open")
            default: (state, cause, warning, action) = ("videoUnreadable", "mediaUnreadable", "Can't read video", "openAndRelinkMedia")
            }
        default: (state, cause, warning, action) = ("projectUnreadable", read == "read" ? "decodeFailed" : read, "Can't read project", "repair")
        }
    }

    public static func library(_ items: [ShelfDiagnosis]) -> String {
        if items.isEmpty { return "firstRun" }
        if items.contains(where: { $0.action == "open" || $0.action == "openAndRelinkMedia" }) { return "library" }
        return items.contains(where: { $0.action == "wait" }) ? "checking" : "recovery"
    }
}

public enum ShelfRecovery {
    public typealias Stores = [String: [ShelfReference]]
    public static func parent(_ path: String?, root: String?, reachable: (String) -> Bool) -> (path: String?, reason: String?) {
        guard var current = path else { return (nil, "This project hasn't been saved.") }
        let unavailable = (nil as String?, "No parent folder is reachable." as String?)
        guard let root, !root.isEmpty else { return unavailable }
        let separator: Character = root.hasPrefix("/") ? "/" : "\\"
        let prefix = root.last == separator ? root : root + String(separator)
        while current.hasPrefix(prefix), current != root, let end = current.lastIndex(of: separator) {
            current = end < current.index(current.startIndex, offsetBy: root.count) ? root : String(current[..<end])
            if reachable(current) { return (current, nil) }
        }
        return unavailable
    }

    public static func locate(_ stores: inout Stores, source: String, target: ShelfReference, path: String?, decodedID: String?) -> String? {
        guard let path, stores[source]?.contains(target) == true else { return nil }
        guard let decodedID else { return "Can't read project" }
        guard decodedID == target.id else { return "This is a different project. Choose the original project." }
        for (key, records) in stores {
            stores[key] = records.map { item in
                guard item.id == target.id, key != "recent" || item.path == target.path else { return item }
                return ShelfReference(id: item.id, path: path)
            }
        }
        return nil
    }

    /// The outcome of a read that found no file, from that file's `parent`: "notFound", or "readError" while its drive or share can't
    /// be reached, because the file may still be there.
    public static func notFound(parent: String?) -> String { parent == nil ? "readError" : "notFound" }

    /// The verified copy (open now, then Recent) that stands for a group member while nothing, or another project, is at its own path.
    /// Nil when the member's own path holds. Only an opened project saves the result (design.md §3.4).
    public static func verifiedPath(_ member: ShelfReference, read: String, foundID: String?, verified: @autoclosure () -> [ShelfReference]) -> String? {
        guard !member.id.isEmpty else { return nil }
        guard member.path == nil || read == "notFound" || (read == "read" && foundID != nil && foundID != member.id) else { return nil }
        let copies = verified().filter { $0.id == member.id && $0.path != nil }
        return copies.contains { $0.path == member.path } ? nil : copies.first?.path
    }

    /// What a click does once its own read of the project file ends: "open", "repair", or "recheck" for a Recent file that changed
    /// since its row loaded. A member never opens another project.
    public static func opening(_ read: String, foundID: String?, expectedID: String?, member: Bool) -> String {
        guard read == "read", let foundID else { return "repair" }
        if expectedID == nil || expectedID == foundID { return "open" }
        return member ? "repair" : "recheck"
    }

    /// Takes back one Locate or removal and leaves later edits alone. Returns false, changing nothing, when the edit is out of date:
    /// its list is gone, the located file moved on, or the list has that project again (Recent, which lists files: that file).
    public static func undo(_ stores: inout Stores, before: Stores, after: Stores) -> Bool {
        var restored = stores
        for (key, original) in before where original != after[key] {
            guard let expected = after[key], var current = stores[key] else { return false }
            // A Recent file's project ID may still be loading, so Recent is matched by file.
            let recent = key == "recent"
            func same(_ first: ShelfReference, _ second: ShelfReference) -> Bool { recent ? first.path == second.path : first == second }
            for (index, old) in original.enumerated() where !expected.contains(where: { same($0, old) }) {
                if original.count > expected.count {
                    guard !current.contains(where: { recent ? $0.path == old.path : $0.id == old.id }) else { return false }
                    current.insert(old, at: min(index, current.count))
                } else {
                    guard let slot = current.firstIndex(where: { same($0, expected[index]) }) else { return false }
                    current[slot] = old
                }
            }
            restored[key] = current
        }
        stores = restored
        return true
    }

    public struct Removal: Sendable {
        public let source: String
        public let index: Int
        public let target: ShelfReference
        public let label: String
        public let notice: String
        public func restore(_ stores: inout Stores) {
            guard let records = stores[source], !records.contains(target) else { return }
            stores[source]?.insert(target, at: min(index, records.count))
        }
    }

    public static func remove(_ stores: inout Stores, source: String, target: ShelfReference, title: String, group: String) -> Removal? {
        guard let index = stores[source]?.firstIndex(of: target) else { return nil }
        stores[source]?.remove(at: index)
        let name = source == "recent" ? "Recent" : source == "imports" ? "Import history" : group
        let label = source == "recent" || source == "imports" ? "Remove from list" : "Remove from " + group
        return Removal(source: source, index: index, target: target, label: label, notice: "Removed “\(title)” from \(name).")
    }
}

public struct ShelfDock: Sendable {
    public private(set) var width: Double
    public private(set) var rail = false
    public private(set) var autoClose = false
    public var open = true
    private var narrow = false
    public var enabled: Bool { open && !rail }
    public var occupied: Double { rail ? 48 : open ? width : 0 }
    private static func clamp(_ value: Double) -> Double { value.isFinite ? min(320, max(220, value)) : 224 }
    public init(_ value: Double? = nil) { width = Self.clamp(value ?? 224) }
    public mutating func commit(_ value: Double) -> Double {
        if enabled { width = Self.clamp(value) }
        return width
    }
    public mutating func measure(_ client: Double?, home: Bool) {
        autoClose = false
        guard let client, client > 0 else { return }
        rail = !home && client < 1200
        autoClose = home && client < 1000 && !narrow
        narrow = home && client < 1000
        if autoClose { open = false }
    }
}
