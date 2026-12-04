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
