import CryptoKit
import Foundation

/// A rule Claude offered for one of the creator's skills (#113). Stored in `<data dir>/learnings.json`, never in a project.
public struct Learning: Codable, Sendable, Equatable, Identifiable {
    public enum State: String, Codable, Sendable { case offered, approving, approved, declined, notSaved }

    public struct Evidence: Codable, Sendable, Equatable {
        public enum Kind: String, Codable, Sendable { case said, undid, kept }
        public var kind: Kind
        public var turnId: String
        public var changeId: String?
        /// The creator's words or the change label, captured when the rule was offered.
        public var summary: String

        public init(kind: Kind, turnId: String, changeId: String? = nil, summary: String) {
            self.kind = kind; self.turnId = turnId; self.changeId = changeId; self.summary = summary
        }
    }

    public var id: String
    public var rule: String
    public var skill: String
    public var evidence: [Evidence]
    public var projectId: String
    /// The agent turn that offered the rule.
    public var turnId: String
    public var connector: String
    public var model: String
    public var createdAt: Date
    public var state: State
    public var reason: String?
    /// The Approve request this offer is waiting on. A reply to any other request is discarded.
    public var request: String?
    /// The SHA-256 of the recipe `request` quoted. The reply is saved only into that recipe.
    public var recipe: String?
    /// Claude's reply to `request`, stored before the skill is saved so a retry never pays twice.
    public var reply: JSONValue?
    /// Written just before Approve saves the skill: the skill and the SHA-256 of the exact text being saved. If VoxClip stops
    /// before the offer is marked, recovery finds this text in the skill and finishes the approval; it never guesses.
    public struct Pending: Codable, Sendable, Equatable {
        public var skill: String
        public var sha256: String

        public init(skill: String, sha256: String) { self.skill = skill; self.sha256 = sha256 }
    }

    public var pending: Pending?
    /// Once approved: the skill version it created, the passage it added and when (frame 7's "← learned, approved <day>").
    public var version: Int?
    public var passage: String?
    /// The UTF-16 offset of `passage` in the version the approval created. The editor's note sits there, and only while the
    /// text there is still the passage.
    public var offset: Int?
    public var approvedAt: Date?

    /// Approving with a request but no stored reply: VoxClip stopped, or the connector failed after the request went out.
    /// The last try may have been charged, so the next is a fresh, priced Try again. While this process still waits on the
    /// request, the app shows it as working instead.
    public var isInterrupted: Bool { state == .approving && request != nil && reply == nil }

    public init(id: String, rule: String, skill: String, evidence: [Evidence], projectId: String, turnId: String,
                connector: String, model: String, createdAt: Date, state: State = .offered, reason: String? = nil) {
        self.id = id; self.rule = rule; self.skill = skill; self.evidence = evidence; self.projectId = projectId
        self.turnId = turnId; self.connector = connector; self.model = model; self.createdAt = createdAt
        self.state = state; self.reason = reason
    }
}

/// The `learn` field of the agent's final step, and the decisions the model bases it on.
public enum AgentLearning {
    public static let maxRuleCharacters = 200
    public static let maxEvidence = 5
    public static let maxDecisions = 20

    public struct Offer: Codable, Sendable, Equatable {
        public let rule: String
        public let skill: String
        public let evidence: [Learning.Evidence]

        public init?(rule: String, skill: String, evidence: [Learning.Evidence]) {
            guard let rule = AgentLearning.rule(rule), !skill.isEmpty, (1...AgentLearning.maxEvidence).contains(evidence.count) else { return nil }
            self.rule = rule; self.skill = skill; self.evidence = evidence
        }
    }

    /// The trimmed rule, or nil when it is blank, longer than 200 characters, spans lines, or is more than one sentence.
    public static func rule(_ text: String) -> String? {
        let rule = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rule.isEmpty, rule.unicodeScalars.count <= maxRuleCharacters,
              !rule.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 0x7F || [0x85, 0x2028, 0x2029].contains($0.value) }),
              isOneSentence(rule)
        else { return nil }
        return rule
    }

    /// The sentence-break tables, shared with Windows through shared/fixtures/learnings/cases.json.
    static let terminators = Array(".!?…。！？‼⁇".unicodeScalars)
    static let fullWidthTerminators = Array("。！？".unicodeScalars)
    static let closingMarks = Array("\"'”’)]»」』）】〕〉》".unicodeScalars)
    static let abbreviations = ["Dr", "Mr", "Mrs", "Ms", "St", "vs", "etc", "e.g", "i.e", "approx", "No"]

    /// One sentence: no break before the end. A break is a terminator, with any further terminators, closing quotes or
    /// brackets and combining marks after it, followed by whitespace and more text. A full-width terminator followed by
    /// any more text is a break too. A full stop right after a listed abbreviation ("Dr.", "e.g.") isn't a break, and
    /// "1.5 dB" has none. Reads Unicode scalars, as Windows reads runes, so a mark can't hide a full stop.
    static func isOneSentence(_ rule: String) -> Bool {
        let scalars = Array(rule.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let mark = scalars[index]
            index += 1
            guard terminators.contains(mark), !(mark == "." && abbreviation(before: index - 1, in: scalars)) else { continue }
            var fullWidth = fullWidthTerminators.contains(mark)
            while index < scalars.count,
                  terminators.contains(scalars[index]) || closingMarks.contains(scalars[index]) || isCombining(scalars[index]) {
                fullWidth = fullWidth || fullWidthTerminators.contains(scalars[index])
                index += 1
            }
            if index < scalars.count, fullWidth || scalars[index].properties.isWhitespace { return false }
        }
        return true
    }

    /// The letters and full stops just before `end` spell a listed abbreviation, as listed or with a capital first letter.
    private static func abbreviation(before end: Int, in scalars: [Unicode.Scalar]) -> Bool {
        var start = end
        while start > 0, scalars[start - 1] == "." || isLetter(scalars[start - 1]) { start -= 1 }
        guard start < end else { return false }
        let word = String(String.UnicodeScalarView(scalars[start..<end]))
        return abbreviations.contains { $0 == word || $0.prefix(1).uppercased() + $0.dropFirst() == word }
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
        default: false
        }
    }

    private static func isCombining(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark: true
        default: false
        }
    }

    public static func offer(_ value: JSONValue, skills: Set<String>, thread: AgentThread?) -> Offer? {
        offer(value, skills: skills, turns: thread?.turns ?? [])
    }

    /// Validates an offer against the skill names and the project's turns. Anything invalid is dropped (nil).
    public static func offer(_ value: JSONValue, skills: Set<String>, turns: [AgentTurn]) -> Offer? {
        guard let fields = value.aiObject, Set(fields.keys) == ["rule", "skill", "evidence"],
              let rule = fields["rule"]?.aiString, let skill = fields["skill"]?.aiString, skills.contains(skill),
              case .array(let items)? = fields["evidence"] else { return nil }
        var evidence: [Learning.Evidence] = []
        for item in items {
            guard let entry = item.aiObject, Set(entry.keys).isSubset(of: ["kind", "turnId", "changeId"]),
                  let kind = entry["kind"]?.aiString.flatMap(Learning.Evidence.Kind.init(rawValue:)),
                  let turnID = entry["turnId"]?.aiString, let turn = turns.last(where: { $0.id == turnID }) else { return nil }
            let changeID: String?
            switch entry["changeId"] {
            case nil, .null?: changeID = nil
            case .string(let id)?: changeID = id
            default: return nil
            }
            if kind == .said {
                guard changeID == nil else { return nil }
                evidence.append(.init(kind: kind, turnId: turnID, summary: turn.request.text))
            } else {
                guard let changeID, let change = turn.changes.first(where: { $0.id == changeID }) else { return nil }
                evidence.append(.init(kind: kind, turnId: turnID, changeId: changeID, summary: change.label))
            }
        }
        return Offer(rule: rule, skill: skill, evidence: evidence)
    }

    /// The first patch path without member selectors, cut to three keys: `/music[id=bed]/gainDb` is `music/gainDb`.
    public static func kind(_ patch: [AgentPatch]) -> String {
        guard let path = patch.first?.path else { return "edit" }
        let keys = path.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
            .split(separator: "/").prefix(3)
        return keys.isEmpty ? "edit" : keys.joined(separator: "/")
    }

    /// The creator's last 20 Keep and Undo decisions, newest first by when they were made. Claude mode's automatic
    /// keeps carry no decision time, so they aren't listed.
    public static func recentDecisions(_ thread: AgentThread?) -> [JSONValue] {
        let decisions = (thread?.turns ?? []).flatMap { turn in
            turn.changes.compactMap { change -> (at: Date, value: JSONValue)? in
                guard let at = change.decidedAt else { return nil }
                let decision: String
                switch turn.reviewState(for: change) {
                case .kept: decision = "keep"
                case .undone: decision = "undo"
                default: return nil
                }
                return (at, .object(["decision": .string(decision), "kind": .string(kind(change.patch)), "summary": .string(change.label),
                                     "turnId": .string(turn.id), "changeId": .string(change.id)]))
            }
        }
        let newest = decisions.enumerated().sorted { $0.element.at != $1.element.at ? $0.element.at > $1.element.at : $0.offset > $1.offset }
        return newest.prefix(maxDecisions).map(\.element.value)
    }

    /// Frame 7: each approved learning for `skill` whose passage is still where its approval put it, at the 1-based line
    /// where it starts.
    public struct LearnedNote: Equatable, Sendable {
        public let id: String
        public let line: Int
        public let passage: String
        public let approvedAt: Date
    }

    public static func learnedNotes(_ markdown: String, skill: String, learnings: [Learning]) -> [LearnedNote] {
        let units = Array(markdown.utf16)
        return learnings.compactMap { learning -> LearnedNote? in
            guard learning.state == .approved, learning.skill == skill, let passage = learning.passage, !passage.isEmpty,
                  let approvedAt = learning.approvedAt, let offset = learning.offset else { return nil }
            // Only where the approval changed the text, and only while that text is still the passage.
            let quoted = Array(passage.utf16)
            guard offset >= 0, offset + quoted.count <= units.count, units[offset..<offset + quoted.count].elementsEqual(quoted) else { return nil }
            // CR, LF and CRLF each end one line.
            let breaks = units[..<offset].indices.filter { units[$0] == 0x0A || (units[$0] == 0x0D && ($0 + 1 == units.count || units[$0 + 1] != 0x0A)) }.count
            return LearnedNote(id: learning.id, line: breaks + 1, passage: passage, approvedAt: approvedAt)
        }.sorted { $0.line < $1.line }
    }

    /// "← learned, approved today", "… yesterday", or "… Dec 3".
    public static func learnedLabel(approvedAt: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        "← learned, approved \(learnedDay(approvedAt: approvedAt, now: now, calendar: calendar))"
    }

    public static func learnedDay(approvedAt: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(approvedAt, inSameDayAs: now) { return "today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(approvedAt, inSameDayAs: yesterday) { return "yesterday" }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = calendar
        format.timeZone = calendar.timeZone
        format.dateFormat = "MMM d"
        return format.string(from: approvedAt)
    }

    /// The request-data block: the turn the model may cite as `said`, the skill names it may target, and the decisions.
    public static func requestBlock(turnId: String, skills: [String], thread: AgentThread?) -> JSONValue {
        .object(["turnId": .string(turnId), "skills": .array(Set(skills).sorted().map(JSONValue.string)),
                 "decisions": .array(recentDecisions(thread))])
    }
}

/// Applies a `learn-into-skill-v1` reply: exact quoted passages and their replacements, or one appended sentence.
public enum SkillPassages {
    public static let maxPassages = 8
    public static let notSavedPrefix = "Not saved."

    public enum Failure: String, Error, CaseIterable, Sendable {
        case noMatch, ambiguous, overlap, header, unchanged, invalid

        public var reason: String {
            switch self {
            case .noMatch: "Claude quoted a passage that isn’t in the skill."
            case .ambiguous: "Claude quoted a passage that appears more than once in the skill."
            case .overlap: "Claude quoted passages that overlap in the skill."
            case .header: "Claude tried to change the skill’s header."
            case .unchanged: "The skill text didn’t change."
            case .invalid: "Claude’s reply couldn’t be read as a skill edit."
            }
        }
    }

    /// The lowercase hex SHA-256 of the text's UTF-8, which binds an Approve request to the recipe it quoted.
    public static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// An applied edit: the new text, and the passage it added with the UTF-16 offset where that passage starts in it.
    public struct Applied: Equatable, Sendable {
        public let text: String
        public let passage: String?
        public let offset: Int?
    }

    public static func apply(_ edit: JSONValue, to text: String) throws(Failure) -> String { try applied(edit, to: text).text }

    /// What an edit does to a recipe, to read or copy when the edit itself can't be saved: the text it puts in, and the
    /// passages it takes out with nothing in their place.
    public struct Preview: Equatable, Sendable {
        public let added: String
        public let removed: String
    }

    public static func preview(_ edit: JSONValue) -> Preview {
        func blank(_ text: String?) -> Bool { text?.allSatisfy(\.isWhitespace) != false }
        func lines(_ texts: [String?]) -> String { texts.filter { !blank($0) }.compactMap { $0 }.joined(separator: "\n") }
        let replaced = edit[ai: "replace"].aiArray
        return Preview(added: lines(replaced.map { $0[ai: "new"].aiString } + [edit[ai: "append"].aiString]),
                       removed: lines(replaced.filter { blank($0[ai: "new"].aiString) }.map { $0[ai: "old"].aiString }))
    }

    /// The passage an edit adds is its appended line, or else its last replacement's new text, trimmed.
    public static func applied(_ edit: JSONValue, to text: String) throws(Failure) -> Applied {
        guard let fields = edit.aiObject, Set(fields.keys) == ["replace", "append"],
              case .array(let items)? = fields["replace"], items.count <= maxPassages else { throw .invalid }
        let append: String?
        switch fields["append"] {
        case .null?: append = nil
        case .string(let line)?: append = line
        default: throw .invalid
        }
        var passages: [(old: String, new: String)] = []
        for item in items {
            guard let pair = item.aiObject, Set(pair.keys) == ["old", "new"],
                  let old = pair["old"]?.aiString, let new = pair["new"]?.aiString else { throw .invalid }
            passages.append((old, new))
        }
        // Every quote is checked against the recipe Claude was given before anything is replaced. Offsets are UTF-16 code
        // units and matches are ordinal, as on Windows, so a duplicate inside one grapheme is still found.
        let units = Array(text.utf16)
        let header = headerEnd(text).utf16Offset(in: text)
        var found: [(range: Range<Int>, new: String)] = []
        for passage in passages {
            let old = Array(passage.old.utf16)
            guard let start = find(old, in: units) else { throw .noMatch }
            if find(old, in: units, from: start + 1) != nil { throw .ambiguous }
            let range = start..<start + old.count
            if start < header { throw .header }
            if found.contains(where: { $0.range.overlaps(range) }) { throw .overlap }
            found.append((range, passage.new))
        }
        var edited: [UInt16] = []
        var cursor = 0
        var lastStart: Int?
        for (index, passage) in found.enumerated().sorted(by: { $0.element.range.lowerBound < $1.element.range.lowerBound }) {
            edited += units[cursor..<passage.range.lowerBound]
            if index == found.count - 1 { lastStart = edited.count }
            edited += passage.new.utf16
            cursor = passage.range.upperBound
        }
        edited += units[cursor...]
        var result = String(decoding: edited, as: UTF16.self)
        var passage: String?
        var offset: Int?
        if let lastStart, let new = found.last?.new {
            let trimmed = new.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let lead = find(Array(trimmed.utf16), in: Array(new.utf16)) {
                passage = trimmed
                offset = lastStart + lead
            }
        }
        if let line = append?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty {
            // A line feed by code unit, as on Windows: a CRLF ending is already a line end.
            if let last = result.utf16.last, last != 0x0A { result += "\n" }
            passage = line
            offset = result.utf16.count
            result += line + "\n"
        }
        guard result != text else { throw .unchanged }
        return Applied(text: result, passage: passage, offset: offset)
    }

    /// The UTF-16 offset of the first exact (ordinal) match of `needle` at or after `from`, as .NET's ordinal IndexOf.
    static func find(_ needle: [UInt16], in units: [UInt16], from: Int = 0) -> Int? {
        guard let first = needle.first, from >= 0, units.count - needle.count >= from else { return nil }
        return (from...(units.count - needle.count)).first { start in
            units[start] == first && units[start..<start + needle.count].elementsEqual(needle)
        }
    }

    /// Where the `---` header ends, including its closing line; the start when the text has no header.
    /// The same parser `SkillLibrary` reads the header with, so CR, LF and CRLF are alike.
    static func headerEnd(_ text: String) -> String.Index { SkillLibrary.header(text).end }
}
