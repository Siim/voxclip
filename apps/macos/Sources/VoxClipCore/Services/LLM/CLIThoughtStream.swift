import Foundation

struct CLIThoughtStream {
    let connector: ConnectorID
    private var partial = ""
    private var thinkingIndex: Int?

    init(connector: ConnectorID) { self.connector = connector }

    mutating func consume(_ line: Data) -> String? {
        guard let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        if connector == .codex {
            guard ["item.updated", "item.completed"].contains(event["type"] as? String),
                  let item = event["item"] as? [String: Any],
                  item["type"] as? String == "reasoning" || (item["type"] as? String == "agent_message" && item["phase"] as? String == "commentary"),
                  let text = item["text"] as? String else { return nil }
            return Self.visibleThought(text)
        }
        guard event["type"] as? String == "stream_event", event["parent_tool_use_id"] as? String == nil,
              let message = event["event"] as? [String: Any] else { return nil }
        let index = message["index"] as? Int
        switch message["type"] as? String {
        case "content_block_start":
            let block = message["content_block"] as? [String: Any]
            thinkingIndex = block?["type"] as? String == "thinking" ? index : nil
            partial = thinkingIndex == nil ? "" : block?["thinking"] as? String ?? ""
            return thinkingIndex == nil ? nil : Self.visibleThought(partial)
        case "content_block_stop":
            if thinkingIndex == index { thinkingIndex = nil }
            return nil
        case "content_block_delta":
            guard let index, index == thinkingIndex, let delta = message["delta"] as? [String: Any],
                  delta["type"] as? String == "thinking_delta", let text = delta["thinking"] as? String,
                  partial.utf8.count + text.utf8.count <= 4_096 else { thinkingIndex = nil; return nil }
            partial += text
            return Self.visibleThought(partial)
        default: return nil
        }
    }

    private static let keyPrefix = #"(?i)\b(?:sk[-_]|xai-|gh[pousr]_|github_pat_|AIza)[A-Za-z0-9_-]*"#

    private static func visibleThought(_ text: String) -> String? {
        let visible = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !visible.isEmpty, visible.utf8.count <= 4_096, !visible.hasPrefix("["),
              !visible.contains("{"), !visible.contains("}"), !visible.contains("```"),
              (try? JSONSerialization.jsonObject(with: Data(visible.utf8), options: .fragmentsAllowed)) == nil else { return nil }
        let safe = Redactor().redact(visible).replacingOccurrences(of: keyPrefix, with: "[REDACTED]", options: .regularExpression)
        return String(safe.prefix(600))
    }
}
