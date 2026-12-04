public struct ClipListenThroughVerdict: Codable, Sendable, Equatable {
    public enum NotChecked: String, Codable, Sendable {
        case unavailable, metered
    }

    public let holdsTogether: Bool
    public let reason: String?
    public let notChecked: NotChecked?

    public init(holdsTogether: Bool, reason: String?) {
        self.holdsTogether = holdsTogether
        self.reason = reason
        notChecked = nil
    }

    public init(notChecked: NotChecked) {
        holdsTogether = false
        reason = nil
        self.notChecked = notChecked
    }

    public var hasProblems: Bool { !holdsTogether && notChecked == nil }
    public var label: String {
        switch notChecked {
        case .unavailable: "Check unavailable"
        case .metered: "Not checked: the connector is billed per request"
        case nil: holdsTogether ? "Holds together" : "Doesn’t hold together: \(reason ?? "Check the transitions.")"
        }
    }
}

extension Project {
    package mutating func clearListenThroughAfterVoiceEdit(from previous: Project) {
        guard voiceLab.segments != previous.voiceLab.segments,
              let words = ProjectClock.build(self).transcript?.words else { return }
        for (index, clip) in edits.clips.enumerated() where clip.listenThrough != nil {
            let parts = StoryClips.times(clip, words: words)
            func rewrites(_ project: Project) -> [(Double, Double, String)] {
                project.voiceLab.segments.compactMap { segment in
                    guard segment.enabled, let text = segment.text, text.original != text.new,
                          parts.contains(where: { $0.start < segment.replace.end && segment.replace.start < $0.end }) else { return nil }
                    return (segment.replace.start, segment.replace.end, text.new)
                }.sorted { $0.0 < $1.0 }
            }
            if !rewrites(previous).elementsEqual(rewrites(self), by: ==) { edits.clips[index].listenThrough = nil }
        }
    }
}
