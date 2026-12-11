import Foundation

/// The creator's learnings in `<data dir>/learnings.json` (shared/schemas/learnings.schema.json). Nothing here is sent
/// anywhere; Approve sends one rule and its recipe to the connector that offered it.
public struct LearningsStore: Sendable {
    public struct ReadError: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    public static let schema = "voxclip-learnings/1"
    public static let readFailure = "VoxClip couldn’t read your learnings. The file is unchanged."

    private struct File: Codable {
        let schema: String
        let learnings: [Learning]
    }

    public let data: URL
    public var file: URL { data.appending(path: "learnings.json") }

    public init(data: URL) { self.data = data }

    public static func offeredCount(_ learnings: [Learning]) -> Int { learnings.filter { $0.state == .offered }.count }

    public func load() throws -> [Learning] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let read = try? decoder.decode(File.self, from: Data(contentsOf: file)), read.schema == Self.schema else {
            throw ReadError(message: Self.readFailure)
        }
        return read.learnings
    }

    public func save(_ learnings: [Learning]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try encoder.encode(File(schema: Self.schema, learnings: learnings)).write(to: file, options: .atomic)
    }

    @discardableResult
    public func add(_ offer: AgentLearning.Offer, projectId: String, turnId: String, connector: String, model: String,
                    at time: Date) throws -> Learning {
        var learnings = try load()
        let learning = Learning(id: UUID().uuidString.lowercased(), rule: offer.rule, skill: offer.skill, evidence: offer.evidence,
                                projectId: projectId, turnId: turnId, connector: connector, model: model,
                                createdAt: Date(timeIntervalSince1970: time.timeIntervalSince1970.rounded(.down)))
        learnings.append(learning)
        try save(learnings)
        return learning
    }

    @discardableResult
    public func update(_ id: String, _ change: (inout Learning) throws -> Void) throws -> Learning {
        var learnings = try load()
        guard let index = learnings.firstIndex(where: { $0.id == id }) else {
            throw SkillEditorStore.EditError(message: "This rule is no longer in your learnings.")
        }
        try change(&learnings[index])
        try save(learnings)
        return learnings[index]
    }

    public func reword(_ id: String, rule: String) throws -> Learning {
        guard let rule = AgentLearning.rule(rule) else {
            throw SkillEditorStore.EditError(message: "Write the rule on one line, in at most \(AgentLearning.maxRuleCharacters) characters.")
        }
        return try update(id) { learning in
            guard learning.state != .approved else { throw SkillEditorStore.EditError(message: "This rule is already in the skill.") }
            learning.rule = rule
        }
    }

    public func retarget(_ id: String, skill: String, library: SkillLibrary) throws -> Learning {
        guard library.entries.contains(where: { $0.name == skill && $0.reason == nil }) else {
            throw SkillEditorStore.EditError(message: "Choose a skill in your library.")
        }
        return try update(id) { learning in
            guard learning.state != .approved else { throw SkillEditorStore.EditError(message: "This rule is already in the skill.") }
            learning.skill = skill
        }
    }

    public func decline(_ id: String) throws -> Learning {
        try update(id) { learning in
            guard learning.state != .approved else { throw SkillEditorStore.EditError(message: "This rule is already in the skill.") }
            learning.state = .declined
            learning.reason = nil
        }
    }

    /// Undo for Decline: the rule is offered again.
    public func restore(_ id: String) throws -> Learning {
        try update(id) { learning in
            if learning.state == .declined { learning.state = .offered }
        }
    }

    public func notSaved(_ id: String, reason: String) throws -> Learning {
        try update(id) { learning in
            learning.state = .notSaved
            learning.reason = reason
        }
    }

    /// Works the rule into its skill through the skill editor, so history, rotation and Reset to shipped still apply.
    /// Any failure leaves the skill unchanged and marks the rule Not saved with the reason.
    public func approve(_ id: String, edit: JSONValue, skills: SkillEditorStore) throws -> Learning {
        guard let learning = try load().first(where: { $0.id == id }) else {
            throw SkillEditorStore.EditError(message: "This rule is no longer in your learnings.")
        }
        let reason: String?
        do {
            guard let entry = skills.library().entries.first(where: { $0.name == learning.skill }) else {
                throw SkillEditorStore.EditError(message: "This skill is no longer in your library.")
            }
            let text = try SkillPassages.apply(edit, to: entry.markdown)
            try skills.save(text, editing: learning.skill)
            reason = nil
        } catch let failure as SkillPassages.Failure {
            reason = failure.reason
        } catch {
            reason = (error as? SkillEditorStore.EditError)?.message ?? "VoxClip couldn’t save the skill."
        }
        return try update(id) { learning in
            learning.state = reason == nil ? .approved : .notSaved
            learning.reason = reason
        }
    }
}
