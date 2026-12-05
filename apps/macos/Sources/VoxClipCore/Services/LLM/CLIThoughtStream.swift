import Foundation

struct CLIThoughtStream {
    let connector: ConnectorID

    init(connector: ConnectorID) { self.connector = connector }

    func consume(_ line: Data) -> String? {
        guard let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        if connector == .codex {
            guard event["type"] as? String == "item.completed",
                  let item = event["item"] as? [String: Any],
                  item["type"] as? String == "reasoning",
                  let text = item["text"] as? String else { return nil }
            return Self.visibleThought(text)
        }
        guard event["type"] as? String == "assistant",
              event["parent_tool_use_id"] == nil || event["parent_tool_use_id"] is NSNull,
              let message = event["message"] as? [String: Any],
              let blocks = message["content"] as? [[String: Any]] else { return nil }
        for block in blocks.reversed() where block["type"] as? String == "thinking" {
            if let text = block["thinking"] as? String, let thought = Self.visibleThought(text) { return thought }
        }
        return nil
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
