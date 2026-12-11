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
    /// A mark's frame as local seconds on `recordingKey`'s recording. With the source-space `shape`, this is the whole mark;
    /// `seconds` is only where that frame sits on the clip clock, refreshed by `resolvingMark(in:)`.
    public private(set) var sourceSeconds: Double?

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
            var result = self
            result.seconds = min(duration, max(0, seconds))
            return result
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

extension AgentAim {
    /// A mark drawn at `seconds` on `clipId`'s clock, recorded as one source frame: the recording, its local time and the
    /// source-space `shape` (ADR-R48). Nil when that moment has no source frame.
    public static func mark(_ clipId: String?, seconds: Double, shape: FrameMark, project: Project) -> Self? {
        guard seconds.isFinite, let timeline = timeline(project, clipID: clipId),
              let local = ProjectClock.build(project).localTime(timeline.sourceTime(seconds)) else { return nil }
        var aim = mark(clipId, seconds: seconds, shape: shape)
        aim.recordingKey = local.key
        aim.sourceSeconds = local.localSeconds
        return aim.resolvingMark(in: project)
    }

    /// The mark with `seconds` moved to where its source frame now sits on the aimed clip's clock, or nil when a trim or
    /// delete cut that frame from the clip (or the mark has no source frame).
    public func resolvingMark(in project: Project) -> Self? {
        guard kind == .mark, let recordingKey, let sourceSeconds, shape?.region != nil,
              let timeline = Self.timeline(project, clipID: clipId),
              let clock = ProjectClock.build(project).clockTime(key: recordingKey, localSeconds: sourceSeconds) else { return nil }
        let edited = timeline.mapTime(clock)
        // A cut frame maps to the nearest kept time, which maps back to a different source frame.
        guard abs(timeline.sourceTime(edited) - clock) < Self.markFrameTolerance else { return nil }
        var result = self
        result.seconds = edited
        return result
    }

    /// Where a mark's source frame sits on its clip now (ADR-R48).
    public struct FrameTime: Sendable, Equatable {
        /// On the clip clock, through the clip's edit plan: the time the label says.
        public let edited: Double
        /// After the clip's speed and speed ramps: where the viewer's composition shows the frame and a still is taken.
        public let rendered: Double
    }

    /// The mark's source frame mapped through its clip's edit plan and speed; nil when a trim or delete cut the frame, or the
    /// mark has none. Both the recaptured picture and its time label come from this.
    public func markFrameTime(in project: Project) -> FrameTime? {
        guard let edited = resolvingMark(in: project)?.seconds, let timeline = Self.timeline(project, clipID: clipId) else { return nil }
        let speed = ClipControlsProject.controls(for: clipId, in: project)?.speed ?? 1
        let timing = ClipSpeedTiming(speed: speed, timeline: timeline, effects: ClipEffects.rendered(in: project, clipID: clipId))
        return .init(edited: edited, rendered: timing.rendered(edited))
    }

    /// The same marked frame and shape, wherever it now sits on the clip clock.
    public func isSameMark(_ other: AgentAim?) -> Bool {
        guard let other, kind == .mark, other.kind == .mark else { return false }
        return clipId == other.clipId && recordingKey == other.recordingKey && sourceSeconds == other.sourceSeconds && shape == other.shape
    }

    static let markFrameTolerance = 0.002

    /// The aimed clip's timeline, or the project's with no clip; nil when the clip is gone.
    static func timeline(_ project: Project, clipID: String?) -> RenderTimeline? {
        if let clipID, !project.edits.clips.contains(where: { $0.id == clipID }) { return nil }
        return try? RenderCallerInputs.timeline(project: project, clipID: clipID)
    }
}
