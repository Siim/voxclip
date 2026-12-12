import Foundation

/// The timeline's graphics, media-free (issue #136, doc/design.md §5.2), from the shared vectors in
/// shared/fixtures/timeline-graphics that the C# `TimelineGraphics` reads too. Lanes: CC (the words),
/// V1 (the parts) and A1 (the voice) by default; All tracks brings the rest back at full height. A join
/// steps its voice edge by the audio offset and ramps a picture transition over its duration, centred
/// on the edit. A closed cut is a seam that says what it removed; a removed take range is hatched.
public enum TimelineGraphics {
    /// The lanes at full height until All tracks: the words, the parts and the voice.
    public static let defaultLanes: [TimelineItemLane] = [.captions, .video, .voice]
    /// The smallest hit area for a join or a seam on the Mac, in points (Windows: 32 epx).
    public static let minimumHitTarget = 24.0

    /// The lanes drawn as a sliver: none with All tracks, else every lane but the defaults and `keep`
    /// (a lane holding the selected item or a proposal). A sliver keeps its items and editing.
    public static func collapsedLanes(allTracks: Bool, keep: Set<TimelineItemLane>) -> Set<TimelineItemLane> {
        guard !allTracks else { return [] }
        return Set(TimelineItemLane.allCases).subtracting(defaultLanes).subtracting(keep)
    }

    /// A hit span around `centre`: `extent` wide, and never narrower than `minimumHitTarget`.
    public static func hitSpan(centre: Double, extent: Double) -> ClosedRange<Double> {
        let half = max(extent, minimumHitTarget) / 2
        return (centre - half)...(centre + half)
    }

    /// The closed cuts on Edited: each seam where the take does not continue, except a story part's
    /// start (a join) and a change of recording, with the take time it removed.
    public static func closedCuts(_ pieces: TimelinePieces) -> [TimelineCutSeam] {
        pieces.pieces.indices.compactMap { index in
            guard pieces.isSeam(at: index), !pieces.isPartSeam(at: index), !pieces.isRecordingSeam(at: index) else { return nil }
            let removed = abs(pieces.pieces[index].source.lowerBound - pieces.pieces[index - 1].source.upperBound)
            return TimelineCutSeam(time: pieces.pieces[index].edited.lowerBound, removedSeconds: removed)
        }
    }

    /// The lane spans of removed take ranges at a zoom: clipped to the lane's `width`, and left out
    /// under half a point.
    public static func hatchSpans(_ removed: [Range<Double>], origin: Double, pointsPerSecond: Double, width: Double) -> [ClosedRange<Double>] {
        removed.compactMap { range in
            let lower = max(0, (range.lowerBound - origin) * pointsPerSecond)
            let upper = min(width, (range.upperBound - origin) * pointsPerSecond)
            return upper - lower >= 0.5 ? lower...upper : nil
        }
    }

    /// Seconds in tabular form: hundredths, with one decimal kept ("0.4 s", "0.25 s", "1.0 s").
    public static func seconds(_ value: Double) -> String {
        var text = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), abs(value))
        if text.hasSuffix("0") { text.removeLast() }
        return "\(text) s"
    }
}

/// A closed cut's seam on Edited: where it is and how much take it removed.
public struct TimelineCutSeam: Equatable, Sendable {
    public let time: Double
    public let removedSeconds: Double
    public init(time: Double, removedSeconds: Double) {
        self.time = time
        self.removedSeconds = removedSeconds
    }
    /// "Cut, 1.2 s removed".
    public var accessibilityLabel: String { "Cut, \(TimelineGraphics.seconds(removedSeconds)) removed" }
}

/// One join's silhouette: the picture edit into part `position` (0-based, from 1), the voice edge the
/// audio offset moves (J: earlier, L: later), and a picture transition's ramps centred on the edit.
public struct TimelineJoinGraphic: Equatable, Sendable {
    public let position: Int
    public let pictureTime: Double
    public let transition: JoinTransition
    /// The transition's length in seconds, 0 for a cut.
    public let transitionSeconds: Double
    /// Negative: the incoming voice starts early (J); positive: the outgoing voice runs on (L).
    public let audioOffset: Double

    public init(part: ClipPart, position: Int, at time: Double) {
        self.position = position
        pictureTime = time
        transition = part.transition ?? .cut
        transitionSeconds = transition == .cut ? 0 : part.transitionSeconds ?? 0.4
        audioOffset = part.audioOffsetSeconds ?? 0
    }

    /// Where the voice changes parts: the edit moved by the audio offset.
    public var voiceTime: Double { pictureTime + audioOffset }
    /// The transition's span, centred on the edit, or nil for a cut.
    public var ramp: ClosedRange<Double>? {
        transition == .cut ? nil : (pictureTime - transitionSeconds / 2)...(pictureTime + transitionSeconds / 2)
    }

    /// The edit, the voice edge and the ramp in lane points at a zoom.
    public func xs(origin: Double, pointsPerSecond: Double) -> (picture: Double, voice: Double, ramp: ClosedRange<Double>?) {
        func x(_ time: Double) -> Double { (time - origin) * pointsPerSecond }
        return (x(pictureTime), x(voiceTime), ramp.map { x($0.lowerBound)...x($0.upperBound) })
    }

    private var pictureName: String? {
        switch transition {
        case .cut: nil
        case .dissolve: "Dissolve"
        case .dipBlack: "Dip to black"
        case .dipWhite: "Dip to white"
        case .push: "Push"
        case .whip: "Whip"
        }
    }

    /// The join row's text: "J · 0.4 s", "Dissolve · 0.5 s", both with a comma, or "Cut".
    public var label: String {
        var parts: [String] = []
        if let pictureName { parts.append("\(pictureName) · \(TimelineGraphics.seconds(transitionSeconds))") }
        if audioOffset != 0 { parts.append("\(audioOffset < 0 ? "J" : "L") · \(TimelineGraphics.seconds(audioOffset))") }
        return parts.isEmpty ? "Cut" : parts.joined(separator: ", ")
    }

    /// What VoiceOver reads: "J-cut, voice leads by 0.4 s into Part 2".
    public var accessibilityLabel: String {
        var parts: [String] = []
        if let pictureName { parts.append("\(pictureName), \(TimelineGraphics.seconds(transitionSeconds))") }
        if audioOffset < 0 { parts.append("J-cut, voice leads by \(TimelineGraphics.seconds(audioOffset))") }
        if audioOffset > 0 { parts.append("L-cut, voice trails by \(TimelineGraphics.seconds(audioOffset))") }
        let into = "into Part \(position + 1)"
        return parts.isEmpty ? "Cut \(into)" : "\(parts.joined(separator: ", ")) \(into)"
    }
}
