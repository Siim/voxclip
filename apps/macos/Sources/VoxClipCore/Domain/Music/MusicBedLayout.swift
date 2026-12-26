import Foundation

/// What the Mac bed renderer plays where (doc/spec/music.md §4): its length and clock, how much of the track it decodes,
/// the trim, loop or segments, and each passage's own fade and hand-off weight at a frame. `MusicBedRenderer`, `MusicBedPlan`
/// and the pipeline call these, and so does a music placement check, so "exact" means what the renderer does.
public enum MusicBedLayout {
    /// The bed's sample rate.
    public static let rate = 48_000.0

    /// The bed's frames for a rendered length of `seconds`; nil when that is no number of frames (not finite, below zero,
    /// or more than an Int holds). Where there is a length limit, check it on the seconds first.
    public static func outputFrames(seconds: Double) -> Int? {
        let frames = (seconds * rate).rounded()
        guard frames.isFinite, frames >= 0 else { return nil }
        return Int(exactly: frames)
    }

    /// How far into the track the renderer decodes for a bed of `durationSeconds` (it reads 0.05 s more).
    public static func decodeSeconds(_ entry: ProjectMusic, durationSeconds: Double) -> Double {
        let referenceEnd = entry.startOffsetSeconds + durationSeconds
        let segmentEnd = entry.segments?.map { segment in
            segment.loop ? entry.asset.durationSeconds : segment.songFromSeconds + segment.lengthSeconds
        }.max() ?? 0
        return max(referenceEnd, segmentEnd)
    }

    /// The pieces `pieces` makes, counted without making any (a placement counts before it lays a bed out to check it):
    /// each segment from its own start and length, as `MusicMix.segmentPieces` places it, each loop with its first
    /// piece's own overlap, rounded up. Exactly the number made.
    public static func pieceCount(_ entry: ProjectMusic, trackFrames: Int, outputFrames: Int, rate: Double,
                                  mapTime: (Double) -> Double) -> Int {
        if let segments = entry.segments {
            guard trackFrames >= 4 else { return 0 }
            let frames = min(Int((entry.asset.durationSeconds * rate).rounded()), trackFrames)
            let crossfade = Int((MusicMix.loopCrossfadeSeconds * rate).rounded())
            var total = 0
            for segment in segments {
                let start = Int((mapTime(segment.anchorSeconds) * rate).rounded())
                let offset = Int((segment.songFromSeconds * rate).rounded())
                guard start >= 0, start < outputFrames, offset >= 0, offset < frames else { continue }
                let length = Int((min(segment.lengthSeconds, Double(outputFrames - start) / rate + 2) * rate).rounded())
                guard length > 0 else { continue }
                total += segment.loop
                    ? loopPieceCount(trackFrames: frames, offsetFrames: offset, outputFrames: length, crossfadeFrames: crossfade) : 1
            }
            return total
        }
        return loopPieceCount(trackFrames: trackFrames, offsetFrames: firstFrame(entry, trackFrames: trackFrames, rate: rate),
                              outputFrames: outputFrames, crossfadeFrames: Int(MusicMix.loopCrossfadeSeconds * rate))
    }

    /// How many pieces `MusicMix.loopPieces` makes for the same numbers: the first from the offset; the second overlaps
    /// it by up to half its length; every later one adds the track less its crossfade, the last one cut at the end.
    static func loopPieceCount(trackFrames: Int, offsetFrames: Int, outputFrames: Int, crossfadeFrames: Int) -> Int {
        guard trackFrames >= 4, outputFrames > 0, offsetFrames >= 0, offsetFrames < trackFrames else { return 0 }
        let first = min(trackFrames - offsetFrames, outputFrames)
        guard first < outputFrames else { return 1 }
        let crossfade = max(1, min(crossfadeFrames, trackFrames / 4))
        let secondEnd = first - min(crossfade, first / 2) + trackFrames
        guard secondEnd < outputFrames else { return 2 }
        let step = trackFrames - crossfade
        return 2 + (outputFrames - secondEnd + step - 1) / step
    }

    /// The frame of the track a whole bed starts on: its start offset, inside the decoded track.
    public static func firstFrame(_ entry: ProjectMusic, trackFrames: Int, rate: Double) -> Int {
        let offsetFrames = Int((entry.startOffsetSeconds * rate).rounded())
        return min(offsetFrames, max(0, trackFrames - 1))
    }

    /// The passages of a bed: a whole bed trimmed or looped from its start offset, or the edited segments.
    public enum Pieces: Sendable, Equatable {
        case loop([MusicMix.LoopPiece])
        case segments([MusicMix.SegmentPlacement])
    }

    /// What a bed of `outputFrames` plays from a decoded track of `trackFrames`; nil when the track is too short to use.
    /// `mapTime` takes a segment's anchor (source seconds) to the bed's seconds.
    public static func pieces(_ entry: ProjectMusic, trackFrames: Int, outputFrames: Int, rate: Double,
                              mapTime: (Double) -> Double) -> Pieces? {
        if let segments = entry.segments {
            guard trackFrames >= 4 else { return nil }
            let assetFrames = Int((entry.asset.durationSeconds * rate).rounded())
            return .segments(MusicMix.segmentPieces(segments, trackFrames: min(assetFrames, trackFrames), outputFrames: outputFrames,
                                                    rate: rate, mapTime: mapTime))
        }
        let pieces = MusicMix.loopPieces(trackFrames: trackFrames, offsetFrames: firstFrame(entry, trackFrames: trackFrames, rate: rate),
                                         outputFrames: outputFrames, crossfadeFrames: Int(MusicMix.loopCrossfadeSeconds * rate))
        return pieces.isEmpty ? nil : .loop(pieces)
    }

    /// A whole bed's fade at output `frame`, over a bed of `outputFrames`.
    public static func bedFade(atFrame frame: Int, outputFrames: Int, rate: Double, fadeIn: Double, fadeOut: Double) -> Double {
        MusicMix.fadeFactor(at: Double(frame) / rate, duration: Double(outputFrames) / rate, fadeIn: fadeIn, fadeOut: fadeOut)
    }

    /// A segment's fades and gain points, as the renderer shapes it.
    public static func shape(_ segment: MusicSegment) -> ItemShape {
        ItemShape(fadeInSeconds: segment.fadeInSeconds, fadeOutSeconds: segment.fadeOutSeconds, gainPoints: segment.gainPoints)
    }

    /// A segment passage `local` frames into its span and `index` frames into its piece: the segment's own envelope (its
    /// fades and gain points) and the hand-off weights of the span and the piece. The renderer multiplies them with the
    /// segment's gain, the bed's gain and the ducking.
    public static func segmentWeights(_ placement: MusicMix.SegmentPlacement, piece: MusicMix.LoopPiece, local: Int, index: Int,
                                      shape: ItemShape, rate: Double) -> (envelope: Double, weight: Double) {
        let envelope = MusicMix.itemGain(at: Double(local) / rate, shape: shape, length: placement.segment.lengthSeconds)
        let weight = MusicMix.pieceWeight(placement.span, at: local) * MusicMix.pieceWeight(piece, at: index)
        return (envelope, weight)
    }
}

/// The music bed's clock for a clip (doc/spec/music.md §4): the bed lasts the clip's rendered samples on the timeline's
/// integer clock (what the pipeline's CMTime holds), and a source time plays where the edit, then the clip's speed, put it.
public struct MusicBedClock: Sendable, Equatable {
    public let timeline: RenderTimeline
    public let timing: ClipSpeedTiming

    public init(timeline: RenderTimeline, timing: ClipSpeedTiming) {
        self.timeline = timeline
        self.timing = timing
    }

    /// The clip's rendered length in samples at the timeline's rate.
    public var renderedSamples: Int64 { timing.renderedSamples(of: timeline) }
    /// The bed's length in seconds: the rendered samples over the timeline's rate as a whole number, as CMTime keeps it.
    public var seconds: Double { Double(renderedSamples) / Double(Int32(timeline.sampleRate)) }
    /// The bed's frames; 0 when `seconds` is no number of frames. A placement checks `seconds` against its limit first.
    public var outputFrames: Int { MusicBedLayout.outputFrames(seconds: seconds) ?? 0 }

    /// The bed's time of a source time.
    public func time(_ source: Double) -> Double { timing.rendered(timeline.mapTime(source)) }
    /// A source time that plays at the bed's time `bed`; `time` of it is checked by whoever uses it.
    public func sourceTime(_ bed: Double) -> Double { timeline.sourceTime(timing.edited(bed)) }
}

extension RenderRequest {
    /// The music bed's clock of this render; the pipeline stages the bed with it.
    public var musicBedClock: MusicBedClock { MusicBedClock(timeline: timeline, timing: speedTiming) }
}
