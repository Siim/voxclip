import Foundation

struct CLIThoughtStream {
    let connector: ConnectorID
    private var partialIndex: Int?
    private var partialText: String? = ""

    init(connector: ConnectorID) { self.connector = connector }

    mutating func consume(_ line: Data) -> String? {
        guard let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        if connector == .codex {
            guard event["type"] as? String == "item.completed",
                  let item = event["item"] as? [String: Any],
                  item["type"] as? String == "reasoning",
                  let text = item["text"] as? String else { return nil }
            return Self.visibleThought(text)
        }
        guard event["parent_tool_use_id"] == nil || event["parent_tool_use_id"] is NSNull else { return nil }
        if event["type"] as? String == "stream_event", let partial = event["event"] as? [String: Any] {
            return consumePartial(partial)
        }
        guard event["type"] as? String == "assistant",
              let message = event["message"] as? [String: Any],
              let blocks = message["content"] as? [[String: Any]] else { return nil }
        for block in blocks.reversed() where block["type"] as? String == "thinking" {
            if let text = block["thinking"] as? String, let thought = Self.visibleThought(text) { return thought }
        }
        return nil
    }

    private mutating func consumePartial(_ event: [String: Any]) -> String? {
        let type = event["type"] as? String
        if type == "message_start" { partialIndex = nil }
        guard type == "content_block_delta", let index = event["index"] as? Int,
              let delta = event["delta"] as? [String: Any] else { return nil }
        let fragment: String?
        switch delta["type"] as? String {
        case "thinking_delta": fragment = delta["thinking"] as? String
        case "text_delta": fragment = delta["text"] as? String
        default: return nil
        }
        if partialIndex != index { partialIndex = index; partialText = "" }
        guard let fragment, let partialText else { return nil }
        guard partialText.utf8.count + fragment.utf8.count <= 4_096 else { self.partialText = nil; return nil }
        let combined = partialText + fragment
        self.partialText = combined
        return Self.visibleThought(combined)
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
