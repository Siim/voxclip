import Foundation

/// Where cuts may fall: always between whole things.
package enum MusicCutRule: String, Codable, Sendable, Equatable {
    /// On the bar lines of whole bars (whole bars are repeated); on quiet spots when the track has no bars.
    case bars
    /// Only on quiet spots.
    case quietSpots
}

package struct MusicPlacementRules: Codable, Sendable, Equatable {
    package var cuts: MusicCutRule
    /// Music under the whole clip: no silence at its start or end, and none of the track's own leading or trailing silence.
    package var noSilence: Bool
    package var fadeInSeconds: Double
    /// The fade at the clip's end; 0 for none.
    package var fadeOutSeconds: Double
    /// The dip: from 0 dB `dipSeconds` before the point down to `dipDb` 20 ms before it. Nil: no dip.
    package var dipDb: Double?
    package var dipSeconds: Double
    /// The lift: `liftDb` at the point, back to 0 dB `liftSeconds` later. Nil: straight back to 0 dB.
    package var liftDb: Double?
    package var liftSeconds: Double
    /// The overlap of the app's equal-power hand-off at a cut on a bar line, and at a quiet spot. It ends on the cut, so
    /// the beat after the cut plays at full level.
    package var crossfadeSeconds: Double
    package var quietCrossfadeSeconds: Double

    package init(cuts: MusicCutRule = .bars, noSilence: Bool = true, fadeInSeconds: Double = 0.5, fadeOutSeconds: Double = 1.5,
                 dipDb: Double? = -12, dipSeconds: Double = 0.4, liftDb: Double? = 2, liftSeconds: Double = 2,
                 crossfadeSeconds: Double = 0.03, quietCrossfadeSeconds: Double = 0.08) {
        self.cuts = cuts; self.noSilence = noSilence; self.fadeInSeconds = fadeInSeconds; self.fadeOutSeconds = fadeOutSeconds
        self.dipDb = dipDb; self.dipSeconds = dipSeconds; self.liftDb = liftDb; self.liftSeconds = liftSeconds
        self.crossfadeSeconds = crossfadeSeconds; self.quietCrossfadeSeconds = quietCrossfadeSeconds
    }

    static let dipRange = -60.0 ..< 0.0
    static let liftRange = -60.0...12.0
    static let rampRange = 0.05...10.0
    static let crossfadeRange = 0.005...1.0

    /// Nil when every value is in its range, else the sentence that says which is not.
    package var problem: String? {
        func finite(_ values: Double?...) -> Bool { values.allSatisfy { $0?.isFinite ?? true } }
        guard finite(fadeInSeconds, fadeOutSeconds, dipDb, dipSeconds, liftDb, liftSeconds, crossfadeSeconds, quietCrossfadeSeconds) else {
            return "A rule is not a number."
        }
        if !(ProjectMusic.fadeRange.contains(fadeInSeconds) && ProjectMusic.fadeRange.contains(fadeOutSeconds)) { return "Fades must be 0 to 10 s." }
        if let dipDb, !Self.dipRange.contains(dipDb) { return "A dip must be below 0 dB and at least −60 dB." }
        if let liftDb, !Self.liftRange.contains(liftDb) { return "A lift must be −60 to +12 dB." }
        if !(Self.rampRange.contains(dipSeconds) && Self.rampRange.contains(liftSeconds)) { return "The dip and the lift must take 0.05 to 10 s." }
        if !(Self.crossfadeRange.contains(crossfadeSeconds) && Self.crossfadeRange.contains(quietCrossfadeSeconds)) {
            return "A hand-off at a cut must take 5 ms to 1 s."
        }
        return nil
    }
}

/// What is asked: the point in the track (a drop: `facts.moments` kind drop, its `seconds` unchanged) on the point in the
/// clip as it plays (after its cuts and speed), and how the music may be shaped. The three things from outside.
package struct MusicMomentRequest: Sendable, Equatable {
    package var trackSeconds: Double
    package var clipSeconds: Double
    package var rules: MusicPlacementRules

    package init(trackSeconds: Double, clipSeconds: Double, rules: MusicPlacementRules = MusicPlacementRules()) {
        self.trackSeconds = trackSeconds; self.clipSeconds = clipSeconds; self.rules = rules
    }
}

/// Where the bed plays the moment: the bed frame, the track frame and the playing passage's own gain there (its segment
/// gain, envelope, fades and hand-off weights; before the bed's level under the voice and the ducking).
package struct MusicLanding: Codable, Sendable, Equatable {
    package let outputFrame: Int
    package let trackFrame: Int
    package let gainDb: Double
}

package struct MusicPlacement: Sendable, Equatable {
    package enum Quality: String, Codable, Sendable {
        /// A new bed for the clip plays the point at the clip time, within a frame, audibly, and every rule holds.
        case exact
        /// The clip's present music already plays the point there: nothing changes.
        case alreadyThere
        /// Nothing given: `reasons` says why. Ask again with another point or other rules.
        case failed
    }

    /// What applying `entry` would replace of the clip's present music. Whoever applies it asks the creator first.
    package enum Replaces: String, Codable, Sendable, CaseIterable {
        /// Another track plays now.
        case otherTrack
        /// The present music's own cuts (segments).
        case ownCuts
        /// Its own levels: segment gains or volume points.
        case ownLevels
        /// Its own fades.
        case ownFades
        /// Where the present whole bed starts in the track.
        case ownStart
    }

    package struct Cut: Codable, Sendable, Equatable {
        package enum On: String, Codable, Sendable { case bar, quietSpot }
        package var clipSeconds: Double
        package var fromTrackSeconds: Double
        package var toTrackSeconds: Double
        package var on: On
    }

    /// Where the bar lines the cuts keep to come from.
    package struct BarsUsed: Codable, Sendable, Equatable {
        package var source: BarSource
        package var confidence: Double
        package var dropSeconds: Double?
    }

    package var quality: Quality
    /// The clip's music entry to set (exact), or the present one unchanged (alreadyThere); nil when failed.
    package var entry: ProjectMusic?
    /// Empty when nothing of the present music would be lost.
    package var replaces: [Replaces]
    package var landing: MusicLanding?
    package var cuts: [Cut]
    package var barsUsed: [BarsUsed]
    /// The dip and lift as given, in clip seconds (empty without them).
    package var envelope: [GainPoint]
    package var reasons: [String]
    package var text: String

    static func failed(_ reasons: [String]) -> MusicPlacement {
        MusicPlacement(quality: .failed, entry: nil, replaces: [], landing: nil, cuts: [], barsUsed: [], envelope: [], reasons: reasons,
                       text: reasons.joined(separator: " "))
    }
}

/// "Put track time T on clip time C" (doc/spec/music.md §9.4): one point per call, checked through the renderer's own
/// layout and clock. Nothing here writes to a project; the caller sets `entry` with `MusicProject.setting` after asking
/// about `replaces`.
package enum MusicPlacer {
    static let rate = MusicBedLayout.rate
    static let tolerance = 0.001
    static let edgeSlack = 0.05
    /// A cut repeats at most this many units (bars, or seconds between quiet spots).
    static let longestRepeatUnits = 16.0
    /// The moment's own passage plays at least this loud against the bed's level (before ducking).
    package static let audibleFloorDb = -6.0

    /// Never throws. Everything that is wrong answers `failed` with a sentence: a value out of range, facts from another
    /// method or file, a clip that cannot be timed, a point the bed would not play audibly where it was asked.
    package static func place(_ request: MusicMomentRequest, track: ProjectMusic, facts: MusicFacts, project: Project,
                              clipId: String?) -> MusicPlacement {
        let rules = request.rules
        let point = request.trackSeconds, target = request.clipSeconds
        func failed(_ reasons: [String]) -> MusicPlacement { .failed(reasons) }

        // The door: the three outside things, then what the app holds, before any conversion.
        guard point.isFinite, target.isFinite else { return failed(["A time is not a number."]) }
        if let problem = rules.problem { return failed([problem]) }
        do { try MusicProject.validate(track, projectId: project.id) } catch {
            return failed(["The track is not a valid music entry for this project: \(error.localizedDescription)"])
        }
        guard facts.isCurrent(for: track.asset.sha256) else {
            return failed([facts.method != MusicFactsMethod.identifier
                ? "The music facts are from another method (\(facts.method)); measure the track again."
                : "The music facts are for another file; measure this track."])
        }
        if let problem = facts.problem { return failed([problem]) }
        let clock: MusicBedClock
        switch bedClock(project: project, clipId: clipId) {
        case .success(let value): clock = value
        case .failure(let refusal): return failed([refusal.reason])
        }
        // The 30-minute limit is checked on the bed's seconds before they are counted in frames.
        let clipLength = clock.seconds
        guard clipLength.isFinite, clipLength > 0.2, clipLength <= ProjectMusic.maximumDuration else {
            return failed(["The clip must be 0.2 s to 30 minutes long for music."])
        }
        let outputFrames = clock.outputFrames
        guard target >= 0, target < clipLength else {
            return failed(["Clip time \(Levels.threeDecimals(target)) s is outside the clip (0 to \(Levels.threeDecimals(clipLength)) s, the end excluded)."])
        }
        let targetFrame = Int((target * rate).rounded())
        guard targetFrame < outputFrames else {
            return failed(["Clip time \(Levels.threeDecimals(target)) s rounds to the bed's end (\(outputFrames) frames), after its last frame."])
        }
        let duration = track.asset.durationSeconds
        let trackFrames = min(facts.frames, Int((duration * rate).rounded()))
        guard point >= 0, point < duration, point < Double(trackFrames) / rate else {
            return failed(["Track time \(Levels.threeDecimals(point)) s is outside the track (0 to \(Levels.threeDecimals(Double(trackFrames) / rate)) s, the end excluded)."])
        }
        let pointFrame = Int((point * rate).rounded())
        guard pointFrame < trackFrames else { return failed(["Track time \(Levels.threeDecimals(point)) s rounds to the track's end."]) }
        // The moment must be heard: never in the track's own silence.
        guard !facts.silent, let audibleStart = facts.audibleStartSeconds, let audibleEnd = facts.audibleEndSeconds else {
            return failed(["The track is silent."])
        }
        guard point >= audibleStart, point < audibleEnd else {
            return failed(["Track time \(Levels.threeDecimals(point)) s is outside the track's sound (\(Levels.threeDecimals(audibleStart)) to \(Levels.threeDecimals(audibleEnd)) s)."])
        }
        if let silence = facts.silences.first(where: { point >= $0.startSeconds && point < $0.endSeconds }) {
            return failed(["Track time \(Levels.threeDecimals(point)) s is in the track's silence from \(Levels.threeDecimals(silence.startSeconds)) to \(Levels.threeDecimals(silence.endSeconds)) s."])
        }
        // Every gap counts, not only the listed ones, and both the time and the frame it rounds to: each must be in a 10 ms
        // frame above the sound gate.
        for frame in [Int((point * rate).rounded(.down)), pointFrame] where !facts.sounds(atFrame: frame) {
            return failed(["Track time \(Levels.threeDecimals(point)) s (frame \(frame)) is in a 10 ms frame at or under the track's sound gate (\(Levels.oneDecimal(facts.soundGateDb)) dBFS), where it is not heard."])
        }
        let check = MusicMomentCheck(project: project, clipId: clipId, clock: clock, trackFrames: facts.frames, outputFrame: targetFrame,
                                     trackFrame: pointFrame)

        // First: the clip's present music, when it is this track and already plays the point there.
        let current = MusicProject.entry(for: clipId, in: project)
        var notes: [String] = []
        if let current, current.asset.sha256 == track.asset.sha256 {
            switch check.landing(current) {
            case .success(let landing):
                let text = "The present music already plays track \(Levels.threeDecimals(point)) s at clip \(Levels.threeDecimals(target)) s (\(Levels.oneDecimal(landing.gainDb)) dB there); nothing changes."
                return MusicPlacement(quality: .alreadyThere, entry: current, replaces: [], landing: landing, cuts: [], barsUsed: [],
                                      envelope: [], reasons: [], text: text)
            case .failure(let refusal):
                notes.append("The present music does not: \(refusal.reason)")
            }
        }

        // Up to 50 ms of the track's own near-silence at either edge is fine: the fades cover it.
        let trackEnd = Double(trackFrames) / rate
        let low = rules.noSilence ? max(0, audibleStart - edgeSlack) : 0
        let high = rules.noSilence ? min(trackEnd, audibleEnd + edgeSlack) : trackEnd
        let grid: Grid
        do { grid = try Grid(facts, rule: rules.cuts, low: low, high: high) } catch { return failed(["Stopped."]) }
        notes += grid.notes

        // Before the point. All eight segments may be used; one is kept for after the point only when it is needed.
        let afterNeeded = point + (clipLength - target) > high
        let budgetBefore = ProjectMusic.maximumSegments - 1 - (afterNeeded ? 1 : 0)
        var pieces: [Piece]
        let offset = point - target
        if offset >= low {
            pieces = [Piece(clip: 0, track: offset, cut: nil)]
        } else if let plan = try? grid.repeatBefore(point: point, target: target, low: low, maximumJumps: budgetBefore) {
            pieces = plan
        } else if !rules.noSilence {
            pieces = [Piece(clip: target - point, track: 0, cut: nil)]
            notes.append("The music starts at clip \(Levels.threeDecimals(target - point)) s, after silence, as allowed.")
        } else {
            return failed(notes + ["Only \(Levels.threeDecimals(point - low)) s of the track's sound come before the point, the clip needs \(Levels.threeDecimals(target)) s before it, and no repeat of \(grid.unitName)s within the track's sound fits in 8 segments."])
        }

        // After the point.
        var musicEnd = clipLength
        let pointPiece = pieces[pieces.count - 1]
        let pointClip = pointPiece.clip + (point - pointPiece.track)
        if pointPiece.track + (clipLength - pointPiece.clip) > high {
            if let plan = try? grid.repeatAfter(from: pointPiece, point: point, pointClip: pointClip, clipLength: clipLength, high: high,
                                                ending: facts.moments.last { $0.kind == .ending }?.seconds,
                                                maximumJumps: ProjectMusic.maximumSegments - pieces.count) {
                pieces.removeLast()
                pieces += plan
            } else if !rules.noSilence {
                musicEnd = pointPiece.clip + (high - pointPiece.track)
                notes.append("The music ends at clip \(Levels.threeDecimals(musicEnd)) s, before the clip does, as allowed.")
            } else {
                return failed(notes + ["After the point the track has \(Levels.threeDecimals(high - point)) s of sound, the clip needs \(Levels.threeDecimals(clipLength - target)) s after it, and no repeat of \(grid.unitName)s after the point fits in the \(ProjectMusic.maximumSegments - pieces.count) segments left."])
            }
        }

        // The envelope, the fades and the entry: the present entry of this track (or the track as given), with the
        // present music's level, ducking and depth kept.
        let musicStart = pieces[0].clip
        let shaped = gainEnvelope(point: target, start: musicStart, end: musicEnd, rules: rules)
        notes += shaped.notes
        let fadeIn = min(rules.fadeInSeconds, max(0, target - musicStart - 0.02))
        let fadeOut = min(rules.fadeOutSeconds, max(0, musicEnd - target - 0.02))
        if fadeIn < rules.fadeInSeconds { notes.append("The fade in is \(Levels.threeDecimals(fadeIn)) s, so it ends before the point.") }
        if fadeOut < rules.fadeOutSeconds { notes.append("The fade out is \(Levels.threeDecimals(fadeOut)) s, so it starts after the point.") }
        var entry = current.flatMap { $0.asset.sha256 == track.asset.sha256 ? $0 : nil } ?? track
        entry.clipId = clipId
        if let current {
            entry.gainDb = current.gainDb; entry.ducking = current.ducking; entry.duckDb = current.duckDb
        }
        entry.fadeInSeconds = fadeIn
        entry.fadeOutSeconds = fadeOut
        var cuts: [MusicPlacement.Cut] = []
        if pieces.count == 1, musicStart == 0, musicEnd == clipLength, shaped.points.isEmpty, pieces[0].track + clipLength <= trackEnd {
            entry.startOffsetSeconds = Levels.round(pieces[0].track, 6)
            entry.segments = nil
        } else {
            var segments: [MusicSegment] = []
            for (index, piece) in pieces.enumerated() {
                let end = index + 1 < pieces.count ? pieces[index + 1].clip : musicEnd
                var overlap = 0.0
                if let cut = piece.cut {
                    let wanted = cut.on == .quietSpot ? rules.quietCrossfadeSeconds : rules.crossfadeSeconds
                    let previous = index > 0 ? piece.clip - pieces[index - 1].clip : 0
                    overlap = max(0, min(wanted, piece.track - low, previous / 2, piece.clip))
                    cuts.append(cut)
                }
                let start = piece.clip - overlap
                let songFrom = Levels.round(piece.track - overlap, 6)
                guard songFrom >= 0, songFrom < duration else { return failed(["A segment would start at track \(Levels.threeDecimals(songFrom)) s, outside the track."]) }
                // Bounded after rounding, against the asset's own unrounded duration, as MusicProject.validate checks it.
                let length = min(Levels.round(end - start, 6), duration - songFrom)
                guard length > 0.1 else { return failed(["A piece of \(Levels.threeDecimals(length)) s is too short for a segment."]) }
                segments.append(MusicSegment(id: "music-\(index + 1)", anchorSeconds: clock.sourceTime(start), lengthSeconds: length,
                                             songFromSeconds: songFrom, loop: false, gainDb: 0,
                                             fadeInSeconds: index == 0 ? fadeIn : 0,
                                             fadeOutSeconds: index == pieces.count - 1 ? min(fadeOut, length) : 0,
                                             gainPoints: localPoints(shaped.points, start: start, end: end)))
            }
            guard segments.count <= ProjectMusic.maximumSegments else { return failed(["It needs more than 8 segments."]) }
            // The renderer measures the bed's level from the start offset: the first segment's song offset.
            entry.startOffsetSeconds = segments[0].songFromSeconds
            entry.segments = segments
        }
        do { try MusicProject.validate(entry, projectId: project.id) } catch {
            return failed(["The proposal is not a valid music entry: \(error.localizedDescription)"])
        }

        // Played on paper through the renderer's own layout before it is given out.
        let landing: MusicLanding
        switch check.landing(entry) {
        case .success(let value): landing = value
        case .failure(let refusal): return failed([refusal.reason])
        }
        if rules.noSilence, let gap = check.gap(entry, sound: low...high) { return failed([gap]) }
        let barsUsed = grid.barsUsed(cuts, facts)
        let replaces = replaced(current, by: entry)
        var text = describe(point: point, target: target, entry: entry, cuts: cuts, barsUsed: barsUsed, envelope: shaped.points,
                            fadeIn: fadeIn, fadeOut: fadeOut, gainDb: landing.gainDb, notes: notes)
        if !replaces.isEmpty { text += " Applying it replaces " + describe(replaces) + "; ask first." }
        return MusicPlacement(quality: .exact, entry: entry, replaces: replaces, landing: landing, cuts: cuts, barsUsed: barsUsed,
                              envelope: shaped.points, reasons: notes, text: text)
    }

    /// The clip's bed clock as preview and export give it, or the sentence that says why it cannot be timed here.
    static func bedClock(project: Project, clipId: String?) -> Result<MusicBedClock, MusicMomentCheck.Refusal> {
        let clock: MusicBedClock
        do { clock = try MusicBedClock.of(project: project, clipId: clipId) } catch {
            return .failure(.init("The clip cannot be timed: \(error.localizedDescription)"))
        }
        if case .voiceLab = clock.timeline {
            return .failure(.init("This clip plays a retimed Voice Lab voice; music is not placed on a word there yet."))
        }
        let sampleRate = clock.timeline.sampleRate
        guard sampleRate.isFinite, sampleRate >= 1, sampleRate <= Double(Int32.max) else {
            return .failure(.init("The clip's sample rate cannot be used."))
        }
        return .success(clock)
    }

    /// What of `current` applying `entry` would replace.
    static func replaced(_ current: ProjectMusic?, by entry: ProjectMusic) -> [MusicPlacement.Replaces] {
        guard let current else { return [] }
        if current.asset.sha256 != entry.asset.sha256 { return [.otherTrack] }
        var result: [MusicPlacement.Replaces] = []
        let segments = current.segments ?? []
        if !segments.isEmpty, current.segments != entry.segments {
            result.append(.ownCuts)
            if segments.contains(where: { $0.gainDb != 0 || !($0.gainPoints ?? []).isEmpty }) { result.append(.ownLevels) }
        }
        let ownFades = current.fadeInSeconds != entry.fadeInSeconds || current.fadeOutSeconds != entry.fadeOutSeconds
            || (current.segments != entry.segments && segments.contains { $0.fadeInSeconds != 0 || $0.fadeOutSeconds != 0 })
        if ownFades { result.append(.ownFades) }
        if current.segments == nil, entry.segments != nil || current.startOffsetSeconds != entry.startOffsetSeconds { result.append(.ownStart) }
        return result
    }

    static func describe(_ replaces: [MusicPlacement.Replaces]) -> String {
        replaces.map { item in
            switch item {
            case .otherTrack: "the track that plays now"
            case .ownCuts: "the present cuts"
            case .ownLevels: "their own levels"
            case .ownFades: "the present fades"
            case .ownStart: "where the present music starts in the track"
            }
        }.joined(separator: ", ")
    }

    /// A stretch of the track starting at clip time `clip` from track time `track`; it plays until the next piece.
    struct Piece: Equatable {
        let clip: Double
        let track: Double
        let cut: MusicPlacement.Cut?
    }

    /// The dip and lift as clip-time points between the music's `start` and `end`, strictly increasing, and what had to
    /// change to fit: no dip when there is no room before the point; a lift cut short by the end keeps its slope.
    static func gainEnvelope(point: Double, start: Double, end: Double, rules: MusicPlacementRules) -> (points: [GainPoint], notes: [String]) {
        var points: [GainPoint] = [], notes: [String] = []
        let lift = rules.liftDb.flatMap { $0 != 0 ? $0 : nil }
        let bottom = point - 0.02
        let room = bottom > start + 0.005
        if let dip = rules.dipDb {
            if room {
                let top = max(start, point - rules.dipSeconds)
                if bottom - top > 0.005 { points.append(GainPoint(t: top, db: 0)) }
                points.append(GainPoint(t: bottom, db: dip))
            } else {
                notes.append("No dip: the point is within 25 ms of the music's start.")
            }
        }
        if lift != nil || !points.isEmpty {
            if points.isEmpty, room { points.append(GainPoint(t: bottom, db: 0)) }
            points.append(GainPoint(t: point, db: lift ?? 0))
        }
        if let lift {
            let back = point + rules.liftSeconds
            if back <= end - 0.001 {
                points.append(GainPoint(t: back, db: 0))
            } else if end - point > 0.001 {
                points.append(GainPoint(t: end, db: lift * (1 - (end - point) / rules.liftSeconds)))
                notes.append("The lift is cut by the end of the music.")
            }
        }
        return (points, notes)
    }

    /// The envelope over [start, end] in segment time, or nil when it is 0 dB there; strictly increasing after rounding.
    static func localPoints(_ envelope: [GainPoint], start: Double, end: Double) -> [GainPoint]? {
        guard !envelope.isEmpty else { return nil }
        var points: [GainPoint] = [GainPoint(t: 0, db: MusicMix.envelopeDb(at: start, points: envelope))]
        for point in envelope where point.t > start + 1e-6 && point.t < end - 1e-6 { points.append(GainPoint(t: point.t - start, db: point.db)) }
        points.append(GainPoint(t: end - start, db: MusicMix.envelopeDb(at: end, points: envelope)))
        guard points.contains(where: { $0.db != 0 }) else { return nil }
        var result: [GainPoint] = []
        for point in points.map({ GainPoint(t: Levels.round($0.t, 6), db: Levels.round($0.db, 3)) }) where result.last.map({ point.t > $0.t }) ?? true {
            result.append(point)
        }
        return result
    }

    static func describe(point: Double, target: Double, entry: ProjectMusic, cuts: [MusicPlacement.Cut], barsUsed: [MusicPlacement.BarsUsed],
                         envelope: [GainPoint], fadeIn: Double, fadeOut: Double, gainDb: Double, notes: [String]) -> String {
        func s(_ value: Double) -> String { "\(Levels.threeDecimals(value)) s" }
        var text = "Track \(s(point)) plays at clip \(s(target)), checked frame by frame at 48 kHz (\(Levels.oneDecimal(gainDb)) dB there)"
        if let segments = entry.segments {
            text += "; \(segments.count) segment\(segments.count == 1 ? "" : "s")"
            if !cuts.isEmpty {
                text += ", cut\(cuts.count == 1 ? "" : "s") at " + cuts.map { "clip \(s($0.clipSeconds)) (track \(s($0.fromTrackSeconds)) → \(s($0.toTrackSeconds)))" }.joined(separator: ", ")
                if cuts[0].on == .quietSpot {
                    text += " on quiet spots"
                } else {
                    text += " on bar lines"
                    let sources = barsUsed.map { used in
                        used.source == .drop
                            ? "bar 1 set by the drop at \(s(used.dropSeconds ?? 0)), confidence \(String(format: "%.2f", used.confidence))"
                            : "bars from the accents, confidence \(String(format: "%.2f", used.confidence))"
                    }
                    if !sources.isEmpty { text += " (" + sources.joined(separator: "; ") + ")" }
                }
            }
        } else {
            text += "; one bed from track \(s(entry.startOffsetSeconds)), no cuts"
        }
        if let dip = envelope.first(where: { $0.db < 0 }) {
            let from = envelope.first { $0.db == 0 && $0.t < dip.t }?.t
            text += "; dips to \(Levels.oneDecimal(dip.db)) dB" + (from.map { " from clip \(s($0))" } ?? " from the start") + " to \(s(dip.t))"
        }
        if let lift = envelope.first(where: { $0.db > 0 }) {
            let back = envelope.last.map { $0.db == 0 ? "back to 0 dB at clip \(s($0.t))" : "\(Levels.oneDecimal($0.db)) dB at the music's end" } ?? ""
            text += "; \(Levels.oneDecimal(lift.db)) dB at the point, \(back)"
        }
        text += "; fades \(s(fadeIn)) in, \(s(fadeOut)) out."
        if !notes.isEmpty { text += " " + notes.joined(separator: " ") }
        return text
    }
}

/// The places cuts may fall, and how alike two of them sound.
struct Grid {
    let points: [Double]
    let kind: MusicPlacement.Cut.On
    /// A bar's four levels starting at each point, for similarity; quiet spots use their level.
    let profiles: [[Double]?]
    /// The section of the bar starting at each point (bars only).
    let sections: [Int?]
    let unit: Double
    var notes: [String] = []

    var unitName: String { kind == .quietSpot ? "quiet spot" : "whole bar" }

    init(_ facts: MusicFacts, rule: MusicCutRule, low: Double, high: Double) throws {
        // Strictly inside the sound the bed may play: a cut point a millisecond outside would play that millisecond.
        func inside(_ value: Double) -> Bool { value >= low && value <= high }
        let whole = facts.beat.bars.filter(\.whole)
        if rule == .bars, !whole.isEmpty {
            // Bar lines: the start of every whole bar and the end of each whole bar (the next bar line).
            var lines: [(Double, [Double]?, Int?)] = []
            for bar in whole {
                lines.append((bar.startSeconds, [bar.wholeDb, bar.lowDb, bar.middleDb, bar.highDb], bar.section))
                lines.append((Levels.ms(bar.startSeconds + bar.seconds), nil, bar.section))
            }
            lines.sort { $0.0 != $1.0 ? $0.0 < $1.0 : ($0.1 != nil && $1.1 == nil) }
            var points: [Double] = [], profiles: [[Double]?] = [], sections: [Int?] = []
            for line in lines where inside(line.0) {
                if let last = points.last, abs(last - line.0) <= MusicPlacer.tolerance {
                    if profiles[profiles.count - 1] == nil, line.1 != nil { profiles[profiles.count - 1] = line.1; sections[sections.count - 1] = line.2 }
                    continue
                }
                points.append(line.0); profiles.append(line.1); sections.append(line.2)
            }
            self.points = points; self.profiles = profiles; self.sections = sections; kind = .bar
            let lengths = whole.map(\.seconds).sorted()
            unit = lengths[lengths.count / 2]
        } else {
            var notes: [String] = []
            if rule == .bars { notes.append(facts.beat.state == .none ? "No beat, so cuts go on quiet spots." : "No whole bars, so cuts go on quiet spots.") }
            let spots = facts.quietSpots.filter { inside($0.seconds) }
            points = spots.map(\.seconds); profiles = spots.map { [$0.levelDb] }; sections = spots.map { _ in nil }; kind = .quietSpot; unit = 1
            self.notes = notes
        }
        try Task.checkCancellation()
    }

    func barsUsed(_ cuts: [MusicPlacement.Cut], _ facts: MusicFacts) -> [MusicPlacement.BarsUsed] {
        guard kind == .bar, !cuts.isEmpty else { return [] }
        var used: [Int] = []
        for cut in cuts {
            for time in [cut.fromTrackSeconds, cut.toTrackSeconds] {
                guard let index = points.firstIndex(where: { abs($0 - time) <= MusicPlacer.tolerance }),
                      let section = sections[index] ?? (index > 0 ? sections[index - 1] : nil), !used.contains(section) else { continue }
                used.append(section)
            }
        }
        return used.sorted().compactMap { index in
            guard facts.beat.sections.indices.contains(index) else { return nil }
            let section = facts.beat.sections[index]
            guard let source = section.barSource else { return nil }
            return MusicPlacement.BarsUsed(source: source, confidence: section.barConfidence ?? 0, dropSeconds: section.barDropSeconds)
        }
    }

    /// The cost of jumping from out-point index `a` to in-point index `b`: how different the material after each is, and
    /// before each (bars); how loud the two spots are (quiet spots).
    func cost(_ a: Int, _ b: Int) -> Double {
        switch kind {
        case .quietSpot:
            return ((profiles[a]?[0] ?? 0) + (profiles[b]?[0] ?? 0) + 180) / 10
        case .bar:
            var total = 0.0
            if let after = profiles[a], let other = profiles[b] { for lane in 0..<4 { total += abs(after[lane] - other[lane]) } }
            else { total += 6 }
            if a > 0, b > 0, let before = profiles[a - 1], let other = profiles[b - 1] { for lane in 0..<4 { total += abs(before[lane] - other[lane]) } }
            else { total += 6 }
            return total
        }
    }

    /// Repeats material before the point so it lands at `target`: pieces (0, x) → … → (cut, b) with the out-point `a` and
    /// in-point `b` grid points, a > b, a ≤ point, b ≥ low, [b, a) at most `longestRepeatUnits` long, repeated k times.
    func repeatBefore(point: Double, target: Double, low: Double, maximumJumps: Int) throws -> [MusicPlacer.Piece]? {
        guard maximumJumps >= 1, points.count >= 2 else { return nil }
        struct Option { let a: Int; let b: Int; let repeats: Int; let cost: Double }
        var best: Option?
        let longest = MusicPlacer.longestRepeatUnits * unit
        for b in points.indices where points[b] >= low && points[b] <= point + MusicPlacer.tolerance {
            try Task.checkCancellation()
            for a in (b + 1)..<points.count {
                guard points[a] <= point + MusicPlacer.tolerance else { break }
                let span = points[a] - points[b]
                if span > longest + MusicPlacer.tolerance { break }
                guard span >= 0.25 else { continue }
                // Clip time before the point with k repeats of [b, a): (a − x) + (k − 1)·span + (point − b) = target, x ≥ low.
                let base = (points[a] - low) + (point - points[b])
                let repeats = max(1, ((target - base) / span).rounded(.up) + 1)
                guard repeats <= Double(maximumJumps) else { continue }
                let count = Int(repeats)
                let firstLength = target - Double(count - 1) * span - (point - points[b])
                let x = points[a] - firstLength
                guard firstLength >= 0.25, x >= low else { continue }
                let cost = self.cost(a, b) + 3 * Double(count - 1) + 2 * max(0, span / unit - 1)
                if best == nil || cost < best!.cost - 1e-9 { best = Option(a: a, b: b, repeats: count, cost: cost) }
            }
        }
        guard let best else { return nil }
        let a = points[best.a], b = points[best.b], span = a - b
        let firstLength = target - Double(best.repeats - 1) * span - (point - b)
        var pieces = [MusicPlacer.Piece(clip: 0, track: a - firstLength, cut: nil)]
        var clip = firstLength
        for _ in 0..<best.repeats {
            pieces.append(MusicPlacer.Piece(clip: clip, track: b, cut: MusicPlacement.Cut(clipSeconds: Levels.round(clip, 6),
                fromTrackSeconds: a, toTrackSeconds: b, on: kind)))
            clip += span
        }
        return pieces
    }

    /// Repeats material after the point so the track lasts to the clip's end: the point's piece runs to out-point `a`,
    /// then [b, a) repeats, b after the point so it is not heard twice; out-points before the track's ending are preferred.
    func repeatAfter(from piece: MusicPlacer.Piece, point: Double, pointClip: Double, clipLength: Double, high: Double,
                     ending: Double?, maximumJumps: Int) throws -> [MusicPlacer.Piece]? {
        guard maximumJumps >= 1, points.count >= 2 else { return nil }
        struct Option { let a: Int; let b: Int; let repeats: Int; let cost: Double }
        var best: Option?
        let longest = MusicPlacer.longestRepeatUnits * unit
        for a in points.indices where points[a] > point + 0.25 && points[a] <= high {
            try Task.checkCancellation()
            let cutClip = pointClip + (points[a] - point)
            guard cutClip < clipLength - 0.25 else { continue }
            for b in stride(from: a - 1, through: 0, by: -1) {
                guard points[b] > point + 0.25 else { break }
                let span = points[a] - points[b]
                if span > longest + MusicPlacer.tolerance { break }
                guard span >= 0.25 else { continue }
                // After the cut: (k − 1)·span then b → b + rest ≤ high.
                let remaining = clipLength - cutClip
                let repeats = max(1, ((remaining - (high - points[b])) / span).rounded(.up) + 1)
                guard repeats <= Double(maximumJumps) else { continue }
                let count = Int(repeats)
                let rest = remaining - Double(count - 1) * span
                guard rest >= 0.25, points[b] + rest <= high else { continue }
                var cost = self.cost(a, b) + 3 * Double(count - 1) + 2 * max(0, span / unit - 1)
                if let ending, points[a] > ending + MusicPlacer.tolerance { cost += 6 }
                if best == nil || cost < best!.cost - 1e-9 { best = Option(a: a, b: b, repeats: count, cost: cost) }
            }
        }
        guard let best else { return nil }
        let a = points[best.a], b = points[best.b], span = a - b
        var pieces = [piece]
        var clip = pointClip + (a - point)
        for _ in 0..<best.repeats {
            pieces.append(MusicPlacer.Piece(clip: clip, track: b, cut: MusicPlacement.Cut(clipSeconds: Levels.round(clip, 6),
                fromTrackSeconds: a, toTrackSeconds: b, on: kind)))
            clip += span
        }
        return pieces
    }
}
