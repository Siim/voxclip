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
    /// A seam's coral: this many points of `cut.stroke` ending at its cut, between 1-point rules.
    public static let seamCoral = 2.0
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

    /// The closed cuts a lane draws and hit-tests at a zoom (G18), in time order: those whose coral, snapped to whole device
    /// pixels as it is painted (`seamStrokes`), lies wholly in the lane from x 0 to `width`, each at least `seamSpacing`
    /// after the last one drawn. So a cut whose coral lies off the lane never hides one that shows (K3), and what shows,
    /// what VoiceOver reads and what a double-click restores are decided after snapping (L2). `scale` and `offset` are as in
    /// `devicePixel`, for lane x 0. A cut left out is counted on the seam before it, which names and restores only its own
    /// cut. Only the pieces in view are read.
    public static func seamMarks(_ pieces: TimelinePieces, origin: Double, pointsPerSecond: Double, width: Double,
                                 scale: Double = 1, offset: Double = 0) -> [TimelineSeamMark] {
        guard pointsPerSecond > 0, width > 0 else { return [] }
        let pixel: Double = 1 / abs(scale != 0 && scale.isFinite ? scale : 1)
        // A cut up to a device pixel past the right edge can snap onto it.
        let lower = origin, upper = origin + (width + pixel) / pointsPerSecond
        let tolerance = 1e-9
        var marks: [TimelineSeamMark] = []
        for index in pieces.indices(overlapping: lower..<upper, on: .edited) {
            guard let cut = cut(pieces, at: index) else { continue }
            let x = (cut.time - origin) * pointsPerSecond
            let coral = seamStrokes(at: x, scale: scale, offset: offset).coral
            guard coral.lowerBound >= -tolerance, coral.upperBound <= width + tolerance else { continue }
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

    /// A lane coordinate on the nearest whole device pixel, as a device coordinate (H1, K6, L3, L4). `scale` is device pixels
    /// per lane point, negative on a flipped axis, and `offset` the signed device coordinate of lane 0: the whole of it,
    /// never only its fraction. Halves round away from zero, as C#'s `AwayFromZero` does. Every seam, rule and zero line on
    /// both platforms snaps through this.
    public static func devicePixel(_ lane: Double, scale: Double, offset: Double) -> Double {
        (lane * scale + offset).rounded(.toNearestOrAwayFromZero)
    }

    /// A closed cut's seam on whole device pixels (H1, K6), in lane points: a 1-point rule, the `seamCoral` coral ending
    /// at the cut, and a 1-point rule, each in increasing lane x. `scale` and `offset` are as in `devicePixel`, so a
    /// fractional, negative or flipped placement counts too. Each part is a whole number of device pixels, at least one,
    /// and the coral ends on the pixel edge nearest the cut.
    public static func seamStrokes(at x: Double, scale: Double, offset: Double)
        -> (leftRule: Range<Double>, coral: Range<Double>, rightRule: Range<Double>) {
        let scale: Double = scale != 0 && scale.isFinite ? scale : 1
        let step: Double = scale > 0 ? 1 : -1
        func pixels(_ points: Double) -> Double { max(1, (points * abs(scale)).rounded(.toNearestOrAwayFromZero)) * step }
        func span(_ from: Double, _ to: Double) -> Range<Double> {
            let a: Double = (from - offset) / scale, b: Double = (to - offset) / scale
            return min(a, b)..<max(a, b)
        }
        let anchor: Double = devicePixel(x, scale: scale, offset: offset)
        let coral: Double = pixels(seamCoral), rule: Double = pixels(1)
        return (span(anchor - coral - rule, anchor - coral), span(anchor - coral, anchor), span(anchor, anchor + rule))
    }

    /// The zero line of a lane `height` points tall on whole device pixel rows (H1, K6, L3): as many rows as points scale to
    /// (at least one), on the rows nearest the middle. `scale` and `offset` are as in `devicePixel`, for lane y 0 (the
    /// lane's top edge), so a fractional translation or a flipped context counts. Returns its top and height in lane points.
    public static func zeroLine(height: Double, scale: Double, offset: Double) -> (y: Double, height: Double) {
        let scale: Double = scale != 0 && scale.isFinite ? scale : 1
        let pixels: Double = max(1, abs(scale).rounded(.toNearestOrAwayFromZero))
        let low: Double = devicePixel(height / 2, scale: scale, offset: offset - pixels / 2)
        let a: Double = (low - offset) / scale, b: Double = (low + pixels - offset) / scale
        return (min(a, b), pixels / abs(scale))
    }

    /// Where each join control sits in the join row (G3, K9): centred on its edit, at least `minimumHitTarget` wide and
    /// inside the lane, on the first line where it clears every control already there by `joinGap`. It shows the longest
    /// of its texts that fits the lane; one that clears no line with that text tries the next shorter text that fits
    /// before it takes a new line (G9). When no text fits the lane, it shows its shortest, bounded by the lane. Controls
    /// come in edit order; no two ever overlap, and none overflows a lane at least `minimumHitTarget` wide.
    public static func joinRow(_ controls: [TimelineJoinControl], laneWidth: Double) -> [TimelineJoinSlot] {
        var ends: [Double] = []
        func span(_ centre: Double, _ extent: Double) -> ClosedRange<Double> {
            let hit = hitSpan(centre: centre, extent: extent)
            let length = hit.upperBound - hit.lowerBound
            let left = min(max(0, hit.lowerBound), max(0, laneWidth - length))
            return left...(left + length)
        }
        func line(for span: ClosedRange<Double>) -> Int? { ends.firstIndex { $0 + joinGap <= span.lowerBound } }
        return controls.map { control in
            let widths: [Double] = control.widths.isEmpty ? [0] : control.widths
            let fitting: [Int] = widths.indices.filter { max(widths[$0], minimumHitTarget) <= laneWidth }
            let texts: [Int] = fitting.isEmpty ? [widths.count - 1] : Array(fitting.prefix(2))
            func place(_ text: Int, line: Int) -> TimelineJoinSlot {
                let extent: Double = fitting.isEmpty ? min(widths[text], laneWidth) : widths[text]
                let at = span(control.centre, extent)
                return TimelineJoinSlot(left: at.lowerBound, width: at.upperBound - at.lowerBound, line: line, text: text)
            }
            var fitted: TimelineJoinSlot?
            for text in texts {
                let candidate = place(text, line: 0)
                if let index = line(for: candidate.left...(candidate.left + candidate.width)) { fitted = place(text, line: index); break }
            }
            let slot: TimelineJoinSlot = fitted ?? place(texts[0], line: ends.count)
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

/// A join control to place in the join row: its edit's lane x and its width with each of its texts, longest first:
/// "J · 0.4 s → Part 2", "J · 0.4 s", "J".
public struct TimelineJoinControl: Equatable, Sendable {
    public let centre: Double
    public let widths: [Double]
    public init(centre: Double, widths: [Double]) {
        self.centre = centre
        self.widths = widths
    }
}

/// Where a join control sits: its left edge and width in lane points, its line (0 at the top), and which of its texts
/// it shows (an index into its control's `widths`).
public struct TimelineJoinSlot: Equatable, Sendable {
    public let left: Double
    public let width: Double
    public let line: Int
    public let text: Int
    public init(left: Double, width: Double, line: Int, text: Int) {
        self.left = left
        self.width = width
        self.line = line
        self.text = text
    }
}

/// The timeline's spoken and join-row text as whole templates (G10), so a translation can reorder every part of a
/// sentence. Placeholders are `{name}`. `english` gives the shared vectors' canonical text; the apps fill the
/// templates from their localized resources and format seconds in the user's locale.
public struct TimelineSpeech: Sendable {
    public enum Key: String, CaseIterable, Sendable {
        case dissolve, dipBlack, dipWhite, push, whip
        case rowCut, rowPicture, rowJ, rowL, rowJShort, rowLShort, rowBoth, rowInto
        case spokenCut, spokenPicture, spokenJ, spokenL, spokenPictureJ, spokenPictureL
        case seam, seamAndOne, seamAndMore
    }

    public static let englishTemplates: [Key: String] = [
        .dissolve: "Dissolve", .dipBlack: "Dip to black", .dipWhite: "Dip to white", .push: "Push", .whip: "Whip",
        .rowCut: "Cut", .rowPicture: "{type} · {duration}", .rowJ: "J · {offset}", .rowL: "L · {offset}", .rowJShort: "J", .rowLShort: "L",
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

    /// The join row's shortest text, for a lane too narrow for the others (K9): "J" or "L" for a voice offset, else the
    /// picture transition ("Dissolve"), else "Cut". The control's glyph and spoken name still say the rest.
    public var minimalLabel: String { minimalLabel(.english) }
    public func minimalLabel(_ speech: TimelineSpeech) -> String {
        if audioOffset != 0 { return speech.text(audioOffset < 0 ? .rowJShort : .rowLShort, [:]) }
        return pictureKey.map { speech.text($0, [:]) } ?? speech.text(.rowCut, [:])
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

/// A story's joins in edit order, and how far any join's marks reach from its edit (G16, K4). Built once per story and
/// axis, so a redraw finds the joins near its view by binary search instead of reading the whole story.
public struct TimelineJoinIndex: Equatable, Sendable {
    public static let empty = TimelineJoinIndex([])
    /// The joins by edit time; joins at the same time keep their order.
    public let joins: [TimelineJoinGraphic]
    /// The furthest any join's voice edge or ramp reaches from its edit, in seconds.
    public let reach: Double

    public init(_ joins: [TimelineJoinGraphic]) {
        self.joins = joins.enumerated()
            .sorted { ($0.element.pictureTime, $0.offset) < ($1.element.pictureTime, $1.offset) }
            .map(\.element)
        let reaches: [Double] = joins.map { max($0.pictureTime - $0.extent.lowerBound, $0.extent.upperBound - $0.pictureTime) }
        reach = reaches.max() ?? 0
    }

    /// The positions in `joins` worth reading for `window`: the joins with an edit within `reach` of it.
    public func near(_ window: ClosedRange<Double>) -> Range<Int> {
        first { $0.pictureTime >= window.lowerBound - reach }..<first { $0.pictureTime > window.upperBound + reach }
    }

    /// The joins with an edit in `window`, in edit order.
    public func edits(in window: ClosedRange<Double>) -> ArraySlice<TimelineJoinGraphic> {
        joins[first { $0.pictureTime >= window.lowerBound }..<first { $0.pictureTime > window.upperBound }]
    }

    /// The joins whose marks reach `window`, in edit order.
    public func marks(reaching window: ClosedRange<Double>) -> [TimelineJoinGraphic] {
        joins[near(window)].filter { $0.extent.overlaps(window) }
    }

    /// The first position whose join (and every later one) is `after`, by binary search.
    private func first(_ after: (TimelineJoinGraphic) -> Bool) -> Int {
        var lower = 0, upper = joins.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if after(joins[middle]) { upper = middle } else { lower = middle + 1 }
        }
        return lower
    }
}
