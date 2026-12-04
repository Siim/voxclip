public struct ClipListenThroughVerdict: Codable, Sendable, Equatable {
    public let holdsTogether: Bool
    public let reason: String?

    public init(holdsTogether: Bool, reason: String?) {
        self.holdsTogether = holdsTogether
        self.reason = reason
    }

    public var label: String { holdsTogether ? "Holds together" : "Doesn’t hold together: \(reason ?? "Check the transitions.")" }
}
