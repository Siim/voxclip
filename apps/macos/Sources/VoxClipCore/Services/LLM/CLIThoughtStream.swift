import Foundation

struct CLIThoughtStream {
    let connector: ConnectorID
    private var partial = ""
    private var structured = false

    init(connector: ConnectorID) { self.connector = connector }

    mutating func consume(_ line: Data) -> String? {
        guard let event = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
        if connector == .codex {
            guard ["item.updated", "item.completed"].contains(event["type"] as? String),
                  let item = event["item"] as? [String: Any],
                  item["type"] as? String == "reasoning" || (item["type"] as? String == "agent_message" && item["phase"] as? String == "commentary"),
                  let text = item["text"] as? String else { return nil }
            return text
        }
        guard event["type"] as? String == "stream_event", event["parent_tool_use_id"] as? String == nil,
              let message = event["event"] as? [String: Any] else { return nil }
        if message["type"] as? String == "content_block_start" { partial = ""; structured = false }
        guard let delta = message["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
              let text = delta["text"] as? String, !structured, partial.count < 600 else { return nil }
        partial = String((partial + text).prefix(600))
        let visible = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        structured = visible.hasPrefix("{") || visible.hasPrefix("[") || visible.hasPrefix("```")
        return structured || visible.isEmpty ? nil : visible
    }
}
