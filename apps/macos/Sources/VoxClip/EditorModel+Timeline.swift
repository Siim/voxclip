import Foundation
import VoxClipCore

// The editor's side of the v2 timeline (impl-plan V7a, V7b): which axis it shows, where the
// playhead is on it, and how a time on it maps back to the take.
extension EditorModel {
    /// Source while Show cuts is on, else Edited (notes.md §6).
    var timelineAxis: TimelineAxis { showsCuts ? .source : .edited }

    /// All tracks (issue #136): every lane at full height. Off, the timeline shows the words, the parts and the voice
    /// and collapses the rest to slivers that keep their items. Remembered per project in local settings, never in
    /// the project file.
    var timelineAllTracks: Bool {
        get { app.bool("ui.timeline.allTracks.\(project.id)") }
        set { app.set("ui.timeline.allTracks.\(project.id)", .bool(newValue)) }
    }

    /// The playhead on `axis`: the scope's output time on Edited, take time on Source.
    func timelinePlayhead(on axis: TimelineAxis) -> Double { timelineTime(source: sourceTime, on: axis, edited: playhead) }

    /// The scope's pieces, from the plan the preview and export use.
    var timelinePieces: TimelinePieces { renderTimeline.map(TimelinePieces.init) ?? TimelinePieces([]) }

    /// True while the playhead plays a Voice Lab patch, whose audio is your AI voice rather
    /// than the take: the toolbar's src TC reads "src AI voice" (notes.md §6).
    var playheadInAIVoice: Bool {
        guard let plan = voiceLabPlan else { return false }
        let sample = playhead * plan.sampleRate
        var lower = 0, upper = plan.pieces.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if Double(plan.pieces[middle].outputEndSample) <= sample { lower = middle + 1 } else { upper = middle }
        }
        guard plan.pieces.indices.contains(lower) else { return false }
        let piece = plan.pieces[lower]
        return piece.kind == .synth && Double(piece.outputStartSample) <= sample
    }

    /// How long the axis runs: the scope's output on Edited, the take on Source.
    var recordingTimelineDuration: Double {
        guard hasSeveralRecordings, let clock = recordingClock else { return sourceDuration }
        return Double(clock.totalSamples) / Double(clock.sampleRate)
    }

    func timelineLength(on axis: TimelineAxis) -> Double { axis == .edited ? duration : storyTimeline?.length ?? recordingTimelineDuration }

    func timelineDisplayRange(on axis: TimelineAxis) -> ClosedRange<Double> {
        if storyTimeline != nil { return 0...max(0, timelineLength(on: axis)) }
        if axis == .source, focusesClip, let scopeSourceRange { return scopeSourceRange }
        return 0...max(0, timelineLength(on: axis))
    }

    var timelineOverviewRange: ClosedRange<Double> {
        let full = 0...max(0, recordingTimelineDuration)
        return focusesClip && storyTimeline == nil && !hasSeveralRecordings ? scopeSourceRange ?? full : full
    }

    /// The playhead slider's spoken value (design §5.2), on the axis the timeline shows.
    var timelineAccessibilityValue: String {
        let edited = timelineAxis == .edited
        let cuts: Int = summary.cutWordCount + summary.cutPauseCount
        return timelineValueText(time: timelinePlayhead(on: timelineAxis), total: timelineLength(on: timelineAxis), cuts: cuts, edited: edited)
    }

    /// The take time at `time` on `axis`. An Edited time maps through the scope's plan,
    /// right-continuously across a closed cut, and stays inside the open clip.
    func timelineSourceTime(_ time: Double, on axis: TimelineAxis) -> Double {
        if let storyTimeline {
            if axis == .source { return storyTimeline.sourceTime(time) }
            return renderTimeline?.sourceTime(time.clamped(to: 0...max(0, duration))) ?? storyTimeline.sourceTime(time)
        }
        guard axis == .edited else { return time.clamped(to: 0...max(0, recordingTimelineDuration)) }
        if time <= 0 { return scopeBounds.map { words[$0.lowerBound].start } ?? 0 }
        if time >= duration { return scopeBounds.map { words[$0.upperBound].end } ?? sourceDuration }
        let mapped: Double = renderTimeline?.sourceTime(time) ?? time
        guard let scope = scopeBounds else { return mapped }
        return mapped.clamped(to: words[scope.lowerBound].start...words[scope.upperBound].end)
    }

    /// The take time at `time` on `axis` for an exact position (issue #41: the frame step, the ruler scrub, I and O and
    /// the exact range). On Edited it is the render plan's own mapping, without `timelineSourceTime`'s word clamp, so the
    /// open clip's lead-in before its first word and its tail after its last are reachable; the scope's end is just
    /// after the last sample it plays. Word selection keeps the clamp.
    func timelineExactSourceTime(_ time: Double, on axis: TimelineAxis) -> Double {
        guard axis == .edited, let renderTimeline, duration > 0 else { return timelineSourceTime(time, on: axis) }
        let sample = 1 / renderTimeline.sampleRate
        if time >= duration { return renderTimeline.sourceTime(max(0, duration - sample)) + sample }
        return renderTimeline.sourceTime(max(0, time))
    }

    /// The time on `axis` of the take time `source`: itself on Source, its place in the
    /// scope's output on Edited. `edited`, where it plays, picks the story part a take time two parts share belongs to.
    func timelineTime(source: Double, on axis: TimelineAxis, edited: Double? = nil) -> Double {
        axis == .edited ? edited ?? renderTimeline?.mapTime(source) ?? source : storyTimeline?.time(forSource: source, edited: edited) ?? source
    }

    /// The open clip's opening lead-in (ADR-R48), if it has one.
    var scopeLeadIn: Double? { project.edits.clips.first { $0.id == project.edits.activeClipId }?.leadInSeconds }

    /// The open clip's take range (its words plus the planner's lead and tail), or nil on Full Take.
    var scopeSourceRange: ClosedRange<Double>? {
        guard let bounds = scopeBounds,
              let times = try? clipTimes(words, startIndex: bounds.lowerBound, endIndex: bounds.upperBound, leadIn: scopeLeadIn) else { return nil }
        return times.start...max(times.start, times.end)
    }

    /// The open clip's In and Out on `axis` (notes.md §6), or nil on Full Take. Edited runs
    /// from the scope's first output sample to its last.
    func timelineInOut(on axis: TimelineAxis) -> ClosedRange<Double>? {
        if storyTimeline != nil { return 0...max(0, timelineLength(on: axis)) }
        guard let source = scopeSourceRange else { return nil }
        return axis == .edited ? 0...max(0, duration) : source
    }

    /// Source view's removed ranges in the scope (notes.md §6): take time between In and Out,
    /// or in the whole take on Full Take, that no piece plays: cut words, and the cut part of
    /// a cut pause (the planner keeps a little of it, so one can end just inside Out).
    func timelineRemovedRanges(_ pieces: TimelinePieces) -> [Range<Double>] {
        pieces.gaps(within: scopeSourceRange.map { $0.lowerBound..<$0.upperBound } ?? 0..<max(0, recordingTimelineDuration),
                    minimum: TimelineContent.removedFloor)
    }

    /// The scope's kept words in take time, in order: A1's stand-in when there is no
    /// waveform (design §5.4.10).
    var timelineKeptWords: [Range<Double>] {
        let indices = scopeBounds ?? 0...max(0, words.count - 1)
        guard !words.isEmpty else { return [] }
        return words[indices].filter { !cutWordIDs.contains($0.id) && $0.end > $0.start }.map { $0.start..<$0.end }
    }

    /// The selection's take range: its words and pauses, or nil when nothing is selected.
    var selectionSourceRange: ClosedRange<Double>? {
        // Read observable collections once per selection frame, rather than once per ID.
        let words = words, wordIndex = wordIndex, pauseIndex = pauseIndex
        var lower = Double.infinity, upper = -Double.infinity
        for id in selectedWordIDs {
            guard let index = wordIndex[id] else { continue }
            lower = min(lower, words[index].start); upper = max(upper, words[index].end)
        }
        for id in selectedPauseIDs {
            guard let pause = pauseIndex[id] else { continue }
            lower = min(lower, pause.start); upper = max(upper, pause.end)
        }
        return lower <= upper ? lower...upper : nil
    }

    /// The selection on `axis`: the exact range when there is one, else the selected words and
    /// pauses, or nil when nothing is selected.
    func timelineSelection(on axis: TimelineAxis) -> ClosedRange<Double>? {
        guard let source = timelineRangeSource ?? selectionSourceRange else { return nil }
        if let storyTimeline {
            // A part the selection only touches, as one touching it in the take does, holds none of it.
            let sample = 1 / (renderTimeline?.sampleRate ?? 48_000), point = source.upperBound - source.lowerBound <= sample
            let spans = storyTimeline.parts.compactMap { part -> ClosedRange<Double>? in
                let lower = max(source.lowerBound, part.take.lowerBound), upper = min(source.upperBound, part.take.upperBound)
                guard point ? lower <= upper : upper - lower > sample else { return nil }
                if axis == .source { return (lower - part.offset)...(upper - part.offset) }
                guard let start = storyOutputTime(lower, in: part), let end = storyOutputTime(upper, in: part) else { return nil }
                return min(start, end)...max(start, end)
            }
            return spans.first.flatMap { first in spans.last.map { first.lowerBound...max(first.lowerBound, $0.upperBound) } }
        }
        let lower = timelineTime(source: source.lowerBound, on: axis), upper = timelineTime(source: source.upperBound, on: axis)
        return lower...max(lower, upper)
    }

    /// The proposal's pending changes on `axis`, from each one's first word to its last: the ruler's
    /// `change.add` bars, as the transcript's overview ruler marks them.
    func timelinePendingChanges(on axis: TimelineAxis) -> [ClosedRange<Double>] {
        pendingChangeSpans.map { span in
            let lower = timelineTime(source: span.lowerBound, on: axis), upper = timelineTime(source: span.upperBound, on: axis)
            return lower...max(lower, upper)
        }
    }

    /// The scope's start and end as the timeline seeks to them (Home and End). A story's are its output's own ends.
    func seekTimelineBoundary(end: Bool) {
        if storyTimeline != nil {
            seekTimeline(end ? duration : 0, on: .edited, exact: true)
            return
        }
        let source: Double
        if let bounds = scopeBounds { source = end ? words[bounds.upperBound].end : words[bounds.lowerBound].start }
        else { source = end ? sourceDuration : 0 }
        seek(source: source)
    }

    /// Seeks to `time` on the displayed axis: `exact` (a frame step, the ruler) without the word clamp on Edited. An
    /// exact Edited seek goes to that output time itself; the take time only names what plays there. Mapped back from
    /// the take, the end of a story part that ends where another, played earlier, starts would land in that other part.
    /// A story's Edited time has no word clamp, so every seek there is exact, and a time on its Source axis, with the
    /// parts in play order, plays in the part shown there, so the axis ends where the output ends. `scrub` makes it a
    /// step of a ruler or overview scrub (`scrubPreview`).
    func seekTimeline(_ time: Double, on axis: TimelineAxis, exact: Bool = false, scrub: PreviewScrub? = nil) {
        let exact = exact || storyTimeline != nil
        let sourceEdited = axis == .source ? storyTimeline.flatMap { storyEditedTime(time, layout: $0) } : nil
        let source = exact ? timelineExactSourceTime(time, on: axis) : timelineSourceTime(time, on: axis)
        if hasSeveralRecordings, let clock = recordingClock,
           let local = clock.localTime(source), transcriptRecordingScope != .recording(local.key) {
            let word = words.first { $0.end > source && clock.region(of: $0.id)?.key == local.key }
            chooseRecordingTranscript(.recording(local.key), scrollTo: word?.id)
        }
        if renderTimeline != nil, exact && axis == .edited || sourceEdited != nil { seek(edited: sourceEdited ?? time, source: source, scrub: scrub) }
        else { seek(source: source, scrub: scrub) }
    }

    /// Where `time` on a story's Source axis plays on the output: in the part shown there (the last one at or past the
    /// axis's end), so a time at a part's end plays at that part's end on the output, never where a part that touches
    /// it in the take starts. Nil on the project clock, whose Source axis is the take itself.
    private func storyEditedTime(_ time: Double, layout: StoryTimelineLayout) -> Double? {
        guard !layout.usesRecordingClock,
              let part = layout.parts.first(where: { time < $0.display.upperBound }) ?? layout.parts.last else { return nil }
        return storyOutputTime((time + part.offset).clamped(to: part.take.lowerBound...part.take.upperBound), in: part)
    }

    /// The take span story `part` plays from start to end on the output: its take, or from its first kept sample to the
    /// end of its last where its first or last word is cut.
    func storyKeptSpan(_ part: StoryTimelineLayout.Part) -> ClosedRange<Double>? {
        guard let edited = part.edited, let renderTimeline else { return nil }
        let sample = 1 / renderTimeline.sampleRate, take = part.take
        let first = renderTimeline.sourceTime(edited.lowerBound)
        let last = renderTimeline.sourceTime(max(edited.lowerBound, edited.upperBound - sample)) + sample
        let lower = first <= take.lowerBound + sample ? take.lowerBound : min(first, take.upperBound)
        return lower...max(lower, last >= take.upperBound - sample ? take.upperBound : last)
    }

    /// Where the take time `take` in story `part` plays on the output, inside the part: its start or end at or past its
    /// first or last kept sample (a time in a cut first or last word maps to a seam the plan may play in another part).
    func storyOutputTime(_ take: Double, in part: StoryTimelineLayout.Part) -> Double? {
        guard let edited = part.edited, let renderTimeline, let kept = storyKeptSpan(part) else { return nil }
        let sample = 1 / renderTimeline.sampleRate
        if take >= kept.upperBound - sample { return edited.upperBound }
        if take <= kept.lowerBound + sample { return edited.lowerBound }
        return renderTimeline.mapTime(take).clamped(to: edited.lowerBound...edited.upperBound)
    }

    /// Seeks the preview to `edited` on the output clock (clamped to it), where the take time `source` plays.
    private func seek(edited: Double, source: Double, scrub: PreviewScrub?) {
        let edited = edited.clamped(to: 0...max(0, duration))
        if let scrub { scrubPreview(edited: edited, source: source, scrub) } else { seekPreview(edited: edited, source: source) }
    }

    /// Shared word selection with the transcript. Edited endpoints map through the render
    /// plan; words and cut pauses between them remain selected across folded cuts. Only
    /// original transcript IDs enter this set (proposal/inserted display runs never do).
    @discardableResult
    func selectTimeline(from anchor: Double, to head: Double, on axis: TimelineAxis, snap: Bool) -> ClosedRange<Double>? {
        guard anchor.isFinite, head.isFinite, !words.isEmpty else { return nil }
        let limit = max(0, timelineLength(on: axis))
        let lower = min(anchor, head).clamped(to: 0...limit)
        let upper = max(anchor, head).clamped(to: 0...limit)
        if let storyTimeline { return selectStoryTimeline(lower...upper, on: axis, layout: storyTimeline, snap: snap) }
        let sourceLower = timelineSourceTime(lower, on: axis)
        // An Edited seam is right-continuous for seeking. A selection ending at it owns
        // the word on the left, not the first word after the closed cut.
        let lastSample = axis == .edited && upper > lower ? max(lower, upper - 1 / (renderTimeline?.sampleRate ?? 48_000)) : upper
        let sourceUpper = timelineSourceTime(lastSample, on: axis)
        // A drag entirely within a known pause selects that pause, not the nearest spoken word.
        if upper > lower, let pause = pause(at: sourceLower), sourceLower < pause.end, sourceUpper <= pause.end {
            selectedWordIDs = []; selectedPauseIDs = [pause.id]
            return snap ? timelineSelection(on: axis) : lower...upper
        }
        let first: Int?, last: Int?
        if snap {
            first = timelineSelectionBoundary(source: sourceLower, start: true, on: axis)
            last = timelineSelectionBoundary(source: sourceUpper, start: false, on: axis)
        } else if !timelineWordsInOrder {
            first = words.firstIndex { $0.end > sourceLower }
            last = words.lastIndex { $0.start < sourceUpper }
        } else {
            // The first word ending past the drag's start and the last starting before its end.
            let words = words
            let pastLower = firstTimelineWord(in: 0..<words.count) { words[$0].end > sourceLower }
            let pastUpper = firstTimelineWord(in: 0..<words.count) { words[$0].start >= sourceUpper }
            first = pastLower < words.count ? pastLower : nil
            last = pastUpper > 0 ? pastUpper - 1 : nil
        }
        guard let first, let last else {
            selectedWordIDs = []; selectedPauseIDs = []
            return nil
        }
        let span: ClosedRange<Int>
        if first <= last { span = first...last }
        else if let word = word(at: (sourceLower + sourceUpper) / 2, nearest: true), let index = index(word.id) { span = index...index }
        else { return nil }
        let words = words, pauses = pauseByAfterIndex
        selectedWordIDs = Set(words[span].map(\.id))
        selectedPauseIDs = Set(span.dropLast().compactMap { pauses[$0]?.id })
        return snap ? timelineSelection(on: axis) : lower...upper
    }

    private func selectStoryTimeline(_ selection: ClosedRange<Double>, on axis: TimelineAxis, layout: StoryTimelineLayout, snap: Bool) -> ClosedRange<Double>? {
        let words = words, pauses = pauseByAfterIndex
        guard let bounds = scopePartBounds else { return nil }
        let epsilon = 1 / (renderTimeline?.sampleRate ?? 48_000)
        var ids: Set<String> = [], pauseIDs: Set<String> = []
        for part in layout.parts {
            guard let span = axis == .source ? part.display : part.edited else { continue }
            let lower = max(selection.lowerBound, span.lowerBound), upper = min(selection.upperBound, span.upperBound)
            guard lower < upper || (selection.lowerBound == selection.upperBound && span.contains(lower) && lower == upper) else { continue }
            let last = max(lower, upper - epsilon)
            let start = axis == .source ? lower + part.offset : timelineSourceTime(lower, on: axis)
            let end = axis == .source ? last + part.offset : timelineSourceTime(last, on: axis)
            let indices = bounds[part.position]
            let selected = indices.filter { words[$0].end > start && words[$0].start <= end }
            if let first = selected.first, let last = selected.last {
                ids.formUnion(words[first...last].map(\.id))
                pauseIDs.formUnion((first..<last).compactMap { pauses[$0]?.id })
            } else if let pause = pause(at: start), end <= pause.end, indices.contains(pause.afterIndex), indices.contains(pause.afterIndex + 1) {
                pauseIDs.insert(pause.id)
            }
        }
        selectedWordIDs = ids; selectedPauseIDs = pauseIDs
        return snap ? timelineSelection(on: axis) : selection
    }

    /// The word nearest `source` by its start (`start`) or end among those the axis shows (on Edited, the uncut ones in the
    /// scope), the first one on a tie. When starts and ends both run in time order (`timelineWordsInOrder`), a binary
    /// search finds where `source` falls, and the answer is the nearest shown word on one side or the other.
    private func timelineSelectionBoundary(source: Double, start: Bool, on axis: TimelineAxis) -> Int? {
        // Snapshot once: per-word Observation reads dominate an hour-long drag otherwise.
        let words = words, cuts = cutWordIDs
        guard !words.isEmpty else { return nil }
        let scope = axis == .edited ? scopeBounds ?? 0...(words.count - 1) : 0...(words.count - 1)
        func time(_ index: Int) -> Double { start ? words[index].start : words[index].end }
        func shown(_ index: Int) -> Bool { axis == .source || !cuts.contains(words[index].id) }
        guard timelineWordsInOrder else {
            // Out of order, the full scan answers.
            var best: Int?, distance = Double.infinity
            for index in scope where shown(index) {
                let candidate = abs(time(index) - source)
                if best == nil || candidate < distance { best = index; distance = candidate }
            }
            return best
        }
        let split = firstTimelineWord(in: scope.lowerBound..<(scope.upperBound + 1)) { time($0) >= source }
        var probes = 0
        defer {
            #if DEBUG
            selectionBoundaryProbesForAudit += probes
            #endif
        }
        // Past `source`, the first shown word is the nearest, and the first among equals.
        var right: Int? = split
        while let index = right, index <= scope.upperBound, !shown(index) { probes += 1; right = index + 1 }
        if let index = right, index > scope.upperBound { right = nil }
        // Before it, the last shown word is the nearest; on a tie the first shown word with the same time wins.
        var left: Int? = split - 1
        while let index = left, index >= scope.lowerBound, !shown(index) { probes += 1; left = index - 1 }
        if let index = left, index < scope.lowerBound { left = nil }
        if let found = left {
            var index = found - 1
            while index >= scope.lowerBound, time(index) == time(found) {
                probes += 1
                if shown(index) { left = index }
                index -= 1
            }
        }
        switch (left, right) {
        case let (left?, right?): return source - time(left) <= time(right) - source ? left : right
        case let (left?, nil): return left
        case let (nil, right?): return right
        case (nil, nil): return nil
        }
    }

    /// Whether every word starts and ends at or after the one before it, read once per project change. Validation orders
    /// starts but lets a word end before the one before it ends; the searches here need both in order.
    private var timelineWordsInOrder: Bool {
        let words = words
        if let memo = timelineWordsInOrderMemo, memo.revision == projectRevision, memo.count == words.count { return memo.inOrder }
        let inOrder = zip(words, words.dropFirst()).allSatisfy { $0.start <= $1.start && $0.end <= $1.end }
        timelineWordsInOrderMemo = (projectRevision, words.count, inOrder)
        return inOrder
    }

    /// The first index in `range` where `isPast` holds, for a test that is false and then true along words in time order;
    /// `range.upperBound` when it never holds.
    private func firstTimelineWord(in range: Range<Int>, where isPast: (Int) -> Bool) -> Int {
        var lower = range.lowerBound, upper = range.upperBound
        while lower < upper {
            #if DEBUG
            selectionBoundaryProbesForAudit += 1
            #endif
            let middle = (lower + upper) / 2
            if isPast(middle) { upper = middle } else { lower = middle + 1 }
        }
        return lower
    }

    /// Timeline navigation is confined to the active tab's scope. Edited skips folded
    /// words when moving the caret; an extended range still owns their original IDs.
    func stepTimeline(_ direction: Int, sentence: Bool, anchor: String? = nil, head: String? = nil) -> String? {
        guard !words.isEmpty else { return nil }
        let scope = scopeBounds ?? 0...(words.count - 1)
        let visible = scope.filter { timelineAxis == .source || !cutWordIDs.contains(words[$0].id) }
        guard !visible.isEmpty else { return nil }
        let selected = selectedIDs
        let current = head.flatMap(index) ?? (direction < 0 ? selected.first.flatMap(index) : selected.last.flatMap(index))
            ?? word(at: sourceTime, nearest: true).flatMap { index($0.id) } ?? scope.lowerBound
        var position = current
        repeat {
            let candidates = direction < 0 ? visible.last(where: { $0 < position }) : visible.first(where: { $0 > position })
            guard let next = candidates else { break }
            position = next
            if !sentence || (direction < 0 ? position == scope.lowerBound || TranscriptParagraphs.endsSentence(words[position - 1].text) : TranscriptParagraphs.endsSentence(words[position].text)) { break }
        } while true
        position = position.clamped(to: scope)
        if let anchor, let anchorIndex = index(anchor) {
            let start = anchorIndex.clamped(to: scope)
            let span = min(start, position)...max(start, position)
            selectedWordIDs = Set(words[span].map(\.id))
            selectedPauseIDs = Set(span.dropLast().compactMap { pauseByAfterIndex[$0]?.id }.filter(cutPauseIDs.contains))
            if !isPlaying { seek(source: words[position].start) }
        } else { select(words[position].id) }
        return words[position].id
    }

    /// The word a drag of the open clip's In (`start`) or Out to `time` on `axis` lands on:
    /// the nearest word boundary to the take time there, kept on its side of the other edge.
    func timelineTrimIndex(_ clip: ClipRange, start: Bool, time: Double, on axis: TimelineAxis, snap: Bool = true) -> Int? {
        let source = timelineSourceTime(time, on: axis)
        let target = snap ? trimIndex(start: start, source: source) : (word(at: source) ?? word(at: source, nearest: true)).flatMap { index($0.id) }
        guard let candidate = target,
              let lower = index(clip.startWordId), let upper = index(clip.endWordId) else { return nil }
        return start ? candidate.clamped(to: 0...upper) : candidate.clamped(to: lower...(words.count - 1))
    }

    /// Restores the cut at `time` on `axis`, as a double-click on a cut does, in one "Restore
    /// cut" step. On Source it is the cut word or pause there. On Edited a cut is closed to a
    /// seam, so it is everything cut at the seam nearest `time`, within `tolerance` seconds.
    func restoreCut(at time: Double, on axis: TimelineAxis, tolerance: Double) {
        var ids: [String] = []
        if axis == .source {
            let source = timelineSourceTime(time, on: axis)
            if let word = word(at: source), cutWordIDs.contains(word.id) { ids.append(word.id) }
            if let pause = pause(at: source), cutPauseIDs.contains(pause.id) { ids.append(pause.id) }
        } else if let gap = timelineSeamGap(near: time, within: tolerance) {
            ids = cutIDs(overlapping: gap)
        }
        guard !ids.isEmpty else { return }
        apply(.restoreSelection(ids: ids), name: "Restore cut")
    }

    /// The take time a closed cut leaves out on Edited, between the pieces either side of
    /// the seam nearest `time` within `tolerance` seconds, or nil when no seam is that near.
    func timelineSeamGap(near time: Double, within tolerance: Double) -> Range<Double>? {
        guard tolerance > 0 else { return nil }
        let pieces = timelinePieces
        var nearest: (distance: Double, gap: Range<Double>)?
        // Pieces butt on Edited, so both pieces of a seam in reach overlap the reach.
        for index in pieces.indices(overlapping: (time - tolerance)..<(time + tolerance), on: .edited).dropFirst() {
            let before = pieces.pieces[index - 1], after = pieces.pieces[index]
            let distance = abs(after.edited.lowerBound - time)
            guard distance <= tolerance, pieces.isSeam(at: index), !pieces.isPartSeam(at: index), before.source.upperBound <= after.source.lowerBound,
                  nearest.map({ distance < $0.distance }) ?? true else { continue }
            nearest = (distance, before.source.upperBound..<after.source.lowerBound)
        }
        return nearest?.gap
    }

    /// The cut words and pauses that overlap `range` in take time, in take order.
    func cutIDs(overlapping range: Range<Double>) -> [String] {
        func first<T>(_ items: [T], end: (T) -> Double) -> Int {
            var lower = 0, upper = items.count
            while lower < upper { let middle = (lower + upper) / 2; if end(items[middle]) <= range.lowerBound { lower = middle + 1 } else { upper = middle } }
            return lower
        }
        let words = words
        var ids: [String] = []
        for word in words[first(words, end: \.end)...] {
            guard word.start < range.upperBound else { break }
            if cutWordIDs.contains(word.id) { ids.append(word.id) }
        }
        for pause in pauses[first(pauses, end: \.end)...] {
            guard pause.start < range.upperBound else { break }
            if cutPauseIDs.contains(pause.id) { ids.append(pause.id) }
        }
        return ids
    }

    /// The CC lane's cues on `axis` (notes.md §6, impl-plan V9) from the preview's caption
    /// pages, with `removed` (Source's cut ranges) inside them. A page's words map through the
    /// scope's current plan by their ids, so a cut shows before the preview has
    /// laid the captions out again; a page of AI-voice words keeps the layout's own times.
    /// Pages outside the open clip (a layout from before a tab switch) are left out.
    func timelineCaptionCues(on axis: TimelineAxis, removed: [Range<Double>] = []) -> [TimelineCue] {
        guard activeCaptions.styleId != "off" else { return [] }
        let scope = scopeSourceRange
        var pages: [TimelineCaptions.Page] = []
        pages.reserveCapacity(captionPages.count)
        for page in captionPages {
            let visibleWords = page.words.filter { word in
                guard let index = wordIndex[word.id] else { return true }
                if cutWordIDs.contains(word.id) { return false }
                guard let scope else { return true }
                return words[index].end > scope.lowerBound && words[index].start < scope.upperBound
            }
            guard let first = visibleWords.first, let last = visibleWords.last else { continue }
            let text = visibleWords.map(\.text).joined(separator: " ")
            if let lower = wordIndex[first.id], let upper = wordIndex[last.id] {
                let start = words[lower].start, end = max(start, words[upper].end)
                if let scope, end <= scope.lowerBound || start >= scope.upperBound { continue }
                let editedStart = timelineTime(source: start, on: .edited), editedEnd = timelineTime(source: end, on: .edited)
                pages.append(.init(edited: editedStart..<max(editedStart, editedEnd), source: start..<end, text: text))
            } else {
                let start = timelineSourceTime(page.start, on: .edited), end = timelineSourceTime(max(page.start, page.end), on: .edited)
                pages.append(.init(edited: page.start..<max(page.start, page.end), source: start..<max(start, end), text: text))
            }
        }
        return TimelineCaptions.cues(pages, on: axis, removed: removed)
    }

    /// Where V1's filmstrip reads its frames (impl-plan V9), or nil when it has none: a demo,
    /// media that is missing or unreadable, or a take without video.
    var timelineFilmstripSource: FilmstripSource? {
        guard !document.demo, mediaResolved, !mediaUnreadable, project.media.source.video != nil else { return nil }
        var result = FilmstripSource(url: sourceURL, contentKey: project.media.source.contentKey, cache: app.locations.cache)
        if project.media.spokenSources != nil {
            result.clock = ProjectClock.build(project)
            result.recordings = verifiedRecordingFiles
        }
        return result
    }

    /// V1's name strip (notes.md §6): the end of the take's file name, as "…0075_D".
    var timelineMediaName: String {
        let stem = (URL(fileURLWithPath: project.media.source.absolutePath, isDirectory: false).lastPathComponent as NSString).deletingPathExtension
        return stem.count > 7 ? "\u{2026}" + String(stem.suffix(6)) : stem
    }

    /// Every clip and suggestion in take time for the overview strip (notes.md §6), in
    /// Explorer order.
    var timelineOverviewClips: [TimelineOverviewClip] {
        let open = activeClip?.id
        return sortedClips.flatMap { clip -> [TimelineOverviewClip] in
            if (focusesClip || storyTimeline != nil) && clip.id != open { return [] }
            guard let number = clipNumber(clip.id), let parts = clip.playPartIndices(in: words) else { return [] }
            return parts.enumerated().map { position, bounds in
                let start = words[bounds.lowerBound].start, end = max(start, words[bounds.upperBound].end)
                return TimelineOverviewClip(id: clip.id, source: start...end, number: clip.parts == nil ? number : position + 1,
                                            open: clip.id == open, proposal: isSuggestion(clip.id), partIndex: clip.parts == nil ? nil : position)
            }
        }
    }
}

/// A clip or suggestion as the overview strip draws it.
struct TimelineOverviewClip: Equatable {
    let id: String
    let source: ClosedRange<Double>
    let number: Int
    /// The open tab's clip: drawn brighter.
    let open: Bool
    /// A suggestion not yet kept: drawn dashed.
    let proposal: Bool
    var partIndex: Int? = nil
}
