import Foundation

/// Whether a request built while the project may be changing goes out (#112, Q6): the one decision every chat build loop
/// uses. Windows decides with the same rule, and the shared vector `fixtures/agent-chat/stale-build.json` covers both.
public enum AgentStaleBuild {
    /// The most builds one request gets; the change on the last of them refuses it.
    public static let maxBuilds = 4

    /// What one build saw: its number, and the project revision when the build started and when it finished. When the
    /// hand-off to the connector found the project moved after the build, `dispatched` is the revision then.
    public struct Attempt: Equatable, Sendable {
        public var number: Int
        public var before: UInt64
        public var built: UInt64
        public var dispatched: UInt64?

        public init(number: Int, before: UInt64, built: UInt64, dispatched: UInt64? = nil) {
            self.number = number
            self.before = before
            self.built = built
            self.dispatched = dispatched
        }
    }

    public enum Decision: String, Sendable { case send, rebuild, refuse }

    /// The decision after the last attempt.
    public static func decide(_ attempts: [Attempt]) -> Decision {
        guard let last = attempts.last else { return .rebuild }
        if last.before == last.built && (last.dispatched ?? last.built) == last.built { return .send }
        return last.number >= maxBuilds ? .refuse : .rebuild
    }
}
