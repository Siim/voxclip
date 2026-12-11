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

    /// Runs `body` as this library's only store caller in the process: every store on the same learnings file shares one
    /// recursive lock, so each write reads the file, checks the row and replaces it without another caller in between.
    /// Another process writing the same file isn't guarded against, as with the rest of the same-user data dir.
    func serialized<T>(_ body: () throws -> T) rethrows -> T {
        let lock = Locks.shared.lock(file.resolvingSymlinksInPath().standardizedFileURL.path)
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private final class Locks: @unchecked Sendable {
        static let shared = Locks()
        private let guardLock = NSLock()
        private var locks: [String: NSRecursiveLock] = [:]

        func lock(_ path: String) -> NSRecursiveLock {
            guardLock.lock()
            defer { guardLock.unlock() }
            if let lock = locks[path] { return lock }
            let lock = NSRecursiveLock()
            locks[path] = lock
            return lock
        }
    }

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

    /// Replaces the file. Only the store's own writes call this, under the lock and after reading the row they change.
    private func write(_ learnings: [Learning]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try encoder.encode(File(schema: Self.schema, learnings: learnings)).write(to: file, options: .atomic)
    }

    @discardableResult
    public func add(_ offer: AgentLearning.Offer, projectId: String, turnId: String, connector: String, model: String,
                    at time: Date) throws -> Learning {
        try serialized { try append(offer, projectId: projectId, turnId: turnId, connector: connector, model: model, at: time) }
    }

    private func append(_ offer: AgentLearning.Offer, projectId: String, turnId: String, connector: String, model: String,
                        at time: Date) throws -> Learning {
        var learnings = try load()
        let learning = Learning(id: UUID().uuidString.lowercased(), rule: offer.rule, skill: offer.skill, evidence: offer.evidence,
                                projectId: projectId, turnId: turnId, connector: connector, model: model,
                                createdAt: Date(timeIntervalSince1970: time.timeIntervalSince1970.rounded(.down)))
        learnings.append(learning)
        try write(learnings)
        return learning
    }

    @discardableResult
    public func update(_ id: String, _ change: (inout Learning) throws -> Void) throws -> Learning {
        try serialized { try replace(id, change) }
    }

    private func replace(_ id: String, _ change: (inout Learning) throws -> Void) throws -> Learning {
        var learnings = try load()
        guard let index = learnings.firstIndex(where: { $0.id == id }) else {
            throw SkillEditorStore.EditError(message: "This rule is no longer in your learnings.")
        }
        try change(&learnings[index])
        try write(learnings)
        return learnings[index]
    }

    public static let alreadyApproved = "This rule is already in the skill."
    public static let changed = "The rule changed. Approve it again."
    public static let declined = "This rule was declined."
    /// The skill's text changed after the price was shown: nothing is sent.
    public static let recipeChanged = "The skill changed. Approve again to redo it against the new text."
    /// The skill's text changed while Claude worked: the reply is kept, and nothing is saved.
    public static let skillChanged = "The skill changed while Claude worked. Approve again to redo it against the new text."

    /// A reply or failure for a request the creator has since reworded, retargeted, declined or finished. It is discarded.
    public struct Superseded: Error {}

    /// A rule whose approval may already be in its skill: it stays as it is until recovery has checked that skill.
    public static let checking = "Checking the saved skill. Try again when Skills are available."

    public func reword(_ id: String, rule: String, skills: SkillEditorStore? = nil) throws -> Learning {
        guard let rule = AgentLearning.rule(rule) else {
            throw SkillEditorStore.EditError(message: "Write the rule as one sentence on one line, in at most \(AgentLearning.maxRuleCharacters) characters.")
        }
        return try settled(id, skills: skills) { learning in
            try Self.open(learning)
            learning.rule = rule
            Self.drop(&learning)
        }
    }

    public func retarget(_ id: String, skill: String, skills: SkillEditorStore) throws -> Learning {
        guard skills.library().entries.contains(where: { $0.name == skill && $0.reason == nil }) else {
            throw SkillEditorStore.EditError(message: "Choose a skill in your library.")
        }
        return try settled(id, skills: skills) { learning in
            try Self.open(learning)
            learning.skill = skill
            Self.drop(&learning)
        }
    }

    /// Decline also ends an approval in flight: its reply is discarded. An approval already saved into the skill is
    /// recovered first, so it can't be declined.
    public func decline(_ id: String, skills: SkillEditorStore? = nil) throws -> Learning {
        try settled(id, skills: skills) { learning in
            try Self.open(learning)
            learning.state = .declined
            learning.reason = nil
            learning.request = nil
            learning.reply = nil
        }
    }

    /// Undo for Decline: the rule is offered again.
    public func restore(_ id: String, skills: SkillEditorStore? = nil) throws -> Learning {
        try settled(id, skills: skills) { learning in
            if learning.state == .declined { learning.state = .offered }
        }
    }

    /// Changes one row under the lock. A row with a pending mark is settled first: recovery checks it against its skill
    /// through `skills`. With no skill store, or a mark recovery couldn't check, the row stays as it is.
    private func settled(_ id: String, skills: SkillEditorStore?, _ change: (inout Learning) throws -> Void) throws -> Learning {
        try serialized {
            if try load().contains(where: { $0.id == id && $0.pending != nil }) {
                try Self.unsettled(id, try skills.map { try recover(skills: $0) })
            }
            return try replace(id, change)
        }
    }

    /// Refuses a change while the row still has a pending mark after recovery (or with no recovery at all).
    private static func unsettled(_ id: String, _ recovered: [Learning]?) throws {
        guard let recovered, !recovered.contains(where: { $0.id == id && $0.pending != nil }) else {
            throw SkillEditorStore.EditError(message: checking)
        }
    }

    /// Approve, before anything is dispatched: binds a request to the wording and skill the creator approved and to the
    /// recipe it quotes (`recipe`, its SHA-256), which must still be the skill's text. A request for the same recipe whose
    /// reply is stored is kept, so a retry reuses what was paid for. Any other gets a fresh request: an interrupted one may
    /// already have been charged, and the creator retries it knowingly. If this write fails, nothing may be sent.
    public func begin(_ id: String, rule: String, skill: String, recipe: String, skills: SkillEditorStore) throws -> Learning {
        try serialized {
            try Self.unsettled(id, try recover(skills: skills))
            return try bind(id, rule: rule, skill: skill, recipe: recipe, skills: skills)
        }
    }

    private func bind(_ id: String, rule: String, skill: String, recipe: String, skills: SkillEditorStore) throws -> Learning {
        try update(id) { learning in
            try Self.open(learning)
            guard learning.state != .declined else { throw SkillEditorStore.EditError(message: Self.declined) }
            guard learning.rule == rule, learning.skill == skill else { throw SkillEditorStore.EditError(message: Self.changed) }
            guard let entry = skills.library().entries.first(where: { $0.name == skill }), SkillPassages.hash(entry.markdown) == recipe else {
                throw SkillEditorStore.EditError(message: Self.recipeChanged)
            }
            if learning.request == nil || learning.reply == nil || ![.approving, .notSaved].contains(learning.state) || learning.recipe != recipe {
                learning.request = UUID().uuidString.lowercased()
                learning.reply = nil
                learning.recipe = recipe
            }
            learning.state = .approving
            learning.reason = nil
        }
    }

    /// Stores Claude's reply on the offer before the skill is saved. A reply to any other request is discarded.
    public func record(_ id: String, request: String, reply: JSONValue) throws -> Learning {
        try update(id) { learning in
            try Self.current(learning, request)
            learning.reply = reply
        }
    }

    /// A failed request: only the request the offer is waiting on can mark it Not saved.
    public func notSaved(_ id: String, request: String, reason: String) throws -> Learning {
        try update(id) { learning in
            try Self.current(learning, request)
            learning.state = .notSaved
            learning.reason = reason
            learning.request = nil
            learning.reply = nil
        }
    }

    private static func open(_ learning: Learning) throws {
        guard learning.state != .approved else { throw SkillEditorStore.EditError(message: alreadyApproved) }
    }

    private static func current(_ learning: Learning, _ request: String) throws {
        guard learning.state == .approving, learning.request == request else { throw Superseded() }
    }

    /// A new wording or skill needs a new request.
    private static func drop(_ learning: inout Learning) {
        learning.request = nil
        learning.reply = nil
        if learning.state == .approving { learning.state = .offered }
    }

    /// Works the stored reply into the skill through the skill editor, so history, rotation and Reset to shipped still
    /// apply. Only the request the offer is waiting on is saved; any other is discarded. The reply is applied to the
    /// skill's current text, which must still be the recipe the request quoted. Before the skill is written, the offer
    /// records a pending mark with the SHA-256 of the text being saved, so an approval cut off after that write is
    /// finished by recovery and never saved twice. A reply that can't be applied leaves the skill unchanged and marks
    /// the rule Not saved with the reason; a failed save, or a skill that changed while Claude worked, keeps the reply.
    public func approve(_ id: String, request: String, skills: SkillEditorStore, at now: Date = Date()) throws -> Learning {
        try serialized { try commit(id, request: request, skills: skills, at: now) }
    }

    private func commit(_ id: String, request: String, skills: SkillEditorStore, at now: Date) throws -> Learning {
        let recovered = try recover(skills: skills, at: now)
        try Self.unsettled(id, recovered)
        guard let learning = recovered.first(where: { $0.id == id }) else {
            throw SkillEditorStore.EditError(message: "This rule is no longer in your learnings.")
        }
        try Self.current(learning, request)
        var reason: String?
        var keep = false
        var applied: SkillPassages.Applied?
        do {
            guard let reply = learning.reply else { throw SkillPassages.Failure.invalid }
            guard let entry = skills.library().entries.first(where: { $0.name == learning.skill }) else {
                throw SkillEditorStore.EditError(message: "This skill is no longer in your library.")
            }
            guard SkillPassages.hash(entry.markdown) == learning.recipe else {
                keep = true
                throw SkillEditorStore.EditError(message: Self.skillChanged)
            }
            applied = try SkillPassages.applied(reply, to: entry.markdown)
        } catch let failure as SkillPassages.Failure {
            reason = failure.reason
        } catch {
            reason = (error as? SkillEditorStore.EditError)?.message ?? "VoxClip couldn’t save the skill."
        }
        if let applied {
            // If this write fails, nothing is saved and the reply stays for a retry.
            _ = try replace(id) { learning in
                try Self.current(learning, request)
                learning.pending = .init(skill: learning.skill, sha256: SkillPassages.hash(applied.text))
                learning.passage = applied.passage
                learning.offset = applied.offset
            }
            keep = true
            do { try skills.save(applied.text, editing: learning.skill) } catch {
                reason = (error as? SkillEditorStore.EditError)?.message ?? "VoxClip couldn’t save the skill."
            }
        }
        let version = reason == nil ? Self.version(learning.skill, skills: skills) : nil
        return try replace(id) { learning in
            try Self.current(learning, request)
            learning.pending = nil
            if reason == nil {
                Self.finish(&learning, version: version, at: now)
            } else {
                learning.state = .notSaved
                learning.reason = reason
                learning.passage = nil
                learning.offset = nil
                if !keep {
                    learning.request = nil
                    learning.reply = nil
                }
            }
        }
    }

    /// Settles approvals cut off between saving the skill and marking the offer. An approving offer whose pending mark
    /// matches its skill's current text is Approved with that version. A mark that doesn't match is dropped: the skill was
    /// never written, or has changed since, and nothing is claimed. A mark whose skill can't be read is kept, and its row
    /// waits. Runs when the store loads and before any change to a row with a mark.
    @discardableResult
    public func recover(skills: SkillEditorStore, at now: Date = Date()) throws -> [Learning] {
        try serialized {
            var learnings = try load()
            guard learnings.contains(where: { $0.pending != nil }) else { return learnings }
            let library = skills.library()
            var changed = false
            for index in learnings.indices {
                guard let pending = learnings[index].pending,
                      let entry = library.entries.first(where: { $0.name == pending.skill }) else { continue }
                changed = true
                learnings[index].pending = nil
                guard learnings[index].state == .approving, SkillPassages.hash(entry.markdown) == pending.sha256 else {
                    learnings[index].passage = nil
                    learnings[index].offset = nil
                    continue
                }
                Self.finish(&learnings[index], version: Self.version(pending.skill, skills: skills), at: now)
            }
            if changed { try write(learnings) }
            return learnings
        }
    }

    /// The version the skill's current text is: one past its newest history entry.
    private static func version(_ skill: String, skills: SkillEditorStore) -> Int? {
        (try? skills.history(skill).first?.number).flatMap { $0 }.map { $0 + 1 }
    }

    private static func finish(_ learning: inout Learning, version: Int?, at now: Date) {
        learning.state = .approved
        learning.reason = nil
        learning.version = version
        learning.approvedAt = now
        learning.request = nil
        learning.reply = nil
    }
}
