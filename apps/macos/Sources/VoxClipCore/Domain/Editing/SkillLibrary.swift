import Foundation

public struct ResolvedSkill: Codable, Equatable, Sendable {
    public let name: String
    public let text: String

    func tasteBlock(heading: String = "The creator's skill for this request:") -> String { "\(heading) \(name)\n\(text)" }
}

public struct SkillLibrary: Sendable {
    public enum Run: String, CaseIterable, Codable, Sendable {
        case claudeMode = "Claude mode"
        case findClips = "Find clips"
        case showreelShape = "Showreel shape"
        case singleStretchShape = "Single stretch shape"
        case makeItPostable = "Make it postable"
        case lookChoices = "Look choices"
        case bRollChoices = "B-roll choices"
    }

    public struct Binding: Sendable, Equatable {
        public let skill: ResolvedSkill
        public let notice: String?
        var fallbackNotice: FallbackNotice? { notice.map { FallbackNotice(name: skill.name, text: $0) } }
    }

    public struct FallbackNotice: Sendable, Equatable {
        public let name: String
        public let text: String
        package init(name: String, text: String) { self.name = name; self.text = text }
    }

    public struct Preference: Codable, Equatable, Sendable {
        public var enabled: Bool
        public var starred: Bool

        public init(enabled: Bool = true, starred: Bool = false) {
            self.enabled = enabled
            self.starred = starred
        }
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
    private let shippedEntries: [Entry]

    public static func load(shared: URL, data: URL?) -> Self {
        guard let data else { return Self(shipped: read(shared.appending(path: "skills")), creator: [:]) }
        let root = data.appending(path: "skills")
        return Self(shipped: read(shared.appending(path: "skills")), creator: read(root),
                    preferences: (try? SkillEditorStore.readPreferences(root.appending(path: "preferences.json"))) ?? [:])
    }

    static func forRequests(shared: URL) -> Self {
        let isolated = ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"]?.isEmpty == false
        return load(shared: shared, data: TestProcess.isRunning && !isolated ? nil : DataLocations().root)
    }

    public static func suggestionBindings(shared: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: shared.appending(path: "data/agent-suggestion-skills.json")) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    public init(shipped: [String: String], creator: [String: String], preferences: [String: Preference] = [:]) {
        shippedEntries = Self.resolveEntries(shipped: shipped, creator: [:], preferences: [:])
        entries = creator.isEmpty && preferences.isEmpty ? shippedEntries
            : Self.resolveEntries(shipped: shipped, creator: creator, preferences: preferences)
    }

    private var validCreatorOverrides: Set<String> {
        Set(entries.compactMap { $0.isOverride && $0.preference.enabled && $0.resolved != nil ? $0.name : nil })
    }

    private func effectiveEntries(for run: Run) -> [Entry] {
        entries.filter { $0.preference.enabled && $0.resolved != nil && Self.actions($0.runs).contains(run.rawValue) }
    }

    public func choices(for run: Run) -> [ResolvedSkill] {
        let effective = effectiveEntries(for: run).compactMap(\.resolved)
        let names = Set(effective.map(\.name))
        return (effective + activeShippedChoices(for: run).filter { !names.contains($0.name) }).sorted { $0.name < $1.name }
    }

    public func creatorChoices(for run: Run) -> [ResolvedSkill] {
        effectiveEntries(for: run).filter(\.isOverride).compactMap(\.resolved).sorted { $0.name < $1.name }
    }

    public func binding(for run: Run, preferred: String? = nil) -> Binding? {
        let effective = effectiveEntries(for: run)
        let shipped = activeShippedChoices(for: run)
        let defaultName = shippedChoices(for: run).first?.name
        if let preferred {
            // An enabled, valid choice that no longer declares this action has moved: the action runs as if nothing were chosen.
            if let chosen = entries.first(where: { $0.name == preferred && $0.isOverride && $0.preference.enabled }), let skill = chosen.resolved {
                if Self.actions(chosen.runs).contains(run.rawValue) { return Binding(skill: skill, notice: nil) }
                return binding(for: run)
            }
            if let fallback = shipped.first(where: { $0.name == preferred }) ?? shipped.first
                ?? effective.first(where: { $0.name == defaultName })?.resolved {
                return Binding(skill: fallback, notice: unavailableNotice(fallback, run: run))
            }
            return nil
        }
        if let skill = (effective.first(where: \.isOverride)
                        ?? effective.first(where: { $0.name == defaultName }) ?? effective.first)?.resolved {
            return Binding(skill: skill, notice: nil)
        }
        if let fallback = shipped.first {
            return Binding(skill: fallback, notice: unavailableNotice(fallback, run: run))
        }
        return nil
    }

    /// A fallback notice names the text that went out: the shipped recipe, or the creator's own override of the default.
    private func unavailableNotice(_ fallback: ResolvedSkill, run: Run) -> String {
        shippedChoices(for: run).contains(fallback)
            ? "Using the shipped skill \(fallback.name) because your skill is unavailable."
            : "Using your skill \(fallback.name) because your chosen skill is unavailable."
    }

    func binding(for run: Run, preferred: String?, contextTokens: Int?, tokenPolicy: AITokenPolicy) -> Binding? {
        guard let binding = binding(for: run, preferred: preferred) else { return nil }
        let shipped = shippedChoices(for: run)
        guard let contextTokens, !shipped.contains(binding.skill),
              tokenPolicy.estimate(binding.skill.text) > contextTokens / 4 else { return binding }
        let overridden = validCreatorOverrides
        let eligible = shipped.filter { $0.name == binding.skill.name || !overridden.contains($0.name) }
        let used = { (fallback: ResolvedSkill) in shipped.contains(fallback) ? "the shipped one" : "your \(fallback.name)" }
        if let fallback = eligible.first(where: { $0.name == binding.skill.name }) ?? eligible.first
            ?? shipped.first.flatMap({ defaultSkill in
                choices(for: run).first { $0.name == defaultSkill.name && tokenPolicy.estimate($0.text) <= contextTokens / 4 }
            }) {
            return Binding(skill: fallback, notice: "Your \(binding.skill.name) skill is too long for this model, so VoxClip used \(used(fallback)).")
        }
        return shipped.isEmpty ? binding : nil
    }

    private func activeShippedChoices(for run: Run) -> [ResolvedSkill] {
        let overridden = validCreatorOverrides
        return shippedChoices(for: run).filter { !overridden.contains($0.name) }
    }

    private func shippedChoices(for run: Run) -> [ResolvedSkill] {
        shippedEntries.filter { Self.actions($0.runs).contains(run.rawValue) }.compactMap(\.resolved)
    }

    private static func resolveEntries(shipped: [String: String], creator: [String: String],
                                       preferences: [String: Preference]) -> [Entry] {
        var sources: [String: Source] = [:]
        var shippedSources: [String: Source] = [:]
        var files: [String: (folder: String, markdown: String)] = [:]
        var shippedNames: Set<String> = []
        var creatorNames: Set<String> = []
        for (local, library) in [(false, shipped), (true, creator)] {
            for (folder, markdown) in library.sorted(by: { $0.key < $1.key }) {
                let source = Self.parse(folder: folder, markdown: markdown)
                sources[source.name] = source
                files[source.name] = (folder, markdown)
                if local { creatorNames.insert(source.name) }
                else { shippedNames.insert(source.name); shippedSources[source.name] = source }
            }
        }
        let sourceFiles = files
        let bundledNames = shippedNames
        let localNames = creatorNames

        var resolved: [String: String] = [:]
        func resolve(_ source: Source, local: Bool, path: [String]) -> Resolution {
            let key = (local ? "creator/" : "shipped/") + source.name
            if let text = resolved[key] { return .resolved(text) }
            if let start = path.firstIndex(of: source.name) {
                return .invalid("Skill inheritance contains a cycle.", cycle: Set(path[start...]))
            }
            guard source.valid else { return .invalid("This skill has an invalid header.") }
            var parts: [String] = []
            for name in source.bases {
                guard let inherited = inherit(name, path: path + [source.name]) else { return .invalid("Base skill is missing: \(name).") }
                switch inherited {
                case .resolved(let text): parts.append(text)
                case .invalid(_, let cycle):
                    return cycle.contains(source.name) ? inherited : .invalid("Base skill is unavailable: \(name).")
                }
            }
            let text = (parts + [source.body]).joined(separator: "\n\n---\n\n")
            resolved[key] = text
            return .resolved(text)
        }
        // A base resolves through its effective entry: the creator's recipe while it is on and valid, otherwise the shipped
        // recipe of that name. Off or invalid creator text is never inherited.
        func inherit(_ name: String, path: [String]) -> Resolution? {
            if localNames.contains(name), let own = sources[name] {
                if preferences[name]?.enabled ?? true {
                    let result = resolve(own, local: true, path: path)
                    if case .resolved = result { return result }
                    if shippedSources[name] == nil { return result }
                } else if shippedSources[name] == nil {
                    return .invalid("Base skill is unavailable: \(name).")
                }
            }
            return shippedSources[name].map { resolve($0, local: false, path: path) }
        }

        return sources.values.sorted(by: { $0.name < $1.name }).map { source in
            let skill: ResolvedSkill?
            let reason: String?
            switch resolve(source, local: localNames.contains(source.name), path: []) {
            case .resolved(let text): (skill, reason) = (ResolvedSkill(name: source.name, text: text), nil)
            case .invalid(let message, _): (skill, reason) = (nil, message)
            }
            let file = sourceFiles[source.name]
            let preference = preferences[source.name] ?? Preference()
            return Entry(name: source.name, description: source.description, category: source.category,
                         runs: source.runs, resolved: skill, reason: reason, markdown: file?.markdown ?? "",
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
                      valid: valid && named && category != nil && !description.isEmpty && !body.isEmpty
                          && bases.allSatisfy(isSkillName) && actions(fields["runs"]).allSatisfy { Run(rawValue: $0) != nil })
    }

    private static func actions(_ runs: String?) -> [String] { runs?.components(separatedBy: ",").map(trim) ?? [] }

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
