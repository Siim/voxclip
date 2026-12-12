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
    /// Seams closer than this to the last one drawn are left out (design §5.2): a seam covers 4 points (its coral and
    /// an edge each side), so each keeps a point of lane beside it.
    public static let seamSpacing = 5.0
    /// Join controls on one line of the join row keep this much lane between them.
    public static let joinGap = 2.0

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

    /// The joins the edit plays (G11): one into each kept part that directly follows the kept part before it, at
    /// where its picture starts. `kept` lists the parts with something kept, in play order. A fully removed part
    /// makes no join, and neither does the splice it leaves: the planner plays that as a plain cut.
    public static func joins(parts: [ClipPart], kept: [(position: Int, time: Double)]) -> [TimelineJoinGraphic] {
        zip(kept, kept.dropFirst()).compactMap { previous, next in
            guard next.position == previous.position + 1, parts.indices.contains(next.position) else { return nil }
            return TimelineJoinGraphic(part: parts[next.position], position: next.position, at: next.time)
        }
    }

    /// The closed cuts on Edited: each seam where the take does not continue, except a story part's
    /// start (a join) and a change of recording, with the take time it removed.
    public static func closedCuts(_ pieces: TimelinePieces) -> [TimelineCutSeam] {
        pieces.pieces.indices.compactMap { cut(pieces, at: $0) }
    }

    private static func cut(_ pieces: TimelinePieces, at index: Int) -> TimelineCutSeam? {
        guard pieces.isSeam(at: index), !pieces.isPartSeam(at: index), !pieces.isRecordingSeam(at: index) else { return nil }
        let removed = abs(pieces.pieces[index].source.lowerBound - pieces.pieces[index - 1].source.upperBound)
        return TimelineCutSeam(time: pieces.pieces[index].edited.lowerBound, removedSeconds: removed)
    }

    /// The closed cuts a lane draws and hit-tests at a zoom (G18), in time order: those in view (lane x from 0 to
    /// `width`), each at least `seamSpacing` after the last one drawn. A cut left out is counted on the seam before
    /// it, which names and restores only its own cut. Only the pieces in view are read.
    public static func seamMarks(_ pieces: TimelinePieces, origin: Double, pointsPerSecond: Double, width: Double) -> [TimelineSeamMark] {
        guard pointsPerSecond > 0, width > 0 else { return [] }
        let lower = origin, upper = origin + width / pointsPerSecond
        var marks: [TimelineSeamMark] = []
        for index in pieces.indices(overlapping: lower..<upper, on: .edited) {
            guard let cut = cut(pieces, at: index) else { continue }
            let x = (cut.time - origin) * pointsPerSecond
            guard x >= 0, x <= width else { continue }
            if let last = marks.last, x - last.x < seamSpacing {
                marks[marks.count - 1] = last.hiding()
            } else {
                marks.append(TimelineSeamMark(cut: cut, x: x, hidden: 0))
            }
        }
        return marks
    }

    /// The drawn seam a pointer at lane x `x` restores: the nearest within `reach`, or nil.
    public static func seamMark(near x: Double, in marks: [TimelineSeamMark], reach: Double) -> TimelineSeamMark? {
        marks.filter { abs($0.x - x) <= reach }.min { abs($0.x - x) < abs($1.x - x) }
    }

    /// Removed take ranges less the gaps between recordings (G12): a guard gap holds no take, so nothing in it was
    /// cut. Both in order on the same axis.
    public static func removed(_ ranges: [Range<Double>], excluding gaps: [Range<Double>]) -> [Range<Double>] {
        guard !gaps.isEmpty else { return ranges }
        return ranges.flatMap { range -> [Range<Double>] in
            var pieces: [Range<Double>] = [range]
            for gap in gaps where gap.overlaps(range) {
                pieces = pieces.flatMap { piece -> [Range<Double>] in
                    var rest: [Range<Double>] = []
                    if piece.lowerBound < gap.lowerBound { rest.append(piece.lowerBound..<min(piece.upperBound, gap.lowerBound)) }
                    if gap.upperBound < piece.upperBound { rest.append(max(piece.lowerBound, gap.upperBound)..<piece.upperBound) }
                    return rest
                }
            }
            return pieces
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

    /// Where each join control sits in the join row (G3): centred on its edit, at least `minimumHitTarget` wide and
    /// inside the lane, on the first line where it clears every control already there by `joinGap`. A control that
    /// clears no line with its full text (`width`) tries its short text (`short`, without the incoming part) before
    /// it takes a new line. Controls come in edit order; no two ever overlap.
    public static func joinRow(_ controls: [TimelineJoinControl], laneWidth: Double) -> [TimelineJoinSlot] {
        var ends: [Double] = []
        func span(_ control: TimelineJoinControl, _ extent: Double) -> ClosedRange<Double> {
            let hit = hitSpan(centre: control.centre, extent: extent)
            let length = hit.upperBound - hit.lowerBound
            let left = min(max(0, hit.lowerBound), max(0, laneWidth - length))
            return left...(left + length)
        }
        func line(for span: ClosedRange<Double>) -> Int? { ends.firstIndex { $0 + joinGap <= span.lowerBound } }
        return controls.map { control in
            let full = span(control, control.width)
            let short = span(control, min(control.short, control.width))
            let slot: TimelineJoinSlot
            if let index = line(for: full) {
                slot = TimelineJoinSlot(left: full.lowerBound, width: full.upperBound - full.lowerBound, line: index, short: false)
            } else if control.short < control.width, let index = line(for: short) {
                slot = TimelineJoinSlot(left: short.lowerBound, width: short.upperBound - short.lowerBound, line: index, short: true)
            } else {
                slot = TimelineJoinSlot(left: full.lowerBound, width: full.upperBound - full.lowerBound, line: ends.count, short: false)
            }
            if slot.line == ends.count { ends.append(slot.left + slot.width) } else { ends[slot.line] = slot.left + slot.width }
            return slot
        }
    }

    /// Seconds in tabular form: hundredths, with one decimal kept ("0.4 s", "0.25 s", "1.0 s").
    public static func seconds(_ value: Double) -> String { seconds(value, locale: Locale(identifier: "en_US_POSIX")) }

    /// Seconds in `locale`'s digits: "0.4 s", or "0,4 s" where the decimal mark is a comma.
    public static func seconds(_ value: Double, locale: Locale) -> String {
        let style = FloatingPointFormatStyle<Double>(locale: locale).precision(.fractionLength(1...2)).grouping(.never)
        return "\(abs(value).formatted(style)) s"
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
    public var accessibilityLabel: String { accessibilityLabel(.english) }
    public func accessibilityLabel(_ speech: TimelineSpeech) -> String {
        speech.text(.seam, ["seconds": speech.seconds(removedSeconds)])
    }
}

/// A closed cut a lane draws at a zoom (G18): its cut, its lane x, and how many cuts after it were left out beside it.
/// Its identity is its cut's time, which a redraw keeps.
public struct TimelineSeamMark: Equatable, Sendable {
    public let cut: TimelineCutSeam
    public let x: Double
    public let hidden: Int
    public init(cut: TimelineCutSeam, x: Double, hidden: Int) {
        self.cut = cut
        self.x = x
        self.hidden = hidden
    }
    func hiding() -> TimelineSeamMark { TimelineSeamMark(cut: cut, x: x, hidden: hidden + 1) }
    /// "Cut, 1.2 s removed", and with cuts left out beside it "Cut, 1.2 s removed, 2 more cuts close by".
    public var accessibilityLabel: String { accessibilityLabel(.english) }
    public func accessibilityLabel(_ speech: TimelineSpeech) -> String {
        let seconds = speech.seconds(cut.removedSeconds)
        switch hidden {
        case 0: return speech.text(.seam, ["seconds": seconds])
        case 1: return speech.text(.seamAndOne, ["seconds": seconds])
        default: return speech.text(.seamAndMore, ["seconds": seconds, "count": String(hidden)])
        }
    }
}

/// A join control to place in the join row: its edit's lane x and its width with and without the incoming part.
public struct TimelineJoinControl: Equatable, Sendable {
    public let centre: Double
    public let width: Double
    public let short: Double
    public init(centre: Double, width: Double, short: Double) {
        self.centre = centre
        self.width = width
        self.short = short
    }
}

/// Where a join control sits: its left edge and width in lane points, its line (0 at the top), and whether it shows
/// its short text.
public struct TimelineJoinSlot: Equatable, Sendable {
    public let left: Double
    public let width: Double
    public let line: Int
    public let short: Bool
    public init(left: Double, width: Double, line: Int, short: Bool) {
        self.left = left
        self.width = width
        self.line = line
        self.short = short
    }
}

/// The timeline's spoken and join-row text as whole templates (G10), so a translation can reorder every part of a
/// sentence. Placeholders are `{name}`. `english` gives the shared vectors' canonical text; the apps fill the
/// templates from their localized resources and format seconds in the user's locale.
public struct TimelineSpeech: Sendable {
    public enum Key: String, CaseIterable, Sendable {
        case dissolve, dipBlack, dipWhite, push, whip
        case rowCut, rowPicture, rowJ, rowL, rowBoth, rowInto
        case spokenCut, spokenPicture, spokenJ, spokenL, spokenPictureJ, spokenPictureL
        case seam, seamAndOne, seamAndMore
    }

    public static let englishTemplates: [Key: String] = [
        .dissolve: "Dissolve", .dipBlack: "Dip to black", .dipWhite: "Dip to white", .push: "Push", .whip: "Whip",
        .rowCut: "Cut", .rowPicture: "{type} · {duration}", .rowJ: "J · {offset}", .rowL: "L · {offset}",
        .rowBoth: "{picture}, {audio}", .rowInto: "{label} → Part {part}",
        .spokenCut: "Cut into Part {part}", .spokenPicture: "{type}, {duration} into Part {part}",
        .spokenJ: "J-cut, voice leads by {offset} into Part {part}", .spokenL: "L-cut, voice trails by {offset} into Part {part}",
        .spokenPictureJ: "{type}, {duration}, J-cut, voice leads by {offset} into Part {part}",
        .spokenPictureL: "{type}, {duration}, L-cut, voice trails by {offset} into Part {part}",
        .seam: "Cut, {seconds} removed", .seamAndOne: "Cut, {seconds} removed, 1 more cut close by",
        .seamAndMore: "Cut, {seconds} removed, {count} more cuts close by"
    ]

    /// The canonical English text with POSIX digits, as in the shared vectors.
    public static let english = TimelineSpeech(templates: englishTemplates, seconds: { TimelineGraphics.seconds($0) })

    public let templates: [Key: String]
    public let seconds: @Sendable (Double) -> String
    public init(templates: [Key: String], seconds: @escaping @Sendable (Double) -> String) {
        self.templates = templates
        self.seconds = seconds
    }

    /// The template for `key` with each `{name}` replaced; English where a template is missing.
    public func text(_ key: Key, _ values: [String: String]) -> String {
        var text = templates[key] ?? Self.englishTemplates[key] ?? ""
        for (name, value) in values { text = text.replacingOccurrences(of: "{\(name)}", with: value) }
        return text
    }

    /// A part's number as it is read: 1-based ("2" for the second).
    func part(_ position: Int) -> String { String(position + 1) }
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
    /// The time span its marks cover on the lanes: the edit, the voice edge and the ramp.
    public var extent: ClosedRange<Double> {
        let lower = min(pictureTime, voiceTime, ramp?.lowerBound ?? pictureTime)
        let upper = max(pictureTime, voiceTime, ramp?.upperBound ?? pictureTime)
        return lower...upper
    }

    /// The edit, the voice edge and the ramp in lane points at a zoom.
    public func xs(origin: Double, pointsPerSecond: Double) -> (picture: Double, voice: Double, ramp: ClosedRange<Double>?) {
        func x(_ time: Double) -> Double { (time - origin) * pointsPerSecond }
        return (x(pictureTime), x(voiceTime), ramp.map { x($0.lowerBound)...x($0.upperBound) })
    }

    private var pictureKey: TimelineSpeech.Key? {
        switch transition {
        case .cut: nil
        case .dissolve: .dissolve
        case .dipBlack: .dipBlack
        case .dipWhite: .dipWhite
        case .push: .push
        case .whip: .whip
        }
    }

    /// The join row's text: "J · 0.4 s", "Dissolve · 0.5 s", both with a comma, or "Cut".
    public var label: String { label(.english) }
    public func label(_ speech: TimelineSpeech) -> String {
        let picture = pictureKey.map { speech.text(.rowPicture, ["type": speech.text($0, [:]), "duration": speech.seconds(transitionSeconds)]) }
        let audio: String? = audioOffset == 0 ? nil : speech.text(audioOffset < 0 ? .rowJ : .rowL, ["offset": speech.seconds(audioOffset)])
        switch (picture, audio) {
        case let (picture?, audio?): return speech.text(.rowBoth, ["picture": picture, "audio": audio])
        case let (picture?, nil): return picture
        case let (nil, audio?): return audio
        case (nil, nil): return speech.text(.rowCut, [:])
        }
    }

    /// The join row's text with the incoming part (G9): "J · 0.4 s → Part 2".
    public var rowLabel: String { rowLabel(.english) }
    public func rowLabel(_ speech: TimelineSpeech) -> String {
        speech.text(.rowInto, ["label": label(speech), "part": speech.part(position)])
    }

    /// What VoiceOver reads: "J-cut, voice leads by 0.4 s into Part 2".
    public var accessibilityLabel: String { accessibilityLabel(.english) }
    public func accessibilityLabel(_ speech: TimelineSpeech) -> String {
        var values = ["part": speech.part(position), "offset": speech.seconds(audioOffset), "duration": speech.seconds(transitionSeconds)]
        if let pictureKey { values["type"] = speech.text(pictureKey, [:]) }
        let key: TimelineSpeech.Key = switch (pictureKey != nil, audioOffset < 0, audioOffset > 0) {
        case (true, true, _): .spokenPictureJ
        case (true, _, true): .spokenPictureL
        case (true, _, _): .spokenPicture
        case (false, true, _): .spokenJ
        case (false, _, true): .spokenL
        default: .spokenCut
        }
        return speech.text(key, values)
    }
}
