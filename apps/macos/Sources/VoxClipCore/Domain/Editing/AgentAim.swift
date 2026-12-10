import Foundation

public struct AgentAim: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case clip, moment, range, words, change, mark }

    public private(set) var kind: Kind
    public private(set) var clipId: String?
    public private(set) var seconds: Double?
    public private(set) var start: Double?
    public private(set) var end: Double?
    public private(set) var recordingKey: String?
    public private(set) var wordIds: [String]?
    public private(set) var turnId: String?
    public private(set) var changeId: String?
    public private(set) var shape: FrameMark?

    public static func clip(_ id: String?) -> Self { .init(kind: .clip, clipId: id) }
    public static func moment(_ id: String?, seconds: Double) -> Self { .init(kind: .moment, clipId: id, seconds: seconds) }
    public static func range(_ id: String?, start: Double, end: Double) -> Self { .init(kind: .range, clipId: id, start: start, end: end) }
    public static func words(_ key: String, ids: [String]) -> Self { .init(kind: .words, recordingKey: key, wordIds: ids) }
    public static func change(_ turn: String, change: String) -> Self { .init(kind: .change, turnId: turn, changeId: change) }
    public static func mark(_ id: String?, seconds: Double, shape: FrameMark) -> Self {
        .init(kind: .mark, clipId: id, seconds: seconds, shape: shape)
    }

    public static func time(_ seconds: Double) -> String {
        let whole = Int(min(Double(Int32.max), max(0, seconds.isFinite ? seconds : 0)))
        return "\(whole / 60):\(String(format: "%02d", whole % 60))"
    }

    public static func span(_ start: Double, _ end: Double) -> String { "\(time(start))–\(time(end))" }

    public func normalized(duration: Double, frameRate: Double, sampleRate: Double = 48_000) -> Self? {
        switch kind {
        case .clip: return self
        case .moment:
            guard let seconds, seconds.isFinite, duration.isFinite, duration >= 0 else { return nil }
            return .moment(clipId, seconds: min(duration, max(0, seconds)))
        case .mark:
            guard let seconds, seconds.isFinite, duration.isFinite, duration > 0, let shape, shape.region != nil else { return nil }
            return .mark(clipId, seconds: min(duration, max(0, seconds)), shape: shape)
        case .range:
            guard let start, let end, start.isFinite, end.isFinite, duration.isFinite, duration >= 0,
                  frameRate.isFinite, frameRate > 0, sampleRate.isFinite, sampleRate > 0 else { return nil }
            let lower = min(duration, max(0, start))
            let upper = min(duration, max(0, end))
            guard upper > lower, upper - lower + 1 / sampleRate >= 1 / frameRate else { return nil }
            return .range(clipId, start: lower, end: upper)
        case .words:
            guard let recordingKey, !recordingKey.isEmpty, let wordIds, !wordIds.isEmpty,
                  wordIds.allSatisfy({ !$0.isEmpty }), Set(wordIds).count == wordIds.count else { return nil }
            return self
        case .change:
            guard let turnId, !turnId.isEmpty, let changeId, !changeId.isEmpty else { return nil }
            return self
        }
    }

    public func label(clip: String? = nil, words: String = "", change: String? = nil) -> String? {
        switch kind {
        case .clip: return nil
        case .moment: return "\(Self.time(seconds ?? 0)) · paused"
        case .mark: return "Mark at \(Self.time(seconds ?? 0)) · \(clip ?? "Project")"
        case .range: return "\(Self.span(start ?? 0, end ?? 0)) · \(clip ?? "Project")"
        case .words:
            let prefix = String(words.prefix(21))
            let quote = words.count <= 22 ? words : (prefix.lastIndex(of: " ").map { String(prefix[..<$0]) } ?? prefix) + "…"
            let count = wordIds?.count ?? 0
            return "“\(quote)” · \(count) \(count == 1 ? "word" : "words")"
        case .change: return change ?? "Change"
        }
    }
}
