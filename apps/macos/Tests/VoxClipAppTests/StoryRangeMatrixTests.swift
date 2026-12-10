#if DEBUG
import AppKit
import Foundation
import Testing
@testable import VoxClipCore
@testable import VoxClip

/// Settings for an editor in a temporary data folder: nothing loads or saves.
private actor MatrixSettings: SettingsStore {
    func load() async throws -> SettingsDocument { SettingsDocument(values: ["update.autoCheck": .bool(false)]) }
    func save(_ settings: SettingsDocument) async throws {}
    func flush() async throws {}
}

/// A preview that only keeps where the model seeks it. Ordinarily a seek lands in one turn. `report`
/// sends where the last seek landed as the app's previews do once it lands: the output time, and the take time
/// `timeline` plays there (at the output's end, the take's end).
@MainActor private final class MatrixPreview: PreviewEngine {
    let events: AsyncStream<PreviewEvent>
    private let continuation: AsyncStream<PreviewEvent>.Continuation
    private(set) var isPlaying = false
    private(set) var editedTime = 0.0
    private(set) var seeks = 0
    private(set) var seekTimeline: RenderTimeline?
    private var completedSeek = 0
    private var seekWaiter: (target: Int, completion: Bool, result: CheckedContinuation<Bool, Never>)?
    private var blockedSeek: CheckedContinuation<Void, Never>?
    var holdNextSeek = false
    var beforeUpdate: (() async throws -> Void)?
    /// Unbuffered: an event is taken only while the model waits for one, so once a later event is taken the model has
    /// handled the one before it. A fixed number of turns was not enough on a loaded CI runner (run 46225335666): a
    /// report handled late overwrote the playhead a later seek had set.
    init() { (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(0)) }
    func load(_ request: RenderRequest) async throws { timeline = request.timeline }
    func update(_ request: RenderRequest) async throws {
        try await beforeUpdate?()
        if let timeline { editedTime = timeline.carry(editedTime, to: request.timeline) }
        timeline = request.timeline
    }
    var timeline: RenderTimeline?
    var installedTimeline: RenderTimeline? { timeline }
    func seek(to editedTime: Double, exact: Bool) async throws {
        seeks += 1
        let current = seeks
        seekTimeline = timeline
        signalSeek(current, completion: false)
        if holdNextSeek {
            holdNextSeek = false
            await withCheckedContinuation { blockedSeek = $0 }
        }
        if current == seeks { self.editedTime = editedTime }
        completedSeek = current
        signalSeek(current, completion: true)
    }
    func releaseSeek() { blockedSeek?.resume(); blockedSeek = nil }
    func waitForSeek(_ target: Int, completion: Bool = true) async -> Bool {
        if completion ? completedSeek == target : seeks >= target { return true }
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.finishSeekWait(false)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { seekWaiter = (target, completion, $0) }
    }
    private func signalSeek(_ target: Int, completion: Bool) {
        guard seekWaiter?.target == target, seekWaiter?.completion == completion else { return }
        finishSeekWait(true)
    }
    private func finishSeekWait(_ matched: Bool) {
        let waiter = seekWaiter
        seekWaiter = nil
        waiter?.result.resume(returning: matched)
    }
    /// Sends the report and returns once the model has handled it: a no-op frame after it is taken only then.
    func report(at time: Double? = nil) async {
        let time = time ?? editedTime
        await deliver(.time(edited: time, source: timeline?.sourceTime(time) ?? time))
        await deliver(.frame(PreviewFrame(size: PixelSize(width: 1, height: 1), rgba: Data(count: 4), time: editedTime)))
    }
    private func deliver(_ event: PreviewEvent) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if case .enqueued = continuation.yield(event) { return }
            await Task.yield()
        }
        Issue.record("the model never took a preview event")
    }
    func play() { isPlaying = true }
    func pause() { isPlaying = false }
    func close() { timeline = nil; continuation.finish() }
}

/// One story clip: source parts played in `order`, touching in the take or apart (the words between them cut), with the
/// audio at `rate` and every word `shift` seconds later, so part edges fall off the 30 fps grid. `edges` cuts each
/// part's first or last word, so the part plays less than its take and its first or last kept sample is not its edge.
/// `endsTake` ends the recording 0.1 s after the last word of the part latest in the take, which is the transcript's last:
/// that part's take ends at the take's end, the take time the preview reports at the output's end.
private struct MatrixLayout: CustomStringConvertible {
    enum EdgeCut: String { case none, heads, tails }
    let order: [Int]
    let touching: Bool
    let rate: Int
    let shift: Double
    var edges = EdgeCut.none
    var endsTake = false
    var description: String {
        "order \(order.map(String.init).joined()) \(touching ? "touching" : "apart") \(rate) Hz +\(shift) s" + (edges == .none ? "" : " \(edges) cut")
            + (endsTake ? " ending the take" : "")
    }
    /// The transcript's last word: the take's, or with `endsTake` the last of the part latest in the take.
    var lastWord: Int { endsTake ? words(order.count - 1).last : 59 }

    /// Source part `index`'s first and last word: five words each when touching, four with two cut words between.
    func words(_ index: Int) -> (first: Int, last: Int) { touching ? (10 + 5 * index, 14 + 5 * index) : (10 + 6 * index, 13 + 6 * index) }
    /// The words cut inside source part `index`: its first or last.
    func edgeCuts(_ index: Int) -> [Int] { edges == .heads ? [words(index).first] : edges == .tails ? [words(index).last] : [] }
    var cutWords: [Int] {
        // Plain loops: hosted Xcode 26 could not type-check the one-expression form in time.
        var result: [Int] = []
        if !touching {
            for gap in 0..<(order.count - 1) { result += [14 + 6 * gap, 15 + 6 * gap] }
        }
        for index in order.indices { result += edgeCuts(index) }
        return result
    }

    static let all: [MatrixLayout] = {
        let orders = [[0, 1], [1, 0], [0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        var layouts: [MatrixLayout] = []
        for order in orders {
            for touching in [true, false] {
                for rate in [44_100, 48_000] {
                    for shift in [0, 0.01, 0.025, 0.0123457, 0.0333] {
                        for edges in [EdgeCut.none, .heads, .tails] where edges == .none || [0, 0.0123457, 0.0333].contains(shift) {
                            layouts.append(MatrixLayout(order: order, touching: touching, rate: rate, shift: shift, edges: edges))
                        }
                        for edges in [EdgeCut.none, .heads, .tails] where shift == 0.0123457 || edges == .none && shift == 0 {
                            layouts.append(MatrixLayout(order: order, touching: touching, rate: rate, shift: shift, edges: edges, endsTake: true))
                        }
                    }
                }
            }
        }
        return layouts
    }()
}

/// A story part on one axis, in play order: its take range, its span on the axis and on the output, and the output
/// pieces inside it (take and output ranges of the same length).
private struct MatrixPart {
    let take: Range<Double>
    let span: ClosedRange<Double>
    let edited: ClosedRange<Double>
    let offset: Double
    let pieces: [(source: Range<Double>, edited: Range<Double>)]
}

/// Drives one editor through every gesture on one axis and counts its failures by kind, with each kind's first.
@MainActor private final class StoryRangeProbe {
    let model: EditorModel, engine: MatrixPreview, layout: MatrixLayout, axis: TimelineAxis
    let parts: [MatrixPart]
    let frame: Double, sample: Double
    private(set) var cases = 0
    private(set) var failureCount = 0
    /// Failures by kind (the text with its numbers taken out): how many, and the first in full.
    private(set) var kinds: [String: (count: Int, first: String)] = [:]

    init(model: EditorModel, engine: MatrixPreview, layout: MatrixLayout, axis: TimelineAxis) {
        self.model = model; self.engine = engine; self.layout = layout; self.axis = axis
        frame = 1 / model.timelineFrameRate
        sample = 1 / Double(layout.rate)
        parts = Self.layoutParts(model, layout, axis)
        if parts.count != layout.order.count { fail("the story's parts are not the layout's: \(String(describing: model.storyTimeline?.parts))") }
    }

    private static func layoutParts(_ model: EditorModel, _ layout: MatrixLayout, _ axis: TimelineAxis) -> [MatrixPart] {
        guard let story = model.storyTimeline, story.parts.count == layout.order.count else { return [] }
        let sample = 1 / Double(layout.rate), pieces = model.timelinePieces.pieces
        var parts: [MatrixPart] = []
        for (position, part) in story.parts.enumerated() {
            let bounds = layout.words(layout.order[position])
            guard let edited = part.edited, part.take.lowerBound <= model.words[bounds.first].start,
                  model.words[bounds.last].end <= part.take.upperBound else { return [] }
            var inside: [(source: Range<Double>, edited: Range<Double>)] = []
            for piece in pieces {
                let lower = max(piece.edited.lowerBound, edited.lowerBound), upper = min(piece.edited.upperBound, edited.upperBound)
                guard upper - lower > sample else { continue }
                let shift = piece.source.lowerBound - piece.edited.lowerBound
                inside.append(((lower + shift)..<(upper + shift), lower..<upper))
            }
            let span = axis == .source ? part.display.lowerBound...part.display.upperBound : edited.lowerBound...edited.upperBound
            parts.append(MatrixPart(take: part.take, span: span, edited: edited.lowerBound...edited.upperBound,
                                    offset: part.take.lowerBound - part.display.lowerBound, pieces: inside))
        }
        return parts
    }

    private func fail(_ text: String) {
        failureCount += 1
        let kind = "\(axis) " + text.replacingOccurrences(of: "-?[0-9][0-9.e+-]*", with: "#", options: .regularExpression)
        kinds[kind] = ((kinds[kind]?.count ?? 0) + 1, kinds[kind]?.first ?? "\(layout) \(axis): \(text)")
    }

    /// The parts abut in play order from 0 on both clocks, and each plays its whole take once, less up to a second (a
    /// word and its pause) for each of its words cut.
    func checkLayout() {
        cases += 1
        for (index, part) in parts.enumerated() {
            let start = index == 0 ? 0 : parts[index - 1].span.upperBound
            if abs(part.span.lowerBound - start) > sample { fail("part \(index) starts at \(part.span.lowerBound), not \(start)") }
            let played = part.pieces.reduce(0) { $0 + ($1.edited.upperBound - $1.edited.lowerBound) }
            let take = part.take.upperBound - part.take.lowerBound, cut = Double(layout.edgeCuts(layout.order[index]).count)
            if played > take + 2 * sample || played < take - cut - 2 * sample { fail("part \(index) plays \(played) s of \(part.take)") }
        }
        if let last = parts.last, abs(last.span.upperBound - model.timelineLength(on: axis)) > sample {
            fail("the axis is \(model.timelineLength(on: axis)) s, the parts end at \(last.span.upperBound)")
        }
        if layout.endsTake, let latest = parts.map(\.take.upperBound).max(), abs(latest - model.sourceDuration) > sample {
            fail("no part ends at the take's end: the latest ends at \(latest)")
        }
    }

    /// `time` (take time, inside `part`) on the axis.
    private func shown(_ time: Double, in part: MatrixPart) -> Double {
        if axis == .source { return time - part.offset }
        let piece = part.pieces.first { $0.source.lowerBound - 1e-9 <= time && time <= $0.source.upperBound + 1e-9 }
            ?? part.pieces.min { abs($0.source.lowerBound - time) < abs($1.source.lowerBound - time) }
        guard let piece else { return .nan }
        return min(max(piece.edited.lowerBound + time - piece.source.lowerBound, piece.edited.lowerBound), piece.edited.upperBound)
    }

    /// Where the take range `range` plays: the earliest output time of a sample `pieces` keep inside it (and that
    /// sample's take time) and the latest. A piece that only touches it, within a sample, keeps none of it.
    static func played(_ range: ClosedRange<Double>, _ pieces: [(source: Range<Double>, edited: Range<Double>)], sample: Double)
        -> (start: Double, stop: Double, source: Double)? {
        var result: (start: Double, stop: Double, source: Double)?
        for piece in pieces {
            let lower = max(range.lowerBound, piece.source.lowerBound), upper = min(range.upperBound, piece.source.upperBound)
            guard upper - lower > sample else { continue }
            let start = piece.edited.lowerBound + lower - piece.source.lowerBound
            let stop = piece.edited.lowerBound + upper - piece.source.lowerBound
            if result == nil || start < result!.start { result = (start, max(stop, result?.stop ?? stop), lower) }
            else if stop > result!.stop { result!.stop = stop }
        }
        return result
    }

    private func landed(after seeks: Int) async -> Bool {
        await engine.waitForSeek(seeks + 1)
    }

    /// Play range: it seeks to `expected.start` and stops at `expected.stop` on the output, both inside `within`.
    func play(_ label: String, expected: (start: Double, stop: Double, source: Double)?, within: ClosedRange<Double>?) async {
        // A range only a cut word holds (on Source, inside a part's cut first or last word) plays nothing, and says so.
        guard let expected else {
            if axis == .edited || model.timelinePlayRangeReason != EditorModel.timelinePlayRangeAllCutReason {
                fail("\(label): nothing to play (\(model.timelinePlayRangeReason ?? "no reason"))")
            }
            return
        }
        // Neither the last case's stop nor its seek may stand in for this one's.
        model.previewStop = nil
        let seeks = engine.seeks
        model.playTimelineRange()
        guard await landed(after: seeks), let stop = model.previewStop else { fail("\(label): Play range did not start (\(model.timelinePlayRangeReason ?? "no reason"))"); return }
        let start = engine.editedTime, tolerance = 2 * sample
        if abs(start - expected.start) > tolerance || abs(stop - expected.stop) > tolerance {
            fail("\(label): Play range \(start)–\(stop), expected \(expected.start)–\(expected.stop)")
        }
        if abs(model.sourceTime - expected.source) > tolerance { fail("\(label): Play range starts at take \(model.sourceTime), expected \(expected.source)") }
        if let within, start < within.lowerBound - tolerance || stop > within.upperBound + tolerance {
            fail("\(label): Play range \(start)–\(stop) leaves its part \(within)")
        }
    }

    /// The range after a gesture in part `index` whose exact stretch on the axis is `exact`.
    private func verify(_ name: String, part index: Int, exact: ClosedRange<Double>) async {
        cases += 1
        let label = "part \(index) \(name) \(exact)", part = parts[index]
        guard let range = model.timelineRangeSource else { fail("\(label): no range"); return }
        if range.lowerBound < part.take.lowerBound - 1e-7 || range.upperBound > part.take.upperBound + 1e-7 {
            fail("\(label): range \(range) leaves its part \(part.take)")
        }
        if range.upperBound - range.lowerBound < frame - 1e-9 { fail("\(label): range \(range) is shorter than a frame") }
        let band = shown(range.lowerBound, in: part)...max(shown(range.lowerBound, in: part), shown(range.upperBound, in: part))
        let edge = 2 * sample
        if band.lowerBound < part.span.lowerBound - edge || band.upperBound > part.span.upperBound + edge {
            fail("\(label): band \(band) leaves its part \(part.span)")
        }
        if let drawn = model.timelineSelection(on: axis) {
            if abs(drawn.lowerBound - band.lowerBound) > edge || abs(drawn.upperBound - band.upperBound) > edge { fail("\(label): draws \(drawn), not \(band)") }
        } else { fail("\(label): draws no band") }
        // The other axis draws it in the same part.
        let other = axis == .source ? part.edited : (part.take.lowerBound - part.offset)...(part.take.upperBound - part.offset)
        if let drawn = model.timelineSelection(on: axis == .source ? .edited : .source),
           drawn.lowerBound < other.lowerBound - edge || drawn.upperBound > other.upperBound + edge {
            fail("\(label): the other axis draws \(drawn), outside its part \(other)")
        }
        let reach = exact.upperBound - exact.lowerBound >= 2 * frame ? frame / 2 + edge : 2 * frame + edge
        if abs(band.lowerBound - exact.lowerBound) > reach || abs(band.upperBound - exact.upperBound) > reach {
            fail("\(label): band \(band) does not cover \(exact)")
        }
        if exact.upperBound >= part.span.upperBound - sample, abs(band.upperBound - part.span.upperBound) > edge {
            fail("\(label): Out \(band.upperBound) is not the part's end \(part.span.upperBound)")
        }
        if exact.lowerBound <= part.span.lowerBound + sample, abs(band.lowerBound - part.span.lowerBound) > edge {
            fail("\(label): In \(band.lowerBound) is not the part's start \(part.span.lowerBound)")
        }
        await play(label, expected: Self.played(range, part.pieces, sample: sample), within: part.edited)
    }

    private func drag(_ name: String, part index: Int, from anchor: Double, to head: Double) async {
        model.clearTimelineRange()
        model.setTimelineRange(from: anchor, to: head, on: axis)
        let span = parts[index].span, end = min(max(head, span.lowerBound), span.upperBound)
        await verify("drag \(name) \(anchor)→\(head)", part: index, exact: min(anchor, end)...max(anchor, end))
    }

    private func seek(_ time: Double, exact: Bool = true) async -> Bool {
        let before = engine.seeks
        model.seekTimeline(time, on: axis, exact: exact)
        guard await landed(after: before) else { fail("a seek to \(time) did not land"); return false }
        return true
    }

    /// A seek to `time` in part `index` (at a seam, the part shown there): the playhead draws there, and the output
    /// plays the part from there, never another part that shares the take time.
    private func click(_ name: String, part index: Int, at time: Double, exact: Bool = true) async -> Bool {
        guard await seek(time, exact: exact) else { return false }
        if abs(model.timelinePlayhead(on: axis) - time) > 2 * sample {
            fail("part \(index) \(name): the playhead shows \(model.timelinePlayhead(on: axis)) after a seek to \(time)")
        }
        // On Source the output plays from the take time there: from the next kept sample in the part, its end past them.
        let part = parts[index], take = min(max(time + part.offset, part.take.lowerBound), part.take.upperBound)
        let output = axis == .edited ? time : part.pieces.first { take < $0.source.upperBound }
            .map { $0.edited.lowerBound + max(0, take - $0.source.lowerBound) } ?? part.edited.upperBound
        if abs(model.playhead - output) > 2 * sample {
            fail("part \(index) \(name): a seek to \(time) plays the output at \(model.playhead), not \(output)")
        }
        return true
    }

    /// I (`true`) or O at each time in turn.
    private func mark(_ name: String, part index: Int, _ presses: [(start: Bool, at: Double)], exact: ClosedRange<Double>, clear: Bool = true) async {
        if clear { model.clearTimelineRange() }
        for press in presses {
            guard await click(name, part: index, at: press.at) else { return }
            model.setTimelineRangeEdge(start: press.start)
        }
        await verify(name, part: index, exact: exact)
    }

    /// Exact drags, I and O in every part.
    func gestures() async {
        let length = model.timelineLength(on: axis), f = frame
        for (index, part) in parts.enumerated() {
            let s = part.span, mid = (s.lowerBound + s.upperBound) / 2 + 0.0071
            let q1 = s.lowerBound + 0.383, q2 = s.upperBound - 0.41
            let drags: [(String, Double, Double)] = [
                ("inside", q1, q2), ("inside backward", q2, q1), ("short", mid, mid + 0.5), ("short backward", mid, mid - 0.5),
                ("to its end", q1, s.upperBound), ("to its start", q2, s.lowerBound),
                ("over the seam after", q2, s.upperBound + 0.6), ("far over the seam after", q1, s.upperBound + 3.3),
                ("over the seam before", q1, s.lowerBound - 0.6), ("far over the seam before", q2, s.lowerBound - 3.3),
                ("past the story's end", mid, length + 5), ("past the story's start", mid, -5),
                ("sub-frame from its start", s.lowerBound, s.lowerBound + 0.4 * f), ("sub-frame to its start", s.lowerBound + 0.4 * f, s.lowerBound),
                ("sub-frame near its start", s.lowerBound + 0.15 * f, s.lowerBound + 0.55 * f),
                ("sub-frame from its end", s.upperBound, s.upperBound - 0.4 * f), ("sub-frame to its end", s.upperBound - 0.12 * f, s.upperBound),
                ("sub-frame near its end", s.upperBound - 0.55 * f, s.upperBound - 0.15 * f),
                ("sub-frame over the seam before", s.lowerBound + 0.4 * f, s.lowerBound - 0.4 * f),
                ("sub-frame over the seam after", s.upperBound - 0.4 * f, s.upperBound + 0.4 * f)
            ]
            // From the story's outer edge outward: nothing once both ends are clamped to the axis, so the range is the
            // frame at that edge of the part, though the last part's end can be the take time a part played earlier starts at.
            let edges: [(String, Double, Double)] = (index == 0 ? [("out of the story's start", s.lowerBound, s.lowerBound - 0.4 * f)] : [])
                + (index == parts.count - 1 ? [("out of the story's end", s.upperBound, s.upperBound + 0.4 * f)] : [])
            for (name, anchor, head) in drags + edges { await drag(name, part: index, from: anchor, to: head) }
            // ⇧-click with Snapping off: the range grows toward the click on the axis and stays in its part, also from a
            // range at the part's start or end, whose edge on the axis can sit a rounding error outside the part.
            // (name, drag from, drag to, click, the range it marks)
            let clicks: [(String, Double, Double, Double, ClosedRange<Double>)] = [
                ("past the seam after", q1, q2, s.upperBound + 0.6, q1...s.upperBound), ("past the seam before", q1, q2, s.lowerBound - 0.6, s.lowerBound...q2),
                ("far past the story's end", q1, q2, length + 5, q1...s.upperBound), ("inside, near In", q1, q2, q1 + 0.2, (q1 + 0.2)...q2),
                ("inside a range to its end, near In", q1, s.upperBound, q1 + 0.1, (q1 + 0.1)...s.upperBound),
                ("past Out of a range from its start", q1, s.lowerBound, q2, s.lowerBound...q2),
                ("past the seam after a range to its end", q1, s.upperBound, s.upperBound + 0.6, q1...s.upperBound),
                ("past the seam before a range from its start", q2, s.lowerBound, s.lowerBound - 0.6, s.lowerBound...q2)
            ]
            for (name, anchor, head, click, exact) in clicks {
                model.clearTimelineRange()
                model.setTimelineRange(from: anchor, to: head, on: axis)
                model.extendTimelineSelection(to: click, on: axis, exact: true)
                await verify("⇧-click \(name) \(click)", part: index, exact: exact)
            }
            // ⇧-click after a drag inside the part or out to its end, at every part's start, middle and end and past both
            // of the story's ends: from the band's edge that stays to the click, stopped at this part's edge on the click's
            // side, wherever the part beside it lies in the take.
            let half = (s.lowerBound + s.upperBound) / 2
            let targets = [-1, length + 1] + parts.flatMap { other -> [Double] in
                let o = other.span
                return [o.lowerBound, o.lowerBound + 0.2, (o.lowerBound + o.upperBound) / 2 + 0.013, o.upperBound - 0.07, o.upperBound]
            }
            for (anchor, head) in [(s.lowerBound + 0.3, half + 0.0371), (half - 0.2, s.upperBound)] {
                for click in targets {
                    model.clearTimelineRange()
                    model.setTimelineRange(from: anchor, to: head, on: axis)
                    guard let seed = model.timelineSelection(on: axis) else {
                        cases += 1; fail("part \(index) ⇧-click at \(click): no range after a drag \(anchor)→\(head)"); continue
                    }
                    let at = min(max(click, 0), length)
                    var lower = seed.lowerBound, upper = seed.upperBound
                    if at < lower { lower = at } else if at > upper { upper = at } else if at - lower < upper - at { lower = at } else { upper = at }
                    model.extendTimelineSelection(to: click, on: axis, exact: true)
                    await verify("⇧-click at \(click) after a drag \(anchor)→\(head)", part: index,
                                 exact: min(max(lower, s.lowerBound), s.upperBound)...min(max(upper, s.lowerBound), s.upperBound))
                }
            }

            // A click on the tracks and on the ruler at the part's start (a seam another part's end may share the take time
            // of, or in its cut first word), inside it, and at its end (the next part's start at a seam).
            let next = index + 1 < parts.count ? index + 1 : index
            for (name, time, shows) in [("start", s.lowerBound, index), ("head", s.lowerBound + 0.2, index), ("middle", mid, index),
                                        ("tail", s.upperBound - 0.07, index), ("end", s.upperBound, next)] {
                for exact in [false, true] {
                    cases += 1
                    _ = await click("\(exact ? "ruler" : "track") click at its \(name)", part: shows, at: time, exact: exact)
                }
            }
            for (name, time) in [("start", s.lowerBound), ("middle", mid), ("end", s.upperBound - 0.5 * f)] {
                await mark("I at its \(name)", part: index, [(true, time)], exact: time...s.upperBound)
                await mark("O at its \(name)", part: index, [(false, time)], exact: s.lowerBound...time)
            }
            // At a seam the playhead shows the next part's first frame; at the story's end, the last part's last.
            let seam = s.upperBound, shown = parts[next].span
            await mark("I at the seam after", part: next, [(true, seam)], exact: seam...max(seam, shown.upperBound))
            await mark("O at the seam after", part: next, [(false, seam)], exact: min(seam, shown.lowerBound)...seam)
            await mark("I then O", part: index, [(true, q1), (false, q2)], exact: q1...q2)
            await mark("O then I", part: index, [(false, q2), (true, q1)], exact: q1...q2)
            await mark("I past O", part: index, [(false, q1), (true, q2)], exact: q2...s.upperBound)
            await mark("O before I", part: index, [(true, q2), (false, q1)], exact: s.lowerBound...q1)
            if parts.count > 1 {
                let other = parts[(index + 1) % parts.count].span
                for start in [true, false] {
                    model.clearTimelineRange()
                    model.setTimelineRange(from: other.lowerBound + 0.383, to: other.upperBound - 0.41, on: axis)
                    await mark("\(start ? "I" : "O") after a range in another part", part: index, [(start, mid)],
                               exact: start ? mid...s.upperBound : s.lowerBound...mid, clear: false)
                }
            }
        }
    }

    /// End, Home, a frame step onto either end, and a click at or past either end land at the output's ends, also once
    /// the preview reports where it landed; I and O there then mark the frame at that end or the whole part.
    func ends() async {
        let length = model.timelineLength(on: axis), duration = model.duration
        // On Source, Home and End show where the output's ends play: past a cut first word of the first part, or before
        // a cut last word of the last. A click or a step shows where it lands.
        let first = parts.first.flatMap { part in part.pieces.first.map { $0.source.lowerBound - part.offset } } ?? 0
        let last = parts.last.flatMap { part in part.pieces.last.map { $0.source.upperBound - part.offset } } ?? length
        func at(_ name: String, end: Bool, boundary: Bool = false) {
            cases += 1
            let edited = end ? duration : 0, shown = axis == .source && boundary ? (end ? last : first) : end ? length : 0
            if abs(model.playhead - edited) > 2 * sample || abs(model.timelinePlayhead(on: axis) - shown) > 2 * sample {
                fail("\(name): output \(model.playhead), axis \(model.timelinePlayhead(on: axis)); expected \(edited), \(shown)")
            }
        }
        // At the output's end or start, the playhead between where its sound ends or starts on the axis and the axis's
        // end or start: in the first or last part.
        func within(_ name: String, end: Bool) {
            cases += 1
            let edited = end ? duration : 0, shown = model.timelinePlayhead(on: axis)
            let window = axis == .edited ? (end ? length...length : 0...0) : (end ? min(last, length)...length : 0...max(0, first))
            if abs(model.playhead - edited) > 2 * sample || shown < window.lowerBound - 2 * sample || shown > window.upperBound + 2 * sample {
                fail("\(name): output \(model.playhead), axis \(shown); expected \(edited), \(window)")
            }
        }
        // Once the preview reports where it landed.
        func reported(_ name: String, end: Bool) async {
            await engine.report()
            within("\(name), reported", end: end)
        }
        for end in [true, false] {
            var before = engine.seeks
            model.seekTimelineBoundary(end: end)
            let name = end ? "End" : "Home", index = end ? parts.count - 1 : 0, span = parts[index].span
            if await landed(after: before) { at(name, end: end, boundary: true) } else { fail("\(name) did not seek") }
            await reported(name, end: end)
            for start in [true, false] {
                model.clearTimelineRange()
                let shown = model.timelinePlayhead(on: axis)
                model.setTimelineRangeEdge(start: start)
                await verify("\(start ? "I" : "O") after \(name)", part: index, exact: start ? shown...max(shown, span.upperBound) : min(shown, span.lowerBound)...shown)
            }
            // From the last frame before the end (the output's length need not be whole frames), or the first after 0,
            // once the preview reports it (on Source, past a cut there).
            let fps = 1 / frame
            guard await seek(end ? ((length * fps - 1e-6).rounded(.up) - 1) / fps : frame) else { continue }
            await engine.report()
            before = engine.seeks
            model.stepTimelineFrame(end ? 1 : -1)
            if await landed(after: before) { within("A frame step to the \(end ? "end" : "start")", end: end) } else { fail("A frame step did not seek") }
            await reported("A frame step to the \(end ? "end" : "start")", end: end)
            for click in end ? [length, length + 1] : [0, -1] {
                guard await seek(length / 2, exact: false), await seek(click, exact: false) else { continue }
                at("A click at \(click)", end: end)
                await reported("A click at \(click)", end: end)
            }
        }
    }

    /// After a project change the preview carries its playhead onto the new output (`RenderTimeline.carry`, as
    /// PreviewPlayerController.update does). Cutting each part's first or last kept word, a playhead at the output's
    /// start or end stays there, and one in a part stays in it: at the same take time or, where that is cut now, at
    /// the next sample the part keeps (its end past them), never where a part earlier in the take ends. Leaves the
    /// model on the last change.
    func carries() {
        guard axis == .edited, let old = model.renderTimeline else { return }
        let project = model.project, before = parts
        // Also within half a sample of the end, which the plan rounds to the end.
        var times = [0, old.duration, old.duration - 1e-9]
        for part in before {
            let span = part.edited
            times += [span.lowerBound, span.lowerBound + 0.2, (span.lowerBound + span.upperBound) / 2 + 0.013, span.upperBound - 0.07]
        }
        for index in layout.order {
            let words = layout.words(index), cuts = layout.edgeCuts(index)
            for word in [words.first + (cuts.contains(words.first) ? 1 : 0), words.last - (cuts.contains(words.last) ? 1 : 0)] {
                var changed = project
                changed.edits.cutWordIds.append("t\(word)")
                model.document.replaceProject(changed)
                model.refresh()
                let after = Self.layoutParts(model, layout, .edited)
                guard let next = model.renderTimeline, after.count == before.count else { cases += 1; fail("cutting t\(word) leaves no story"); continue }
                for time in times {
                    cases += 1
                    let expected: Double
                    if time <= 0 { expected = 0 } else if time >= old.duration { expected = next.duration } else {
                        let part = after[before.firstIndex { time < $0.edited.upperBound } ?? before.count - 1], take = old.sourceTime(time)
                        expected = part.pieces.first { take < $0.source.upperBound }
                            .map { $0.edited.lowerBound + max(0, take - $0.source.lowerBound) } ?? part.edited.upperBound
                    }
                    let carried = old.carry(time, to: next)
                    if abs(carried - expected) > 2 * sample { fail("cutting t\(word), a playhead at \(time) carries to \(carried), not \(expected)") }
                }
            }
        }
    }

    /// Play range over words from the middle of one source part to the middle of a later one, and over every word:
    /// from the earliest output time of a selected kept sample to the latest.
    func wordSelections() async {
        let count = layout.order.count, allPieces = parts.flatMap(\.pieces)
        var spans: [(first: Int, last: Int)] = [(layout.words(0).first, layout.words(count - 1).last)]
        for first in 0..<count {
            for last in (first + 1)..<max(first + 1, count) { spans.append((layout.words(first).first + 2, layout.words(last).first + 1)) }
        }
        for span in spans {
            cases += 1
            model.clearTimelineRange()
            model.select(model.words[span.first].id)
            model.select(model.words[span.last].id, extend: true)
            let hull = model.words[span.first].start...model.words[span.last].end
            await play("words \(span.first)–\(span.last)", expected: Self.played(hull, allPieces, sample: sample), within: nil)
        }
    }
}

/// Story-clip ranges across layouts (issue #41; PR #43 review rounds 2 and 3): 2 and 3 parts in every play order,
/// touching in the take or apart, at 44.1 and 48 kHz, with part edges on and off the 30 fps grid, and with the part
/// latest in the take ending at the recording's end (PR #43 round 3: it holds the take time reported at the output's
/// end even when another part plays last). On both axes every
/// exact drag (also from the story's outer edges outward), I and O, and ⇧-click with Snapping off (after a drag, into
/// every part's start, middle and end and past both of the story's ends) stays in the part it began in, is at least a
/// frame long and plays from its first kept sample to its last; a click on the tracks or the ruler at a part's start,
/// inside it and at its end draws the playhead there and plays that part; a word selection across parts plays from
/// its earliest output time to its latest; the ends of each axis land at the output's ends, also once the preview
/// reports where it landed; and after a cut the preview carries its playhead into the part it was in. Pure model: no
/// window, a preview that only records seeks and reports where they landed.
@Suite("Story range matrix", .serialized, .offlineFixtures)
@MainActor struct StoryRangeMatrixTests {
    @Test func timelineExposesAnAccessibleJoinMarker() async throws {
        let story = project(try project(), MatrixLayout(order: [1, 0], touching: true, rate: 48_000, shift: 0))
        let model = EditorModel(document: VoxClipDocument(project: story, demo: true), app: try app(), preview: MatrixPreview())
        defer { model.close() }
        await model.start()
        let canvas = TimelineCanvasView(model: model)
        canvas.renderContent()
        canvas.layout()
        let markers = try #require(canvas.accessibilityChildren()).compactMap { $0 as? NSButton }
        let marker = try #require(markers.first { $0.accessibilityLabel() == "Join into part 2" })
        marker.performClick(nil)
        var join = try #require(model.selectedStoryJoin)
        let original = join
        let undo = UndoManager()
        undo.groupsByEvent = false
        model.undoManager = undo
        join.transition = .dipBlack
        undo.beginUndoGrouping()
        model.updateStoryJoin(join)
        undo.endUndoGrouping()
        #expect(model.selectedStoryJoin == join)
        #expect(undo.undoActionName == "Edit join")
        undo.undo()
        #expect(model.selectedStoryJoin == original)
    }

    @Test(arguments: ["full take", "clip", "story"], [false, true])
    func seeksAfterCutUseTheInstalledPreviewClock(_ scope: String, end: Bool) async throws {
        let layout = MatrixLayout(order: [1, 0], touching: true, rate: 48_000, shift: 0)
        var project = project(try project(), layout)
        if scope == "clip" {
            let clip = ClipRange(id: "clip", startWordId: "t10", endWordId: "t19")
            project.edits = ProjectEdits(clips: [clip], activeClipId: clip.id)
        } else if scope == "full take" {
            project.edits = ProjectEdits()
        }
        let engine = MatrixPreview()
        let model = EditorModel(document: VoxClipDocument(project: project, demo: true), app: try app(), preview: engine)
        defer { model.close() }
        await model.start()
        let previous = try #require(engine.timeline)
        let seek = engine.seeks + 1
        model.apply(.cutSelection(ids: ["t15"]), name: "Cut word")
        let next = try #require(model.renderTimeline)
        try #require(next.duration < previous.duration)
        let click = next.duration * 0.8
        let boundarySource = model.scopeBounds.map { model.words[$0.upperBound].end } ?? model.sourceDuration
        let expectedEnd = scope == "story" ? next.duration : next.mapTime(boundarySource)
        let expected = end ? expectedEnd : click
        let source = next.sourceTime(expected)
        engine.beforeUpdate = { [weak engine] in
            guard let engine else { return }
            if end { model.seekTimelineBoundary(end: true) }
            if await engine.waitForSeek(seek, completion: false) {
                #expect(engine.seekTimeline == previous)
                #expect(abs(previous.sourceTime(engine.editedTime) - source) <= 1 / previous.sampleRate)
            } else {
                Issue.record("The seek did not dispatch while the previous plan was installed")
            }
        }
        if !end { model.seekTimeline(click, on: .edited, exact: true) }
        await model.waitForPendingPreviewForAudit()
        engine.beforeUpdate = nil
        #expect(engine.seeks == seek)
        #expect(engine.timeline == next)
        #expect(abs(engine.editedTime - expected) <= 1 / next.sampleRate)
    }

    @Test(arguments: ["new seek", "K", "leave"])
    func interruptedPlayRangeDoesNotResume(_ interruption: String) async throws {
        let engine = MatrixPreview()
        let base = try project()
        let model = EditorModel(document: VoxClipDocument(project: base, demo: true), app: try app(), preview: engine)
        defer { engine.releaseSeek(); model.close() }
        await model.start()
        model.timelineRange = TimelineRange(recording: nil, start: 2, end: 3)
        engine.holdNextSeek = true
        let firstSeek = engine.seeks + 1
        model.playTimelineRange()
        try #require(await engine.waitForSeek(firstSeek, completion: false))

        switch interruption {
        case "new seek":
            model.seekTimeline(4, on: .edited, exact: true)
            try #require(await engine.waitForSeek(firstSeek + 1))
        case "K": model.transport("k")
        default: model.isLeaving = true
        }
        engine.releaseSeek()
        try #require(await engine.waitForSeek(firstSeek))
        #expect(!engine.isPlaying)
        #expect(model.previewStop == nil)
        if interruption == "new seek" { #expect(model.playhead == 4) }
    }

    @Test func playRangeStopsAtOutInsideARestoredCut() async throws {
        let engine = MatrixPreview()
        var base = try project()
        base.edits = ProjectEdits()
        let model = EditorModel(document: VoxClipDocument(project: base, demo: true), app: try app(), preview: engine)
        defer { model.close() }
        await model.start()
        model.apply(.cutSelection(ids: ["t15"]), name: "Cut word")
        await model.waitForPendingPreviewForAudit()
        let cut = try #require(engine.installedTimeline)
        let pieces = TimelinePieces(cut).pieces(on: .source)
        let before = try #require(pieces.last { $0.source.upperBound < 15.4 })
        let after = try #require(pieces.first { $0.source.lowerBound > 15.4 })
        let gap = after.source.lowerBound - before.source.upperBound
        let out = before.source.upperBound + gap * 0.4
        let seek = engine.seeks + 1
        model.apply(.restoreSelection(ids: ["t15"]), name: "Restore word")
        let restored = try #require(model.renderTimeline)
        model.timelineRange = TimelineRange(recording: nil, start: before.source.upperBound - 1, end: out)
        engine.beforeUpdate = { [weak engine, weak model] in
            guard let engine, let model else { return }
            model.playTimelineRange()
            try #require(await engine.waitForSeek(seek))
            await engine.report()
            #expect(engine.isPlaying)
        }
        await model.waitForPendingPreviewForAudit()
        try #require(engine.installedTimeline == restored)

        let between = before.source.upperBound + gap * 0.2
        await engine.report(at: restored.mapTime(between))
        #expect(engine.isPlaying)
        await engine.report(at: restored.mapEndTime(out))
        #expect(!engine.isPlaying)
        #expect(model.previewStop == nil)
    }

    @Test(arguments: [true, false])
    func seeksStillClampToTheNearestKeptTimeAfterAnInstallFails(_ nearEarlier: Bool) async throws {
        let engine = MatrixPreview()
        var base = try project()
        base.edits = ProjectEdits()
        let model = EditorModel(document: VoxClipDocument(project: base, demo: true), app: try app(), preview: engine)
        defer { model.close() }
        await model.start()
        model.apply(.cutSelection(ids: ["t15"]), name: "Cut word")
        await model.waitForPendingPreviewForAudit()
        let installed = try #require(engine.installedTimeline)
        let pieces = TimelinePieces(installed).pieces(on: .source)
        let earlier = try #require(pieces.last { $0.source.upperBound < 15.4 })
        let later = try #require(pieces.first { $0.source.lowerBound > 15.4 })
        let gap = later.source.lowerBound - earlier.source.upperBound
        let source = earlier.source.upperBound + gap * (nearEarlier ? 0.25 : 0.75)
        let sample = 1 / installed.sampleRate
        let expected = nearEarlier ? earlier.edited.upperBound - sample : later.edited.lowerBound

        engine.beforeUpdate = { throw VoxClipError.decodeFailed("Preview failed to update") }
        model.apply(.restoreSelection(ids: ["t15"]), name: "Restore word")
        await model.waitForPendingPreviewForAudit()
        try #require(model.previewError != nil)
        let desired = try #require(model.renderTimeline)
        try #require(desired != installed)
        let seek = engine.seeks + 1
        model.seekTimeline(desired.mapTime(source), on: .edited, exact: true)
        try #require(await engine.waitForSeek(seek))
        #expect(engine.seekTimeline == installed)
        #expect(abs(engine.editedTime - expected) < sample / 2)
    }

    @Test func everyGestureStaysInItsPartIsAFrameOrMoreAndPlaysWhatItMarks() async throws {
        let began = Date(), app = try app(), base = try project()
        var cases = 0, failureCount = 0, kinds: [String: (count: Int, first: String)] = [:]
        for layout in MatrixLayout.all {
            let engine = MatrixPreview()
            let model = EditorModel(document: VoxClipDocument(project: project(base, layout), demo: true), app: app, preview: engine)
            defer { model.close() }
            await model.start()
            engine.timeline = model.renderTimeline
            for axis in [TimelineAxis.edited, .source] {
                model.showsCuts = axis == .source
                let probe = StoryRangeProbe(model: model, engine: engine, layout: layout, axis: axis)
                if probe.parts.count == layout.order.count {
                    probe.checkLayout()
                    await probe.gestures()
                    await probe.ends()
                    if axis == .edited { await probe.wordSelections() }
                }
                cases += probe.cases; failureCount += probe.failureCount
                kinds.merge(probe.kinds) { ($0.count + $1.count, $0.first) }
            }
            model.showsCuts = false
            let probe = StoryRangeProbe(model: model, engine: engine, layout: layout, axis: .edited)
            probe.carries()
            cases += probe.cases; failureCount += probe.failureCount
            kinds.merge(probe.kinds) { ($0.count + $1.count, $0.first) }
        }
        let seconds = Date().timeIntervalSince(began)
        print("Story range matrix: \(cases) cases in \(MatrixLayout.all.count) layouts, \(String(format: "%.2f", seconds)) s")
        let common = kinds.sorted { $0.value.count > $1.value.count }.prefix(30).map { "\($0.value.count)× \($0.key)\n    e.g. \($0.value.first)" }
        #expect(failureCount == 0, "\(failureCount) failures in \(cases) cases. By kind:\n\(common.joined(separator: "\n"))")
    }

    private func app() throws -> AppModel {
        let parent = ProcessInfo.processInfo.environment["VOXCLIP_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("voxclip-story-matrix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Cache"), withIntermediateDirectories: true)
        return AppModel(settingsStore: MatrixSettings(), locations: DataLocations(environment: ["VOXCLIP_DATA_DIR": root.path]))
    }

    /// A 60-second, 30 fps take of 0.8-second words a second apart.
    private func project() throws -> Project {
        let shared = try SharedResources.locate()
        var project = try JSONProjectStore.decode(Data(contentsOf: shared.root.appendingPathComponent("fixtures/projects/interview-take.voxclip")))
        project.media.source.durationSeconds = 60
        project.transcript?.durationSeconds = 60
        project.transcript?.words = (0..<60).map { index in
            TimedWord(id: "t\(index)", text: index % 10 == 9 ? "word." : "word", start: Double(index), end: Double(index) + 0.8)
        }
        return project
    }

    private func project(_ base: Project, _ layout: MatrixLayout) -> Project {
        var project = base
        project.media.source.audio?.sampleRate = layout.rate
        for index in project.transcript?.words.indices ?? 0..<0 {
            project.transcript?.words[index].start += layout.shift
            project.transcript?.words[index].end += layout.shift
        }
        if layout.endsTake, let words = project.transcript?.words.prefix(layout.lastWord + 1), let end = words.last?.end {
            project.transcript?.words = Array(words)
            project.media.source.durationSeconds = end + 0.1
            project.transcript?.durationSeconds = end + 0.1
        }
        let parts = layout.order.map { index -> ClipPart in
            let words = layout.words(index)
            return ClipPart(id: "part-\(index)", startWordId: "t\(words.first)", endWordId: "t\(words.last)")
        }
        let story = ClipRange(id: "story", startWordId: "t\(layout.words(0).first)", endWordId: "t\(layout.words(layout.order.count - 1).last)", parts: parts)
        project.edits = ProjectEdits(cutWordIds: layout.cutWords.map { "t\($0)" }, clips: [story], activeClipId: story.id)
        return project
    }
}
#endif
