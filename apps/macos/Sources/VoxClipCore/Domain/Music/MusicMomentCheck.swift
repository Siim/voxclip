import Foundation

/// Whether a music entry plays a track frame at a bed frame, asked of the renderer's own layout (`MusicBedLayout`) on the
/// clip's own clock (`MusicBedClock`): only the passage that plays the moment counts, with its own segment gain, envelope,
/// fades and hand-off weights at that frame, within one frame. Overlapping audio from elsewhere in the song never counts.
struct MusicMomentCheck {
    struct Refusal: Error, Equatable {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    let project: Project
    let clipId: String?
    let clock: MusicBedClock
    /// The decoded track's frames at 48 kHz, as the renderer reads the whole file.
    let trackFrames: Int
    let outputFrame: Int
    let trackFrame: Int
    let rate = MusicBedLayout.rate

    /// What the renderer gets when `entry` is the clip's music: `MusicRenderInput.resolve` drops the segments whose
    /// anchors are outside the clip's parts. Set on a copy of the project; nothing is written.
    func rendered(_ entry: ProjectMusic) -> Result<ProjectMusic, Refusal> {
        do {
            let placed = try MusicProject.setting(entry, clipId: clipId, in: project)
            guard let input = MusicRenderInput.resolve(project: placed, clipId: clipId, dataRoot: URL(fileURLWithPath: "/", isDirectory: true)) else {
                return .failure(.init("The clip would have no music."))
            }
            return .success(input.entry)
        } catch {
            return .failure(.init("The music is not valid for the clip: \(error.localizedDescription)"))
        }
    }

    /// The most pieces a check lays out (about 8 MB): a one-second track loops 2 400 times under 30 minutes. A bed with
    /// more is neither proposed nor said to play a moment; preview and export still play it.
    static let maximumPieces = 200_000

    /// The passages `entry` plays, or why it plays none: too many loops of a short track to lay out here, or a track too
    /// short to use.
    func pieces(_ given: ProjectMusic) -> Result<(ProjectMusic, MusicBedLayout.Pieces), Refusal> {
        let entry: ProjectMusic
        switch rendered(given) {
        case .success(let value): entry = value
        case .failure(let refusal): return .failure(refusal)
        }
        let outputFrames = clock.outputFrames
        if MusicBedLayout.pieceCount(entry, trackFrames: trackFrames, outputFrames: outputFrames, rate: rate, mapTime: clock.time) > Self.maximumPieces {
            return .failure(.init("This track is too short to loop here."))
        }
        guard let pieces = MusicBedLayout.pieces(entry, trackFrames: trackFrames, outputFrames: outputFrames, rate: rate, mapTime: clock.time) else {
            return .failure(.init("The track is too short to use."))
        }
        return .success((entry, pieces))
    }

    /// The loudest passage that plays `trackFrame` within a frame of `outputFrame`, when it plays it at least
    /// `MusicPlacer.audibleFloorDb` against the bed.
    func landing(_ given: ProjectMusic) -> Result<MusicLanding, Refusal> {
        let entry: ProjectMusic, pieces: MusicBedLayout.Pieces
        switch self.pieces(given) {
        case .success(let value): entry = value.0; pieces = value.1
        case .failure(let refusal): return .failure(refusal)
        }
        let outputFrames = clock.outputFrames
        var best: (frame: Int, gain: Double)?
        func consider(_ frame: Int, _ gain: Double) {
            guard abs(frame - outputFrame) <= 1, gain > 0, best.map({ gain > $0.gain }) ?? true else { return }
            best = (frame, gain)
        }
        switch pieces {
        case .loop(let loop):
            for piece in loop where trackFrame >= piece.sourceStart && trackFrame < piece.sourceStart + piece.count {
                let frame = piece.outputStart + (trackFrame - piece.sourceStart)
                guard frame >= 0, frame < outputFrames else { continue }
                let fade = MusicBedLayout.bedFade(atFrame: frame, outputFrames: outputFrames, rate: rate,
                                                  fadeIn: entry.fadeInSeconds, fadeOut: entry.fadeOutSeconds)
                consider(frame, MusicMix.pieceWeight(piece, at: frame - piece.outputStart) * fade)
            }
        case .segments(let placements):
            for placement in placements {
                let span = placement.span
                let shape = MusicBedLayout.shape(placement.segment)
                let gain = pow(10, placement.segment.gainDb / 20)
                for piece in placement.pieces where trackFrame >= piece.sourceStart && trackFrame < piece.sourceStart + piece.count {
                    let pieceStart = span.outputStart + piece.outputStart
                    let frame = pieceStart + (trackFrame - piece.sourceStart)
                    guard frame >= max(0, pieceStart), frame < min(outputFrames, pieceStart + piece.count, span.outputStart + span.count) else { continue }
                    let shaped = MusicBedLayout.segmentWeights(placement, piece: piece, local: frame - span.outputStart,
                                                               index: frame - pieceStart, shape: shape, rate: rate)
                    consider(frame, gain * shaped.envelope * shaped.weight)
                }
            }
        }
        let asked = "Track \(Levels.threeDecimals(Double(trackFrame) / rate)) s at clip \(Levels.threeDecimals(Double(outputFrame) / rate)) s"
        guard let best else { return .failure(.init("\(asked): the bed does not play that point there.")) }
        let gainDb = 20 * log10(best.gain)
        guard gainDb >= MusicPlacer.audibleFloorDb else {
            return .failure(.init("\(asked): the passage that plays it is at \(Levels.oneDecimal(gainDb)) dB there, under \(Levels.oneDecimal(MusicPlacer.audibleFloorDb)) dB."))
        }
        return .success(MusicLanding(outputFrame: best.frame, trackFrame: trackFrame, gainDb: Levels.round(gainDb, 3)))
    }

    /// For music under the whole clip: the first bed frame nothing plays, or the first track time played outside `sound`.
    func gap(_ entry: ProjectMusic, sound: ClosedRange<Double>) -> String? {
        let pieces: MusicBedLayout.Pieces
        switch self.pieces(entry) {
        case .success(let value): pieces = value.1
        case .failure(let refusal): return refusal.reason
        }
        let outputFrames = clock.outputFrames
        var spans: [(start: Int, end: Int, source: Int)] = []
        switch pieces {
        case .loop(let loop):
            spans = loop.map { ($0.outputStart, min(outputFrames, $0.outputStart + $0.count), $0.sourceStart) }
        case .segments(let placements):
            for placement in placements {
                let span = placement.span
                for piece in placement.pieces {
                    let start = span.outputStart + piece.outputStart
                    spans.append((start, min(outputFrames, start + piece.count, span.outputStart + span.count), piece.sourceStart))
                }
            }
        }
        let low = Int((sound.lowerBound * rate).rounded(.down)), high = Int((sound.upperBound * rate).rounded(.up))
        var covered = 0
        for span in spans.sorted(by: { $0.start < $1.start }) where span.end > span.start {
            if span.start > covered { return "Nothing plays from clip \(Levels.threeDecimals(Double(covered) / rate)) s." }
            covered = max(covered, span.end)
            let last = span.source + (span.end - span.start) - 1
            if span.source < low || last > high {
                return "The bed plays track \(Levels.threeDecimals(Double(max(span.source, 0)) / rate)) to \(Levels.threeDecimals(Double(last + 1) / rate)) s, outside the track's sound."
            }
        }
        return covered >= outputFrames ? nil : "Nothing plays from clip \(Levels.threeDecimals(Double(covered) / rate)) s."
    }
}

extension MusicBedClock {
    /// The clock preview and export give a clip's bed: its timeline (`RenderCallerInputs.timeline`), its speed
    /// (`RenderCallerInputs.clipControls`) and its timed speeds (the clip's rendered effects, as a render carries them).
    public static func of(project: Project, clipId: String?) throws -> MusicBedClock {
        let timeline = try RenderCallerInputs.timeline(project: project, clipID: clipId)
        let speed = RenderCallerInputs.clipControls(project: project, clipID: clipId)?.speed ?? 1
        return MusicBedClock(timeline: timeline, timing: ClipSpeedTiming(speed: speed, timeline: timeline,
                                                                        effects: ClipEffects.rendered(in: project, clipID: clipId)))
    }
}
