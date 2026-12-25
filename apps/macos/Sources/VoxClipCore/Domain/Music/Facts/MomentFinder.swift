import Foundation

/// Moments from level changes (README "Moments").
/// - Δ(n) is the whole level of the 2 s after frame n minus the 2 s before. Peaks of Δ of at least +5 dB (troughs of
///   −5 dB), 2 s apart, are refined to the 10 ms step with the largest 50 ms before/after change within 1 s, then to the
///   onset inside the frame.
/// - A drop: Δ ≥ 6 dB, a step of at least 4 dB within 50 ms, the 4 s after stay 4 dB above the 2 s before, and the
///   change holds (`held`): 0.3–1.3 s after against the second before ≥ max(4, Δ/2); 0.3–0.6 s after against the 0.3 s
///   before ≥ max(3, 0.4 Δ); the next second moves on by at most max(3, 0.35 Δ) (a swell keeps climbing, a drop levels).
/// - A break: the same downwards (Δ ≤ −6 dB, a fall of 4 dB within 50 ms, 4 dB under for 4 s, and it holds).
/// - A hard stop: sound in at least 60 % of the 0.5 s before, then a fall of 20 dB within 60 ms to under the sound
///   threshold + 3 dB for at least 0.15 s, with sound again later (silence to the end is the ending).
/// - A build-up: walking back from a drop (or the stop before it) along the 0.5 s level of the whole and of the highs, the
///   level keeps falling (rises of at most 1.5 dB) for 1.5–16 s and 4 dB or more in all.
/// - The first loud point: the first 400 ms level inside the sound within 3 dB of the loud level, at the onset that gets
///   it there (sharp), or at the window itself when no onset does (gradual).
/// - Every published change in dB is measured at the published frame: the 2 s after against the 2 s before.
/// - The ending: the last sound, and how the track gets there (fade, cold stop, ringing out, or cut off by the file).
enum MomentFinder {
    struct Change {
        let frame: Int
        let seconds: Double
        let delta: Double
        let jump: Double
    }

    static func find(_ context: AnalysisContext, beat: BeatFacts) throws -> [MusicMoment] {
        guard let audible = context.audible else { return [] }
        let fs = context.frameSeconds
        let span = frames(MusicFactsMethod.changeSeconds, fs)
        let minimum = max(1, span / 2)
        let lower = audible.lowerBound + minimum, upper = audible.upperBound - minimum
        let second = frames(1, fs), settle = frames(0.3, fs)
        /// Most of the change must hold after the onset: the second after (from 0.3 s) against the second before.
        /// …and then level off: the second after that moves less than max(3, 0.35 Δ) in the same direction (a swell keeps going).
        /// The step itself must hold too: 0.3–0.6 s after against the 0.3 s before moves at least max(3, 0.4 Δ).
        func held(_ k: Int, _ delta: Double) -> Bool {
            let after: Double = context.whole.db(k + settle, k + settle + second)
            let before: Double = context.whole.db(k - second, k)
            let stepAfter: Double = context.whole.db(k + settle, k + 2 * settle)
            let stepBefore: Double = context.whole.db(k - settle, k)
            let later: Double = context.whole.db(k + settle + second, k + settle + 2 * second)
            // Signed towards the change, so one test serves rises and falls.
            let sign: Double = delta > 0 ? 1 : -1
            let size: Double = abs(delta)
            let change: Double = sign * (after - before)
            let step: Double = sign * (stepAfter - stepBefore)
            let further: Double = sign * (later - after)
            let holds: Bool = change >= max(4, 0.5 * size)
            let sharp: Bool = step >= max(3, 0.4 * size)
            let levels: Bool = further <= max(3, 0.35 * size)
            return holds && sharp && levels
        }
        var moments: [MusicMoment] = []
        let ending = endingMoment(context, audible)
        let endingStart = ending.map { frames($0.seconds, fs) } ?? audible.upperBound
        let step = frames(0.05, fs)
        func jump(_ index: Int) -> Double { context.whole.db(index, index + step) - context.whole.db(index - step, index) }

        // Hard stops, found directly.
        var stops: [(start: Int, end: Int)] = []
        var index = audible.lowerBound + frames(0.5, fs)
        let gate = context.threshold + 3
        var soundingBefore = [Int](repeating: 0, count: context.count + 1)
        for frame in 0..<context.count { soundingBefore[frame + 1] = soundingBefore[frame] + (context.wholeDb[frame] > context.threshold + 6 ? 1 : 0) }
        let halfSecond = frames(0.5, fs)
        while index < endingStart - step {
            let sounding = soundingBefore[index] - soundingBefore[index - halfSecond]
            if Double(sounding) >= 0.6 * Double(halfSecond),
               context.whole.db(index - 6, index) - context.whole.db(index + 1, index + 7) >= 20,
               context.whole.db(index + 1, index + 1 + frames(0.15, fs)) <= gate {
                var end = index + 1
                while end < audible.upperBound && context.wholeDb[end] <= context.threshold + 6 { end += 1 }
                if end < audible.upperBound {
                    let stop = context.fallTime(index)
                    stops.append((index, end))
                    moments.append(MusicMoment(kind: .hardStop, seconds: Levels.ms(stop), sharp: true, endSeconds: Levels.ms(context.onsetTime(end)),
                                          strengthDb: Levels.tenth(context.whole.db(index + 1, end) - context.whole.db(index - span, index)),
                                          parts: [], afterStopSeconds: nil, ending: nil))
                    index = end
                    continue
                }
            }
            index += 1
        }

        guard upper > lower else {
            if let ending { moments.append(ending) }
            return sorted(moments)
        }
        try Task.checkCancellation()
        /// The whole level of the 2 s after frame `index` against the 2 s before, inside the sound.
        func contrast(_ index: Int) -> Double {
            context.whole.db(index, min(audible.upperBound, index + span)) - context.whole.db(max(audible.lowerBound, index - span), index)
        }
        var delta = [Double](repeating: 0, count: context.count)
        for index in lower..<upper { delta[index] = contrast(index) }
        /// The largest rise (or fall) within 2 s either side; ties go to the earliest.
        func isExtreme(_ index: Int, rising: Bool) -> Bool {
            let sign: Double = rising ? 1 : -1
            let value: Double = sign * delta[index]
            for other in max(lower, index - span)..<min(upper, index + span + 1) where other != index {
                let competitor: Double = sign * delta[other]
                if competitor > value || (competitor == value && other < index) { return false }
            }
            return true
        }
        var rises: [Change] = [], falls: [Change] = []
        for index in lower..<upper {
            let rising = delta[index] >= MusicFactsMethod.changeFloorDb
            guard rising || delta[index] <= -MusicFactsMethod.changeFloorDb, isExtreme(index, rising: rising) else { continue }
            var best = index, bestJump = rising ? -Double.infinity : Double.infinity
            for candidate in max(lower, index - span / 2)..<min(upper, index + span / 2 + 1) {
                let value = jump(candidate)
                if rising ? value > bestJump : value < bestJump { bestJump = value; best = candidate }
            }
            if rising {
                if !rises.contains(where: { abs($0.frame - best) < frames(1, fs) }) {
                    rises.append(Change(frame: best, seconds: context.onsetTime(best), delta: delta[index], jump: bestJump))
                }
            } else if !falls.contains(where: { abs($0.frame - best) < frames(1, fs) }) {
                falls.append(Change(frame: best, seconds: context.fallTime(best), delta: delta[index], jump: bestJump))
            }
        }

        // Breaks.
        for fall in falls where fall.frame < endingStart - frames(0.5, fs) && fall.delta <= MusicFactsMethod.breakDb && fall.jump <= -4 {
            let k = fall.frame
            guard !stops.contains(where: { abs($0.start - k) <= frames(0.3, fs) }) else { continue }
            guard context.whole.db(k, k + 2 * span) <= context.whole.db(k - span, k) - 4, held(k, fall.delta) else { continue }
            let before = context.whole.db(k - span, k)
            var end = k + span
            while end < endingStart && context.whole.db(end, end + span / 2) < before - 3 { end += step }
            let parts = changedParts(context, k, span, rising: false)
            let back = rises.first { $0.frame > k && $0.frame <= end + span / 2 }
            let endSeconds = back?.seconds ?? Double(min(end, endingStart)) * fs
            moments.append(MusicMoment(kind: .breakdown, seconds: Levels.ms(fall.seconds), sharp: true, endSeconds: Levels.ms(endSeconds),
                                  strengthDb: Levels.tenth(contrast(k)), parts: parts, afterStopSeconds: nil, ending: nil))
        }

        // Drops and their build-ups.
        var drops: [(frame: Int, seconds: Double)] = []
        for rise in rises where rise.delta >= MusicFactsMethod.dropDb && rise.jump >= 4 {
            let k = rise.frame
            let gap = stops.last { $0.end >= k - 3 && $0.end <= k + 3 && $0.end - $0.start <= frames(1.5, fs) }
            let restart = gap != nil
            guard restart || k - audible.lowerBound >= frames(1.0, fs), k < endingStart else { continue }
            guard (context.whole.db(k, k + 2 * span) >= context.whole.db(k - span, k) + 4 && held(k, rise.delta)) || restart else { continue }
            let parts = changedParts(context, k, span, rising: true)
            let pause = gap.map { context.onsetTime($0.end) - context.fallTime($0.start) }
            moments.append(MusicMoment(kind: .drop, seconds: Levels.ms(rise.seconds), sharp: true, endSeconds: nil,
                                  strengthDb: Levels.tenth(contrast(k)), parts: parts, afterStopSeconds: pause.map(Levels.ms), ending: nil))
            drops.append((k, rise.seconds))
            if let build = buildUp(context, before: gap?.start ?? k, dropSeconds: rise.seconds) { moments.append(build) }
        }

        // First loud point, looked for only inside the sound.
        if let first = context.shortTermDb[audible].firstIndex(where: { $0 >= context.loudDb - 3 }) {
            let near = drops.first { abs($0.frame - first) <= frames(0.5, fs) }
            var seconds = near?.seconds ?? Double(first) * fs
            var sharp = near != nil
            if near == nil {
                var best = first, bestJump = -Double.infinity
                for candidate in Self.span(max(audible.lowerBound + 1, first - frames(0.1, fs)), min(audible.upperBound, first + frames(0.3, fs))) {
                    let value = jump(candidate)
                    if value > bestJump { bestJump = value; best = candidate }
                }
                if bestJump >= 3 { seconds = context.onsetTime(best); sharp = true }
            }
            let level = context.shortTermDb[max(0, min(context.count - 1, frames(seconds, fs) + frames(0.2, fs)))]
            moments.append(MusicMoment(kind: .firstLoud, seconds: Levels.ms(seconds), sharp: sharp, endSeconds: nil, strengthDb: Levels.tenth(level),
                                  parts: [], afterStopSeconds: nil, ending: nil))
        }
        if let ending { moments.append(ending) }
        return sorted(moments)
    }

    static func sorted(_ moments: [MusicMoment]) -> [MusicMoment] {
        moments.sorted { $0.seconds != $1.seconds ? $0.seconds < $1.seconds : order($0.kind) < order($1.kind) }
    }

    static func order(_ kind: MusicMoment.Kind) -> Int { MusicMoment.Kind.allCases.firstIndex(of: kind) ?? 0 }

    /// A range that is empty rather than a trap when `upper` < `lower`.
    static func span(_ lower: Int, _ upper: Int) -> Range<Int> { lower..<max(lower, upper) }

    /// What changes at frame `k`, comparing the 2 s after with the 2 s before: the low band by ±6 dB, the attacks (onset
    /// strength ×1.8 or ÷1.8, or the low band's rises ×2), the high band by ±6 dB when the attacks did not change.
    static func changedParts(_ context: AnalysisContext, _ k: Int, _ span: Int, rising: Bool) -> [MusicMoment.Part] {
        let sign = rising ? 1.0 : -1.0
        let low = sign * (context.low.db(k, k + span) - context.low.db(k - span, k))
        let high = sign * (context.high.db(k, k + span) - context.high.db(k - span, k))
        let before = context.fluxLane.mean(k - span, k), after = context.fluxLane.mean(k + 1, k + span)
        var lowBefore = 0.0, lowAfter = 0.0
        for index in Self.span(max(0, k - span), k) { lowBefore += context.lowFlux[index] }
        for index in Self.span(k + 1, min(context.count, k + span)) { lowAfter += context.lowFlux[index] }
        let onsets = rising ? after >= 1.8 * before && after > 0 : before >= 1.8 * after && before > 0
        let kicks = rising ? lowAfter >= 2 * lowBefore && lowAfter > 0 : lowBefore >= 2 * lowAfter && lowBefore > 0
        let drums = onsets || kicks
        var parts: [MusicMoment.Part] = []
        if low >= 6 { parts.append(.low) }
        if drums { parts.append(.attacks) }
        if high >= 6 && !drums { parts.append(.high) }
        return parts
    }

    /// Walks back from `end` along the 0.5 s trailing level, every 0.1 s, while it keeps falling (a rise of at most
    /// 1.5 dB above the lowest so far), for at most 16 s; the build-up starts at the lowest point. Levels are floored at
    /// the sound threshold, so silence before a part starts is not a climb.
    static func buildUp(_ context: AnalysisContext, before end: Int, dropSeconds: Double) -> MusicMoment? {
        let fs = context.frameSeconds
        let smooth = frames(0.5, fs), sample = frames(0.1, fs)
        let lowest = max((context.audible?.lowerBound ?? 0) + smooth, end - frames(16, fs))
        struct Fit { let start: Int; let rise: Double; let highs: Bool }
        var best: Fit?
        for (lane, highs) in [(context.whole, false), (context.high, true)] {
            let floor = highs ? context.loudDb - 50 : context.threshold
            func level(_ index: Int) -> Double { max(floor, lane.db(index - smooth, index)) }
            let top = level(end)
            var minimum = top
            var walked: [(Int, Double)] = []
            var cursor = end - sample
            while cursor >= lowest {
                let value = level(cursor)
                if value > minimum + 1.5 { break }
                minimum = min(minimum, value)
                walked.append((cursor, value))
                cursor -= sample
            }
            // The climb starts at the latest point still within 1 dB of the lowest level walked back to.
            guard let start = walked.first(where: { $0.1 <= minimum + 1 }) else { continue }
            let minimumAt = start.0
            let rise = top - start.1, length = Double(end - minimumAt) * fs
            guard rise >= 4, length >= 1.5, minimum > floor + 0.5 else { continue }
            if best == nil || rise > best!.rise { best = Fit(start: minimumAt, rise: rise, highs: highs) }
        }
        guard let best else { return nil }
        let start = Double(best.start) * fs
        return MusicMoment(kind: .buildUp, seconds: Levels.ms(start), sharp: false, endSeconds: Levels.ms(dropSeconds),
                      strengthDb: Levels.tenth(best.rise), parts: best.highs ? [.high] : [], afterStopSeconds: nil, ending: nil)
    }

    /// How the track ends. The reference is the 75th percentile of the 1 s level over the last 30 s of sound. A fade
    /// starts at the earliest point within 8 s before the level falls 3 dB under the reference where the 0.5 s level is
    /// already falling (0.75 dB lower 1 s later) and never comes back more than 1 dB above itself. A fade of 2 s or more
    /// is a fade-out; otherwise the track stops cold, the file cuts the music off (sound to the last frame), or a last hit
    /// rings out. `endSeconds` is the end of sound.
    static func endingMoment(_ context: AnalysisContext, _ audible: Range<Int>) -> MusicMoment? {
        let fs = context.frameSeconds
        let end = audible.upperBound
        let half = frames(0.5, fs), quarter = frames(0.25, fs), second = frames(1, fs)
        let from = max(audible.lowerBound, end - frames(30, fs))
        var levels: [Double] = []
        for index in from..<end { levels.append(context.whole.db(index - half, index + half)) }
        guard let reference = Levels.percentile(levels, 0.75) else { return nil }
        var below = end - 1
        while below > from && context.whole.db(below - half, below + half) < reference - 3 { below -= 1 }
        func short(_ index: Int) -> Double { context.whole.db(index - quarter, index + quarter) }
        let earliest = max(from, below - frames(8, fs))
        let last = max(earliest + 1, end - quarter)
        // laterMaximum[i]: the highest 0.5 s level from frame earliest + i to the end.
        var laterMaximum = [Double](repeating: -Double.infinity, count: last - earliest + 1)
        var running = -Double.infinity
        for index in stride(from: last - 1, through: earliest, by: -1) {
            running = max(running, short(index))
            laterMaximum[index - earliest] = running
        }
        var fadeStart = below
        var candidate = below - 1
        while candidate >= earliest {
            let value = short(candidate)
            let falling = short(candidate + half) <= value - 0.5
            let stays = candidate + 1 < last ? laterMaximum[candidate + 1 - earliest] <= value + 1 : true
            if falling && stays { fadeStart = candidate } else if candidate < below - second { break }
            candidate -= 1
        }
        let endSeconds = min(context.features.durationSeconds, Double(end) * fs)
        let fileEnd = end >= context.count - 1
        let fade = Double(end - fadeStart) * fs
        let tail = context.whole.db(end - 10, end)
        if fade >= 2 && tail < reference - 6 {
            let start = Double(fadeStart) * fs
            let kind: MusicMoment.Ending = fileEnd && tail > reference - 20 ? .fadesToFileEnd : .fadesOut
            return MusicMoment(kind: .ending, seconds: Levels.ms(start), sharp: false, endSeconds: Levels.ms(endSeconds),
                          strengthDb: Levels.tenth(tail - reference), parts: [], afterStopSeconds: nil, ending: kind)
        }
        if tail >= reference - 12 {
            if fileEnd {
                return MusicMoment(kind: .ending, seconds: Levels.ms(endSeconds), sharp: true, endSeconds: Levels.ms(endSeconds), strengthDb: 0,
                              parts: [], afterStopSeconds: nil, ending: .fileStops)
            }
            let stop = context.fallTime(end)
            return MusicMoment(kind: .ending, seconds: Levels.ms(stop), sharp: true, endSeconds: Levels.ms(stop),
                          strengthDb: Levels.tenth(context.threshold - tail), parts: [], afterStopSeconds: nil, ending: .stopsCold)
        }
        var hit = fadeStart, bestJump = -Double.infinity
        let step = frames(0.05, fs)
        for candidate in Self.span(max(audible.lowerBound + step, end - frames(4, fs)), max(audible.lowerBound + step + 1, end - step)) {
            let value = context.whole.db(candidate, candidate + step) - context.whole.db(candidate - step, candidate)
            if value > bestJump { bestJump = value; hit = candidate }
        }
        let hitSeconds = context.onsetTime(hit)
        return MusicMoment(kind: .ending, seconds: Levels.ms(hitSeconds), sharp: true, endSeconds: Levels.ms(endSeconds),
                      strengthDb: Levels.tenth(tail - reference), parts: [], afterStopSeconds: nil, ending: .ringsOut)
    }
}
