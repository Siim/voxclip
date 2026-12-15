import Foundation

/// How the chat names a new turn (r25 E7). A row ID names one request for good: `t<N>-<8 hex>`, where `N` keeps IDs readable
/// and in order and the random part keeps two versions of a document from giving one ID to different requests, as plain
/// `t<N>` IDs did once numbering restarted after a reopen. The project wire allows any non-empty string, so older projects'
/// plain `t<N>` IDs ("legacy") stay as they are.
public struct AgentTurnIDs: Sendable {
    private let suffix: @Sendable () -> String

    public init(suffix: @escaping @Sendable () -> String) { self.suffix = suffix }

    /// The app's: `t<N>-<8 hex>`.
    public static let unique = AgentTurnIDs { "-" + String(format: "%08x", UInt32.random(in: .min ... .max)) }
    /// Plain `t<N>`, which tests read.
    public static let sequential = AgentTurnIDs { "" }
    /// A test process gets sequential IDs; the app unique ones.
    public static var standard: AgentTurnIDs { TestProcess.isRunning ? .sequential : .unique }

    func make(_ ordinal: Int) -> String { "t\(ordinal)" + suffix() }

    /// The number in `id`, `t<N>` or `t<N>-…`, if it has one.
    static func ordinal(of id: String) -> Int? { Int(id.dropFirst().prefix { $0 != "-" }) }

    /// Whether `id` is a plain `t<N>` ID, which can repeat across a document's versions.
    public static func isLegacy(_ id: String) -> Bool {
        id.count > 1 && id.first == "t" && id.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
    }
}
