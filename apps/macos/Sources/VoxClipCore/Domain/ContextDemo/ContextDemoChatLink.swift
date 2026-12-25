import Foundation

/// What the chat's **Open Context Demo** link fills in (spec/agent-chat-proposals.md, "Open Context Demo"): a web address only
/// when the creator wrote it, and a time range the chat gives on the open clip's clock, which the panel uses on the full edited
/// narration.
public enum ContextDemoChatLink {
    /// The longest range a link may fill in: the panel's longest capture.
    public static let maximumSeconds: Double = 30

    /// Whether `address` is one the creator typed or pasted in one of `messages`, character for character. Surrounding
    /// punctuation is not part of it (“see https://example.com/chart.” counts for https://example.com/chart), and a link may
    /// add the https:// or http:// the creator left off. An address from the transcript, a page, a skill or the model is not
    /// in the creator's messages, so it never counts.
    public static func isCreators(_ address: String, in messages: [String]) -> Bool {
        guard !address.isEmpty else { return false }
        let bare = ["https://", "http://"].first { address.lowercased().hasPrefix($0) }.map { String(address.dropFirst($0.count)) }
        let leading = CharacterSet(charactersIn: "([{<\"'“‘«")
        let trailing = CharacterSet(charactersIn: ".,;:!?)]}>\"'”’»")
        for message in messages {
            for word in message.split(whereSeparator: { $0.isWhitespace }) {
                var token = Substring(word)
                while let first = token.unicodeScalars.first, leading.contains(first) { token = token.dropFirst() }
                while let last = token.unicodeScalars.last, trailing.contains(last) { token = token.dropLast() }
                if token == address || (bare.map { !$0.isEmpty && token == $0 } ?? false) { return true }
            }
        }
        return false
    }

    /// The range `start`..`end` seconds on a clip's edited clock (the full take's with no clip) as a position and length on the
    /// full edited narration: each end goes through source time, as the panel maps the clip-local playhead. A length the
    /// mapping can't give (the range crosses a reordered part) stays the clip's.
    public static func narrationRange(project: Project, clipID: String?, start: Double, end: Double) throws -> (position: Double, length: Double) {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { throw ContextDemoError.invalidPlacement }
        let scoped = try RenderCallerInputs.timeline(project: project, clipID: clipID)
        let full = try RenderCallerInputs.timeline(project: project)
        func narration(_ seconds: Double) -> Double {
            min(full.duration, max(0, full.mapTime(scoped.sourceTime(min(seconds, scoped.duration)))))
        }
        let position = narration(start), mappedEnd = narration(end)
        let length = mappedEnd > position ? mappedEnd - position : min(end, scoped.duration) - min(start, scoped.duration)
        guard length > 0 else { throw ContextDemoError.invalidPlacement }
        return (position, min(length, maximumSeconds))
    }
}
