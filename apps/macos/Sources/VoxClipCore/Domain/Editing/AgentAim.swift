import Foundation

public struct AgentAim: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case clip, moment, range, words, change }

    public private(set) var kind: Kind
    public private(set) var clipId: String?
    public private(set) var seconds: Double?
    public private(set) var start: Double?
    public private(set) var end: Double?
    public private(set) var recordingKey: String?
    public private(set) var wordIds: [String]?
    public private(set) var turnId: String?
    public private(set) var changeId: String?

    public static func clip(_ id: String?) -> Self { .init(kind: .clip, clipId: id) }
    public static func moment(_ id: String, seconds: Double) -> Self { .init(kind: .moment, clipId: id, seconds: seconds) }
    public static func range(_ id: String, start: Double, end: Double) -> Self { .init(kind: .range, clipId: id, start: start, end: end) }
    public static func words(_ key: String, ids: [String]) -> Self { .init(kind: .words, recordingKey: key, wordIds: ids) }
    public static func change(_ turn: String, change: String) -> Self { .init(kind: .change, turnId: turn, changeId: change) }

    public static func time(_ seconds: Double) -> String {
        let whole = Int(min(Double(Int32.max), max(0, seconds.isFinite ? seconds : 0)))
        return "\(whole / 60):\(String(format: "%02d", whole % 60))"
    }

    public static func span(_ start: Double, _ end: Double) -> String { "\(time(start))–\(time(end))" }
}
