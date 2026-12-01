/// Tagged timeline for a later native Media consumer. Existing Media requests still use EditPlan.
public enum RenderTimeline: Sendable, Equatable {
    case legacy(EditPlan)
    case voiceLab(VoiceLabOutputPlan)

    public var outputSamples: Int64 {
        switch self { case .legacy(let plan): plan.outputSamples; case .voiceLab(let plan): plan.outputSamples }
    }
    public var sampleRate: Double {
        switch self { case .legacy(let plan): plan.sampleRate; case .voiceLab(let plan): plan.sampleRate }
    }
    public var duration: Double { Double(outputSamples) / sampleRate }
    public func sourceTime(_ edited: Double) -> Double {
        switch self { case .legacy(let plan): plan.sourceTime(edited); case .voiceLab(let plan): plan.sourceTime(edited) }
    }
    public func mapTime(_ source: Double) -> Double {
        switch self { case .legacy(let plan): plan.mapTime(source); case .voiceLab(let plan): plan.mapTime(source) }
    }
    /// A half-open range ends on the source piece to its left, which may play later than its neighbour.
    public func mapEndTime(_ source: Double) -> Double {
        switch self { case .legacy(let plan): plan.mapTime(source, end: true); case .voiceLab(let plan): plan.mapTime(source, end: true) }
    }

    /// Maps a seek from the editor's clock to the preview's installed clock. In a gap, use the
    /// nearest kept edge. A range stop uses the left side of a seam, not the next piece's start.
    public func seekTime(_ edited: Double, on installed: RenderTimeline, rangeEnd: Bool = false) -> Double {
        guard self != installed else { return edited }
        let endsOutput = edited >= duration
        let useLeft = rangeEnd || endsOutput
        var source = sourceTime(edited)
        if useLeft, let piece = TimelinePieces(self).pieces.last(where: { $0.edited.lowerBound < edited }),
           abs(piece.edited.upperBound - edited) < 0.5 / sampleRate {
            source = piece.source.upperBound
        }
        let pieces = TimelinePieces(installed).pieces(on: .source)
        var nearest = 0.0
        var distance = Double.infinity
        for piece in pieces where !piece.source.isEmpty {
            let upper = piece.edited.upperBound
            let lastSample = max(piece.edited.lowerBound, upper - 1 / installed.sampleRate)
            let leftEdge = rangeEnd || (endsOutput && upper == installed.duration) ? upper : lastSample
            if useLeft && piece.source.upperBound == source { return leftEdge }
            if piece.source.contains(source) {
                let mapped = installed.mapTime(source)
                return min(max(mapped, piece.edited.lowerBound), rangeEnd ? upper : lastSample)
            }
            let before = source < piece.source.lowerBound
            let edge = before ? piece.source.lowerBound : piece.source.upperBound
            let gap = abs(source - edge)
            if gap < distance {
                distance = gap
                nearest = before ? piece.edited.lowerBound : leftEdge
            }
        }
        return nearest
    }

    /// Where a playhead at `edited` on this output plays on `next`, the output after a project change (the preview
    /// carries its playhead over): at the same take time, in the story part it played in. The output's start and end
    /// (the end within half a sample, as the plan rounds) stay its start and end, and a take time the change cut plays
    /// from the next sample that part keeps (its end past them), never where a part earlier in the take ends.
    public func carry(_ edited: Double, to next: RenderTimeline) -> Double {
        guard edited > 0 else { return 0 }
        let sample = Int64(EditingPrimitives.jsRound(edited * sampleRate))
        guard sample < outputSamples else { return next.duration }
        let source = sourceTime(edited), mapped = next.mapTime(source)
        guard let part = partSpans.first(where: { $0.output.contains(sample) }) else { return mapped }
        // The part after the change is the one whose take span shares most with it (parts never overlap in the take).
        func shared(_ take: ClosedRange<Double>) -> Double { min(take.upperBound, part.take.upperBound) - max(take.lowerBound, part.take.lowerBound) }
        guard let after = next.partSpans.max(by: { shared($0.take) < shared($1.take) }), shared(after.take) > 0 else { return mapped }
        let start = Double(after.output.lowerBound) / next.sampleRate, end = Double(after.output.upperBound) / next.sampleRate
        if source <= after.take.lowerBound { return start }
        if source >= after.take.upperBound { return end }
        return min(max(mapped, start), end)
    }

    /// A story's parts in play order: each one's output samples and the take span it plays, from its first kept
    /// sample to the end of its last. Empty outside a story.
    private var partSpans: [(output: Range<Int64>, take: ClosedRange<Double>)] {
        let seams = switch self { case .legacy(let plan): plan.partSeams; case .voiceLab(let plan): plan.partSeams }
        guard !seams.isEmpty else { return [] }
        let bounds = [0] + seams + [outputSamples]
        return zip(bounds, bounds.dropFirst()).compactMap { start, end in
            guard end > start else { return nil }
            let first = sourceTime(Double(start) / sampleRate), last = sourceTime(Double(end - 1) / sampleRate) + 1 / sampleRate
            return (start..<end, first...max(first, last))
        }
    }
}
