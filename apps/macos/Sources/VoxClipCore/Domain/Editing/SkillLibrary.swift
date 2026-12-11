import Foundation

public struct ResolvedSkill: Codable, Equatable, Sendable {
    public let name: String
    public let text: String
}

public struct SkillLibrary: Sendable {
    public struct Preference: Codable, Equatable, Sendable {
        public var enabled: Bool
        public var starred: Bool

        public init(enabled: Bool = true, starred: Bool = false) {
            self.enabled = enabled
            self.starred = starred
        }
    }

    public struct BoundSkill: Sendable {
        public let skill: ResolvedSkill
        public let notice: String?
    }

    public enum Category: String, CaseIterable, Sendable {
        case clips = "Clips"
        case story = "Story and pacing"
        case sound = "Sound"
        case picture = "Picture and captions"
        case posting = "Posting"
    }

    public struct Entry: Identifiable, Sendable {
        public var id: String { name }
        public let name: String
        public let description: String
        public let category: Category
        public let runs: String?
        public let resolved: ResolvedSkill?
        public let reason: String?
        public let markdown: String
        public let bases: [String]
        public let hasShipped: Bool
        public let isOverride: Bool
        public let preference: Preference
        let folder: String
    }

    private struct Source {
        let name: String
        let description: String
        let category: Category
        let runs: String?
        let bases: [String]
        let body: String
        let valid: Bool
    }

    private enum Resolution {
        case resolved(String)
        case invalid(String, cycle: Set<String> = [])
    }

    public let entries: [Entry]
    private let shipped: [String: String]

    public static func load(shared: URL, data: URL) -> Self {
        let root = data.appending(path: "skills")
        return Self(shipped: read(shared.appending(path: "skills")), creator: read(root),
                    preferences: (try? SkillEditorStore.readPreferences(root.appending(path: "preferences.json"))) ?? [:])
    }

    public static func suggestionBindings(shared: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: shared.appending(path: "data/agent-suggestion-skills.json")) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    public init(shipped: [String: String], creator: [String: String], preferences: [String: Preference] = [:]) {
        self.shipped = shipped
        var sources: [String: Source] = [:]
        var files: [String: (folder: String, markdown: String)] = [:]
        var shippedNames: Set<String> = []
        var shippedBindings: [String: String] = [:]
        var creatorNames: Set<String> = []
        for (local, library) in [(false, shipped), (true, creator)] {
            for (folder, markdown) in library.sorted(by: { $0.key < $1.key }) {
                let source = Self.parse(folder: folder, markdown: markdown)
                sources[source.name] = source
                files[source.name] = (folder, markdown)
                if local { creatorNames.insert(source.name) }
                else {
                    shippedNames.insert(source.name)
                    shippedBindings[source.name] = source.runs
                }
            }
        }
        let sourceFiles = files
        let bundledNames = shippedNames
        let localNames = creatorNames

        var resolved: [String: String] = [:]
        func resolve(_ source: Source, path: [String]) -> Resolution {
            if let text = resolved[source.name] { return .resolved(text) }
            if let start = path.firstIndex(of: source.name) {
                return .invalid("Skill inheritance contains a cycle.", cycle: Set(path[start...]))
            }
            guard source.valid else { return .invalid("This skill has an invalid header.") }
            var parts: [String] = []
            for name in source.bases {
                guard let basis = sources[name] else { return .invalid("Base skill is missing: \(name).") }
                let inherited = resolve(basis, path: path + [source.name])
                switch inherited {
                case .resolved(let text): parts.append(text)
                case .invalid(_, let cycle):
                    return cycle.contains(source.name) ? inherited : .invalid("Base skill is unavailable: \(name).")
                }
            }
            let text = (parts + [source.body]).joined(separator: "\n\n---\n\n")
            resolved[source.name] = text
            return .resolved(text)
        }

        entries = sources.values.sorted(by: { $0.name < $1.name }).map { source in
            let skill: ResolvedSkill?
            let reason: String?
            switch resolve(source, path: []) {
            case .resolved(let text): (skill, reason) = (ResolvedSkill(name: source.name, text: text), nil)
            case .invalid(let message, _): (skill, reason) = (nil, message)
            }
            let file = sourceFiles[source.name]
            let preference = preferences[source.name] ?? Preference()
            let shippedBinding = shippedBindings[source.name]
            let runs = bundledNames.contains(source.name) && (!preference.enabled || skill == nil)
                ? shippedBinding : source.runs ?? shippedBinding
            return Entry(name: source.name, description: source.description, category: source.category,
                         runs: runs, resolved: skill, reason: reason, markdown: file?.markdown ?? "",
                         bases: source.bases, hasShipped: bundledNames.contains(source.name),
                         isOverride: localNames.contains(source.name), preference: preference,
                         folder: file?.folder ?? source.name)
        }
    }

    public func matching(_ query: String) -> [Entry] {
        let enabled = search(query).filter(\.preference.enabled)
        return enabled.filter(\.preference.starred) + enabled.filter { !$0.preference.starred }
    }

    public func search(_ query: String) -> [Entry] {
        let query = Self.trim(query)
        guard !query.isEmpty else { return entries }
        return entries.filter { entry in
            entry.name.range(of: query, options: [.literal, .caseInsensitive]) != nil ||
                entry.description.range(of: query, options: [.literal, .caseInsensitive]) != nil
        }
    }

    public func enabledSkill(named name: String) -> ResolvedSkill? {
        entries.first { $0.name == name && $0.preference.enabled }?.resolved
    }

    public func boundSkill(_ action: String) -> BoundSkill? {
        let matches = entries.lazy.filter { $0.runs == action }
        for entry in matches where entry.isOverride && entry.preference.enabled {
            if let skill = entry.resolved { return BoundSkill(skill: skill, notice: nil) }
        }
        for entry in matches where entry.hasShipped {
            if let fallback = boundSkill(named: entry.name) { return fallback }
        }
        return nil
    }

    public func boundSkill(named name: String) -> BoundSkill? {
        guard let entry = entries.first(where: { $0.name == name }) else { return nil }
        if entry.preference.enabled, let skill = entry.resolved { return BoundSkill(skill: skill, notice: nil) }
        let fallback = Self(shipped: shipped, creator: [:]).enabledSkill(named: name)
        let reason = entry.preference.enabled ? "invalid" : "off"
        return fallback.map { BoundSkill(skill: $0, notice: "Using the shipped \(name); yours is \(reason)") }
    }

    public static func draftName(_ markdown: String) -> String? {
        let source = parse(folder: "", markdown: markdown)
        return source.valid ? source.name : nil
    }

    /// The recipe's lines, split at CR, LF or CRLF alike, the index of the closing `---` line, and where the header
    /// ends in the text (after the closing line's break; the start when there is no header). Skill parsing and
    /// Approve's header guard both read the header here.
    static func header(_ markdown: String) -> (lines: [String], closing: Int?, end: String.Index) {
        var lines: [String] = []
        var ends: [String.Index] = []
        var start = markdown.startIndex
        var index = markdown.startIndex
        while index < markdown.endIndex {
            let character = markdown[index]
            let next = markdown.index(after: index)
            if character == "\n" || character == "\r" || character == "\r\n" {
                lines.append(String(markdown[start..<index]))
                ends.append(next)
                start = next
            }
            index = next
        }
        lines.append(String(markdown[start...]))
        ends.append(markdown.endIndex)
        let closing = lines.first == "---" ? lines.dropFirst().firstIndex(of: "---") : nil
        return (lines, closing, closing.map { ends[$0] } ?? markdown.startIndex)
    }

    private static func parse(folder: String, markdown: String) -> Source {
        let parsed = Self.header(markdown)
        let lines = parsed.lines
        let end = parsed.closing
        var fields: [String: String] = [:]
        var valid = end != nil
        var index = 1
        while let end, index < end {
            let line = lines[index]
            index += 1
            if line.isEmpty { continue }
            guard let colon = line.firstIndex(of: ":") else { valid = false; continue }
            let valueStart = line.index(after: colon)
            guard valueStart < line.endIndex, line[valueStart] == " " || line[valueStart] == "\t" else { valid = false; continue }
            let key = String(line[..<colon])
            var value = trim(String(line[valueStart...]))
            let block = key == "description" && (value == "|" || value == ">")
            if block {
                let separator = value == "|" ? "\n" : " "
                var contents: [String] = []
                while index < end && lines[index].hasPrefix("  ") {
                    contents.append(trim(String(lines[index].dropFirst(2))))
                    index += 1
                }
                value = trim(contents.joined(separator: separator))
            }
            guard ["name", "description", "category", "extends", "runs"].contains(key), let first = value.first,
                  block || (!"&*!|>[]{},\"'".contains(first) && !value.contains(": ")), fields[key] == nil else {
                valid = false
                continue
            }
            fields[key] = value
        }
        let name = fields["name"] ?? ""
        let category = fields["category"].flatMap(Category.init(rawValue:))
        let description = fields["description"] ?? ""
        let bases = fields["extends"].map { $0.components(separatedBy: ",").map(trim) } ?? []
        let body = end.map { trim(lines[($0 + 1)...].joined(separator: "\n")) } ?? ""
        let named = isSkillName(name)
        return Source(name: named ? name : folder, description: description, category: category ?? .clips,
                      runs: fields["runs"], bases: bases, body: body,
                      valid: valid && named && category != nil && !description.isEmpty && !body.isEmpty && bases.allSatisfy(isSkillName))
    }

    static func isSkillName(_ name: String) -> Bool {
        name.range(of: #"^[a-z0-9]+(?:-[a-z0-9]+)*\z"#, options: .regularExpression) != nil
    }

    private static func trim(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func read(_ root: URL) -> [String: String] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys),
                                                                    options: .skipsHiddenFiles)) ?? []
        var sources: [String: String] = [:]
        for folder in folders {
            guard let directory = try? folder.resourceValues(forKeys: keys), directory.isDirectory == true,
                  directory.isSymbolicLink != true else { continue }
            let file = folder.appending(path: "SKILL.md")
            guard let resource = try? file.resourceValues(forKeys: keys), resource.isRegularFile == true,
                  resource.isSymbolicLink != true else { continue }
            sources[folder.lastPathComponent] = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        }
        return sources
    }
}
