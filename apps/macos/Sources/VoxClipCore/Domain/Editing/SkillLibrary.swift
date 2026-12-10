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
    private let creatorNames: Set<String>

    public static func load(shared: URL, data: URL?) -> Self {
        Self(shipped: read(shared.appending(path: "skills")), creator: data.map { read($0.appending(path: "skills")) } ?? [:])
    }

    static func forRequests(shared: URL) -> Self {
        let isolated = ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"]?.isEmpty == false
        return load(shared: shared, data: TestProcess.isRunning && !isolated ? nil : DataLocations().root)
    }

    public static func suggestionBindings(shared: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: shared.appending(path: "data/agent-suggestion-skills.json")) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    public init(shipped: [String: String], creator: [String: String]) {
        creatorNames = Set(creator.map { Self.parse(folder: $0.key, markdown: $0.value).name })
        shippedEntries = Self.resolveEntries(shipped: shipped, creator: [:])
        entries = creator.isEmpty ? shippedEntries : Self.resolveEntries(shipped: shipped, creator: creator)
    }

    private var validCreatorOverrides: Set<String> {
        Set(entries.compactMap { creatorNames.contains($0.name) && $0.resolved != nil ? $0.name : nil })
    }

    public func choices(for run: Run) -> [ResolvedSkill] {
        let effective = entries.filter { Self.actions($0.runs).contains(run.rawValue) }.compactMap(\.resolved)
        let names = Set(effective.map(\.name))
        return (effective + activeShippedChoices(for: run).filter { !names.contains($0.name) }).sorted { $0.name < $1.name }
    }

    public func creatorChoices(for run: Run) -> [ResolvedSkill] {
        entries.filter { creatorNames.contains($0.name) && Self.actions($0.runs).contains(run.rawValue) }
            .compactMap(\.resolved).sorted { $0.name < $1.name }
    }

    public func binding(for run: Run, preferred: String? = nil) -> Binding? {
        let choices = choices(for: run)
        let shipped = activeShippedChoices(for: run)
        let defaultName = shippedChoices(for: run).first?.name
        guard let skill = choices.first(where: { $0.name == preferred })
            ?? choices.first(where: { $0.name == defaultName }) ?? choices.first else { return nil }
        let effective = entries.contains { $0.name == skill.name && $0.resolved != nil && Self.actions($0.runs).contains(run.rawValue) }
        if !effective || (preferred != nil && (preferred != skill.name || !creatorNames.contains(skill.name))) {
            if let fallback = shipped.first(where: { $0.name == skill.name }) ?? shipped.first {
                return Binding(skill: fallback, notice: "Using the shipped skill \(fallback.name) because your skill is unavailable.")
            }
            if preferred != nil, let fallback = choices.first(where: { $0.name == defaultName }) {
                return Binding(skill: fallback, notice: "Using the shipped skill \(fallback.name) because your skill is unavailable.")
            }
            return nil
        }
        return Binding(skill: skill, notice: nil)
    }

    func binding(for run: Run, preferred: String?, contextTokens: Int?, tokenPolicy: AITokenPolicy) -> Binding? {
        guard let binding = binding(for: run, preferred: preferred) else { return nil }
        let shipped = shippedChoices(for: run)
        guard let contextTokens, !shipped.contains(binding.skill),
              tokenPolicy.estimate(binding.skill.text) > contextTokens / 4 else { return binding }
        let overridden = validCreatorOverrides
        let eligible = shipped.filter { $0.name == binding.skill.name || !overridden.contains($0.name) }
        if let fallback = eligible.first(where: { $0.name == binding.skill.name }) ?? eligible.first {
            return Binding(skill: fallback, notice: "Your \(binding.skill.name) skill is too long for this model, so VoxClip used the shipped one.")
        }
        if let defaultName = shipped.first?.name,
           let fallback = choices(for: run).first(where: { $0.name == defaultName && tokenPolicy.estimate($0.text) <= contextTokens / 4 }) {
            return Binding(skill: fallback, notice: "Your \(binding.skill.name) skill is too long for this model, so VoxClip used the shipped one.")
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

    private static func resolveEntries(shipped: [String: String], creator: [String: String]) -> [Entry] {
        var sources: [String: Source] = [:]
        for (folder, markdown) in shipped.sorted(by: { $0.key < $1.key }) + creator.sorted(by: { $0.key < $1.key }) {
            let source = Self.parse(folder: folder, markdown: markdown)
            sources[source.name] = source
        }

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

        return sources.values.sorted(by: { $0.name < $1.name }).map { source in
            let skill: ResolvedSkill?
            let reason: String?
            switch resolve(source, path: []) {
            case .resolved(let text): (skill, reason) = (ResolvedSkill(name: source.name, text: text), nil)
            case .invalid(let message, _): (skill, reason) = (nil, message)
            }
            return Entry(name: source.name, description: source.description, category: source.category,
                         runs: source.runs, resolved: skill, reason: reason)
        }
    }

    public func matching(_ query: String) -> [Entry] {
        let query = Self.trim(query)
        guard !query.isEmpty else { return entries }
        return entries.filter { entry in
            entry.name.range(of: query, options: [.literal, .caseInsensitive]) != nil ||
                entry.description.range(of: query, options: [.literal, .caseInsensitive]) != nil
        }
    }

    private static func parse(folder: String, markdown: String) -> Source {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        let end = lines.first == "---" ? lines.dropFirst().firstIndex(of: "---") : nil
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

    private static func isSkillName(_ name: String) -> Bool {
        name.range(of: #"^[a-z0-9]+(?:-[a-z0-9]+)*\z"#, options: .regularExpression) != nil
    }

    private static func trim(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

    private static func read(_ root: URL) -> [String: String] {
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
