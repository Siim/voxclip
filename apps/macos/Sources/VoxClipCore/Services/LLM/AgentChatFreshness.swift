import CryptoKit
import Foundation

/// What a turn paused on a question parked over: a hash of the whole project as the save writes it (#114 round 7). Any
/// change anywhere starts the answer again. Only the paused turn's own record is left out, because its question, answer and
/// state change when the creator answers; its rows, events, offers and Keep mark stay in, so a decision on them counts.
/// The stamps every save writes are left out too. Windows hashes the same canonical text, so both apps agree on what
/// changed (shared/fixtures/agent-chat/freshness-cases.json).
enum ProjectFreshness {
    /// Top-level members every save stamps: when and by which app, never what the project holds.
    static let saveStamps: Set<String> = ["modifiedAt", "savedBy"]
    /// What stays of the paused turn: the decisions the creator can make on it while it waits.
    static let pausedTurnKeeps: Set<String> = ["id", "changes", "events", "offers", "wasKept"]
    /// Arrays that hold a set: their order never changes the project.
    static let unordered: Set<[String]> = [["edits", "cutWordIds"], ["edits", "cutPauseIds"], ["edits", "keptPauseIds"]]

    /// The hex SHA-256 of the canonical text, or nil when the project can't be written (then any answer starts again).
    static func digest(_ project: Project, excludingTurn turnID: String?) -> String? {
        guard let text = canonicalText(project, excludingTurn: turnID) else { return nil }
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The saved bytes read back as JSON and written again canonically: members sorted by their UTF-8 bytes, null and empty
    /// members left out, set-like arrays sorted, numbers in one shortest form, and the paused turn cut to its decisions.
    static func canonicalText(_ project: Project, excludingTurn turnID: String?) -> String? {
        guard let data = try? JSONProjectStore.encodeForSave(project),
              let value = try? ProjectJSON.decoder().decode(JSONValue.self, from: data) else { return nil }
        return canonical(value, path: [], turnID: turnID) ?? "{}"
    }

    /// Nil stands for an absent member: null, an empty array or an empty object.
    private static func canonical(_ value: JSONValue, path: [String], turnID: String?) -> String? {
        switch value {
        case .null: return nil
        case .bool(let flag): return flag ? "true" : "false"
        case .number(let number): return canonicalNumber(number)
        case .string(let text): return quoted(text)
        case .array(var items):
            if path == ["agentThread", "turns"], let turnID {
                items = items.map { (item: JSONValue) -> JSONValue in
                    guard case .object(let turn) = item, case .string(turnID)? = turn["id"] else { return item }
                    let kept: [String: JSONValue] = turn.filter { pausedTurnKeeps.contains($0.key) }
                    return .object(kept)
                }
            }
            var parts: [String] = items.map { canonical($0, path: path, turnID: turnID) ?? "null" }
            if unordered.contains(path) { parts.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) } }
            return parts.isEmpty ? nil : "[" + parts.joined(separator: ",") + "]"
        case .object(let members):
            var parts: [(key: String, text: String)] = []
            for (key, member) in members where !(path.isEmpty && saveStamps.contains(key)) {
                guard let text = canonical(member, path: path + [key], turnID: turnID) else { continue }
                parts.append((key, quoted(key) + ":" + text))
            }
            parts.sort { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
            return parts.isEmpty ? nil : "{" + parts.map(\.text).joined(separator: ",") + "}"
        }
    }

    private static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            default:
                if scalar.value < 0x20 { out += "\\" + "u" + String(format: "%04x", scalar.value) }
                else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }

    /// Whole numbers below 10^15 as integers; anything else as its shortest round-trip digits, `d.ddde<exponent>`.
    static func canonicalNumber(_ value: Double) -> String {
        if value == 0 { return "0" }
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        var text = "\(value)"
        let negative = text.hasPrefix("-")
        if negative { text.removeFirst() }
        let pieces = text.lowercased().split(separator: "e", maxSplits: 1)
        let mantissa = pieces[0].split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let whole = String(mantissa[0]), fraction = mantissa.count > 1 ? String(mantissa[1]) : ""
        var exponent = (pieces.count > 1 ? Int(pieces[1]) ?? 0 : 0) + whole.count - 1
        var digits = Substring(whole + fraction)
        while digits.first == "0" { digits.removeFirst(); exponent -= 1 }
        while digits.last == "0" { digits.removeLast() }
        // Spelled out step by step: hosted Xcode 26 is slow to type-check long mixed String and Substring expressions.
        var result: String = negative ? "-" : ""
        result += String(digits.prefix(1))
        let tail = String(digits.dropFirst())
        if !tail.isEmpty { result += "." + tail }
        result += "e" + String(exponent)
        return result
    }
}
