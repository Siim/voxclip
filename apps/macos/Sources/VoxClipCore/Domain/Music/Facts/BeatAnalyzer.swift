import Foundation

/// Tempo and beats from the onset strength (README "Beats"):
/// 1. the onset strength smoothed by [1 2 3 2 1]/9, minus its 1 s running mean, autocorrelated over the sound (unbiased,
///    normalised by lag 0);
/// 2. of the local maxima with periods of 0.3–1.0 s, the highest r × exp(−½ log2(bpm / 105)²); then half that period when
///    its pulse is at least 92 % as strong and not above 180 BPM (a metronome, not eighth notes);
/// 3. the same in 10 s windows every 2.5 s, weighed towards the track's period (σ ½ octave), grouped into stretches of one
///    tempo or none; where two tempos meet, the boundary is refined with 4 s windows;
/// 4. beats by dynamic programming (Ellis 2007) in each stretch, refined to the onset inside the frame; confidence is
///    pulse clarity × beat coverage × evenness × salience (onsets on the beat against between beats);
/// 5. bars afterwards (`addBars`, BarAnalyzer), once the drops are known.
enum BeatAnalyzer {
    struct Result {
        var facts: BeatFacts
        var sections: [Section] = []
    }

    static func analyze(_ context: AnalysisContext) throws -> Result {
        guard let audible = context.audible else { return Result(facts: .none(.silent)) }
        let fs = context.frameSeconds
        let soundSeconds = Double(audible.count) * fs
        guard soundSeconds >= MusicFactsMethod.minimumBeatSeconds else { return Result(facts: .none(.tooShort)) }
        let centred = centredOnsets(context, audible)
        let minimumLag = Int((MusicFactsMethod.shortestBeat / fs).rounded(.up))
        let maximumLag = Int((MusicFactsMethod.longestBeat / fs).rounded(.down))
        try Task.checkCancellation()
        let correlation = autocorrelation(centred, audible, maximumLag: maximumLag + 2)
        guard let choice = choosePeriod(correlation, minimumLag: minimumLag, maximumLag: maximumLag, frameSeconds: fs) else {
            return Result(facts: .none(.noPulse))
        }
        let global = choice.peak

        // Local tempo windows.
        let window = frames(MusicFactsMethod.windowSeconds, fs), hop = frames(MusicFactsMethod.windowHopSeconds, fs)
        var starts: [Int] = []
        if audible.count <= window { starts = [audible.lowerBound] } else {
            var start = audible.lowerBound
            while start + window <= audible.upperBound { starts.append(start); start += hop }
            if let last = starts.last, last + window < audible.upperBound { starts.append(audible.upperBound - window) }
        }
        let localLow = max(4, Int((global.lag / 1.6).rounded(.down))), localHigh = Int((global.lag * 1.6).rounded(.up))
        var windows: [Window] = []
        for start in starts {
            try Task.checkCancellation()
            let range = start..<min(audible.upperBound, start + window)
            let local = autocorrelation(centred, range, maximumLag: localHigh + 2)
            // Near the whole track's period: r × exp(−½ (log2(lag / period) / 0.5)²), so a window keeps the track's
            // metrical level unless the old pulse is gone.
            let peak = bestPeak(local, from: localLow, to: localHigh) { lag in
                let octaves = log2(lag / global.lag) / 0.5
                return exp(-0.5 * octaves * octaves)
            }
            let lag = peak.map { $0.value >= MusicFactsMethod.windowClarityFloor ? $0.lag : 0 } ?? 0
            windows.append(Window(range: range, lag: lag > 0 ? lag : nil, clarity: peak?.value ?? 0))
        }
        let groups = try refineBoundaries(group(windows, audible: audible, global: global.lag, single: audible.count <= window), centred, fs)
        let beatFrames = groups.filter { $0.lag != nil }.reduce(0) { $0 + $1.range.count }
        let coverage = Double(beatFrames) / Double(audible.count)
        let clarity = global.value
        let coverageShown = Levels.round(coverage, 2)
        guard coverage >= MusicFactsMethod.minimumBeatCoverage else {
            return Result(facts: .none(.lowCoverage, confidence: Levels.round(clarity * coverage, 2), coverage: coverageShown))
        }

        // Beats per stretch of one tempo.
        var sections: [Section] = []
        for group in groups {
            try Task.checkCancellation()
            guard let lag = group.lag else { continue }
            let local = autocorrelation(centred, group.range, maximumLag: Int((lag * 1.2).rounded(.up)) + 2)
            let refined = groups.count == 1 ? global.lag
                : (bestPeak(local, from: max(4, Int((lag / 1.15).rounded(.down))), to: Int((lag * 1.15).rounded(.up)))?.lag ?? lag)
            let tracked = trackBeats(context.flux, group.range, period: refined)
            guard tracked.count >= 8 else { continue }
            let times = tracked.map { refineBeat(context, $0) }
            sections.append(Section(range: group.range, period: refined * fs, frames: tracked, times: times))
        }
        guard !sections.isEmpty else { return Result(facts: .none(.noRun, confidence: Levels.round(clarity, 2), coverage: coverageShown)) }
        for index in sections.indices { sections[index].fitGrid() }

        let main = sections.max { $0.range.count < $1.range.count }!
        let jitter = sections.map(\.jitterMs).max() ?? 0
        var onBeat = 0.0, offBeat = 0.0
        for section in sections { let (on, off) = salience(context.flux, section.frames, period: section.period / fs); onBeat += on; offBeat += off }
        let salience = offBeat > 0 ? onBeat / offBeat : 10
        let clarityShare = max(0, min(1, (clarity - 0.1) / 0.4))
        let coverageShare = max(0, min(1, coverage / 0.8))
        let jitterShare = max(0, min(1, 1 - max(0, jitter - 15) / 35))
        let salienceShare = max(0, min(1, (salience - MusicFactsMethod.salienceFloor) / (MusicFactsMethod.salienceFull - MusicFactsMethod.salienceFloor)))
        let confidence = Levels.round(clarityShare * coverageShare * jitterShare * salienceShare, 2)
        guard confidence >= MusicFactsMethod.weakBeat else {
            return Result(facts: .none(salienceShare < 0.5 ? .notOnTheBeat : .faint, confidence: confidence, coverage: coverageShown))
        }
        let state: BeatFacts.State = confidence >= MusicFactsMethod.clearBeat ? .clear : .weak
        let fileEnd = context.features.durationSeconds
        let tempoSections = sections.map { section in
            TempoSection(startSeconds: Levels.ms(section.times.first!),
                         endSeconds: Levels.ms(min(fileEnd, section.times.last! + section.beatSeconds)),
                         bpm: Levels.round(60 / section.beatSeconds, 1), beatSeconds: Levels.round(section.beatSeconds, 4),
                         jitterMs: Levels.round(section.jitterMs, 1), driftMs: Levels.round(section.driftMs, 1),
                         startBPM: Levels.round(section.startBPM, 1), endBPM: Levels.round(section.endBPM, 1),
                         beatCount: section.times.count)
        }
        let beats = sections.flatMap(\.times).map(Levels.ms)
        let mainBPM = 60 / main.beatSeconds
        let steady = sections.count == 1 && main.jitterMs <= 15 && abs(main.startBPM - main.endBPM) <= 0.01 * mainBPM
        let alternative = choice.alternativeFactor.map { Levels.round(mainBPM * $0, 1) }
        let facts = BeatFacts(state: state, confidence: confidence, coverage: coverageShown, bpm: Levels.round(mainBPM, 1),
                              alternativeBPM: alternative, steady: steady, sections: tempoSections, beats: beats)
        return Result(facts: facts, sections: sections)
    }

    /// Bars, once the moments are known (a drop on a beat can settle where bar 1 is): per section, from its own accents
    /// or its own drop (BarAnalyzer).
    static func addBars(_ result: inout Result, _ context: AnalysisContext, anchors: [Double]) throws {
        guard result.facts.state != .none, !result.sections.isEmpty else { return }
        guard let meter = try BarAnalyzer.meter(context, sections: result.sections, anchors: anchors) else { return }
        result.facts.beatsPerBar = meter.beatsPerBar
        result.facts.bars = meter.bars
        for (index, section) in meter.sections.enumerated() {
            guard let section else { continue }
            result.facts.sections[index].barSource = section.source
            result.facts.sections[index].barDropSeconds = section.dropSeconds.map(Levels.ms)
            result.facts.sections[index].barConfidence = section.confidence
            result.facts.sections[index].barSeconds = Levels.round(Double(meter.beatsPerBar) * result.sections[index].beatSeconds, 3)
        }
    }

    /// The onset strength on the beats against a quarter, half and three quarters of a beat later (each the largest
    /// within one frame): (Σ on, Σ mean of the three off).
    static func salience(_ flux: [Double], _ beats: [Int], period: Double) -> (Double, Double) {
        func around(_ frame: Int) -> Double {
            var value = 0.0
            for offset in -1...1 where frame + offset >= 0 && frame + offset < flux.count { value = max(value, flux[frame + offset]) }
            return value
        }
        var on = 0.0, off = 0.0
        for frame in beats {
            on += around(frame)
            var sum = 0.0
            for share in [0.25, 0.5, 0.75] { sum += around(frame + Int(EditingPrimitives.jsRound(share * period))) }
            off += sum / 3
        }
        return (on, off)
    }

    struct Window {
        let range: Range<Int>
        let lag: Double?
        let clarity: Double
    }

    struct Group {
        var range: Range<Int>
        var lag: Double?
        var lags: [Double]
    }

    struct Section {
        let range: Range<Int>
        let period: Double
        let frames: [Int]
        let times: [Double]
        var beatSeconds = 0.0
        var origin = 0.0
        var numbers: [Int] = []
        /// Beat to beat unevenness: the RMS of t(i) − (t(i−1) + t(i+1))/2 over consecutive beats, divided by √1.5 (so it
        /// is the spread of one beat's timing), in ms. A slow drift in tempo does not count.
        var jitterMs = 0.0
        /// RMS distance from one straight grid, ms: drift and jitter together.
        var driftMs = 0.0
        /// Tempo over the first and last quarter of the beats (at least 8).
        var startBPM = 0.0
        var endBPM = 0.0

        /// Least squares grid t = origin + number × beatSeconds; a gap of about two periods counts two beats.
        mutating func fitGrid() {
            numbers = [0]
            for index in 1..<times.count {
                let step = max(1, Int(EditingPrimitives.jsRound((times[index] - times[index - 1]) / period)))
                numbers.append(numbers[index - 1] + step)
            }
            let count = Double(times.count)
            var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
            for index in times.indices {
                let x = Double(numbers[index]), y = times[index]
                sx += x; sy += y; sxx += x * x; sxy += x * y
            }
            let denominator = count * sxx - sx * sx
            beatSeconds = denominator > 0 ? (count * sxy - sx * sy) / denominator : period
            origin = (sy - beatSeconds * sx) / count
            var squares = 0.0
            for index in times.indices {
                let residual = times[index] - (origin + beatSeconds * Double(numbers[index]))
                squares += residual * residual
            }
            driftMs = (squares / count).squareRoot() * 1_000
            var local = 0.0, pairs = 0
            for index in 1..<max(1, times.count - 1) where numbers[index] - numbers[index - 1] == 1 && numbers[index + 1] - numbers[index] == 1 {
                let error = times[index] - (times[index - 1] + times[index + 1]) / 2
                local += error * error; pairs += 1
            }
            jitterMs = pairs > 0 ? (local / Double(pairs) / 1.5).squareRoot() * 1_000 : driftMs
            let quarter = max(8, times.count / 4)
            func tempo(_ slice: Range<Int>) -> Double {
                guard slice.count >= 2 else { return 60 / beatSeconds }
                let span = times[slice.upperBound - 1] - times[slice.lowerBound]
                let beats = Double(numbers[slice.upperBound - 1] - numbers[slice.lowerBound])
                return span > 0 ? 60 * beats / span : 60 / beatSeconds
            }
            startBPM = tempo(0..<min(times.count, quarter))
            endBPM = tempo(max(0, times.count - quarter)..<times.count)
        }
    }

    /// The onset strength smoothed by the triangle [1 2 3 2 1]/9 (so a period between two whole frames still lines up),
    /// minus its mean over the 1 s around each frame, inside `range`; 0 outside.
    static func centredOnsets(_ context: AnalysisContext, _ range: Range<Int>) -> [Double] {
        let half = frames(0.5, context.frameSeconds)
        let weights: [Double] = [1, 2, 3, 2, 1]
        var smooth = [Double](repeating: 0, count: context.count)
        for index in range {
            var sum = 0.0
            for (offset, weight) in weights.enumerated() {
                let frame = index + offset - 2
                if frame >= range.lowerBound && frame < range.upperBound { sum += weight * context.flux[frame] }
            }
            smooth[index] = sum / 9
        }
        var prefix = [Double](repeating: 0, count: context.count + 1)
        for index in 0..<context.count { prefix[index + 1] = prefix[index] + smooth[index] }
        var result = [Double](repeating: 0, count: context.count)
        for index in range {
            let start = max(range.lowerBound, index - half), end = min(range.upperBound, index + half + 1)
            result[index] = smooth[index] - (prefix[end] - prefix[start]) / Double(end - start)
        }
        return result
    }

    /// r(L) for L = 0…maximumLag over `range`: the mean product at lag L over the pairs inside the range, divided by the
    /// mean square. 0 when the range is silent.
    static func autocorrelation(_ values: [Double], _ range: Range<Int>, maximumLag: Int) -> [Double] {
        let count = range.count
        var result = [Double](repeating: 0, count: maximumLag + 1)
        guard count > 1 else { return result }
        values.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress! + range.lowerBound
            var energy = 0.0
            for index in 0..<count { energy += base[index] * base[index] }
            guard energy > 0 else { return }
            let mean0 = energy / Double(count)
            result[0] = 1
            for lag in 1...maximumLag where lag < count {
                var sum = 0.0
                for index in 0..<(count - lag) { sum += base[index] * base[index + lag] }
                result[lag] = sum / Double(count - lag) / mean0
            }
        }
        return result
    }

    struct Peak { let lag: Double; let value: Double }

    /// The local maximum of `r` with its lag in from…to whose value × weight(lag) is highest, refined by a parabola
    /// through it and its neighbours (the value returned is r's, unweighted).
    static func bestPeak(_ r: [Double], from: Int, to: Int, weight: (Double) -> Double = { _ in 1 }) -> Peak? {
        var best: Peak?, bestScore = 0.0
        let lower = max(1, from), upper = min(r.count - 2, to)
        guard lower <= upper else { return nil }
        for lag in lower...upper where r[lag] >= r[lag - 1] && r[lag] >= r[lag + 1] && r[lag] > 0 {
            let peak = refined(r, lag)
            let score = peak.value * weight(peak.lag)
            if best == nil || score > bestScore { best = peak; bestScore = score }
        }
        return best
    }

    static func refined(_ r: [Double], _ lag: Int) -> Peak {
        let left = r[lag - 1], centre = r[lag], right = r[lag + 1]
        let denominator = left - 2 * centre + right
        guard denominator < 0 else { return Peak(lag: Double(lag), value: centre) }
        let offset = max(-0.5, min(0.5, 0.5 * (left - right) / denominator))
        return Peak(lag: Double(lag) + offset, value: centre - 0.25 * (left - right) * offset)
    }

    /// The tempo prior: exp(−½ (log2(bpm / 105))²), a gentle preference for the middle of the range.
    static func prior(_ bpm: Double) -> Double {
        let octaves = log2(bpm / MusicFactsMethod.preferredBPM)
        return exp(-0.5 * octaves * octaves)
    }

    struct PeriodChoice {
        let peak: Peak
        /// The other reading's tempo as a multiple of the chosen one (2 or 0.5); nil when there is none.
        let alternativeFactor: Double?
    }

    /// Of the local maxima of r with periods of 0.3–1.0 s, the one with the highest r × prior; then half of it when that
    /// pulse is at least `fasterLevelShare` as strong (every beat about as strong as the one between: a metronome) and
    /// not faster than `fastestPreferredBPM`. The other reading: the level the faster rule replaced, or else a peak at
    /// half or double the period (within 6 %) at least `alternativeShare` as strong.
    static func choosePeriod(_ r: [Double], minimumLag: Int, maximumLag: Int, frameSeconds: Double) -> PeriodChoice? {
        var best: Peak?, bestScore = 0.0
        var peaks: [Peak] = []
        let lower = max(1, minimumLag), upper = min(r.count - 2, maximumLag)
        guard lower <= upper else { return nil }
        for lag in lower...upper where r[lag] >= r[lag - 1] && r[lag] >= r[lag + 1] && r[lag] > 0 {
            let peak = refined(r, lag)
            peaks.append(peak)
            let score = peak.value * prior(60 / (peak.lag * frameSeconds))
            if score > bestScore { bestScore = score; best = peak }
        }
        guard var chosen = best else { return nil }
        var replaced: Peak?
        for _ in 0..<2 {
            let centre = chosen.lag / 2
            guard centre >= Double(minimumLag) - 0.5, 60 / (centre * frameSeconds) <= MusicFactsMethod.fastestPreferredBPM else { break }
            let radius = max(1, Int((centre * 0.06).rounded(.up)))
            let low = Int(centre.rounded(.down)) - radius, high = Int(centre.rounded(.up)) + radius
            guard let candidate = bestPeak(r, from: low, to: high), candidate.value >= MusicFactsMethod.fasterLevelShare * chosen.value else { break }
            replaced = chosen
            chosen = candidate
        }
        if replaced != nil { return PeriodChoice(peak: chosen, alternativeFactor: 0.5) }
        var factor: Double?, strongest = MusicFactsMethod.alternativeShare * chosen.value
        for peak in peaks {
            let octaves = log2(peak.lag / chosen.lag)
            guard abs(abs(octaves) - 1) <= 0.09, peak.value >= strongest else { continue }
            strongest = peak.value
            factor = octaves > 0 ? 0.5 : 2
        }
        return PeriodChoice(peak: chosen, alternativeFactor: factor)
    }

    /// Runs of windows with one tempo (or none), at least two windows long, as frame ranges that tile the sound.
    static func group(_ windows: [Window], audible: Range<Int>, global: Double, single: Bool) -> [Group] {
        if single || windows.count == 1 {
            let lag = windows.first?.lag != nil ? global : nil
            return [Group(range: audible, lag: lag, lags: lag.map { [$0] } ?? [])]
        }
        var runs: [(first: Int, last: Int, lags: [Double], beat: Bool)] = []
        for (index, window) in windows.enumerated() {
            if let lag = window.lag {
                if var last = runs.last, last.beat, abs(log(lag / median(last.lags))) <= MusicFactsMethod.sameTempo {
                    last.last = index; last.lags.append(lag); runs[runs.count - 1] = last
                } else {
                    runs.append((index, index, [lag], true))
                }
            } else if var last = runs.last, !last.beat {
                last.last = index; runs[runs.count - 1] = last
            } else {
                runs.append((index, index, [], false))
            }
        }
        // Merge one-window runs into a neighbour: a lone beat window between beatless ones loses its beat; a lone
        // beatless or odd-tempo window inside beat takes its neighbours' tempo.
        var changed = true
        while changed && runs.count > 1 {
            changed = false
            for index in runs.indices where runs[index].last == runs[index].first {
                let previous = index > 0 ? runs[index - 1] : nil, next = index + 1 < runs.count ? runs[index + 1] : nil
                let target: Int
                if let previous, let next {
                    if previous.beat != next.beat { target = previous.last - previous.first >= next.last - next.first ? index - 1 : index + 1 }
                    else if previous.beat, let lag = runs[index].lags.first {
                        target = abs(log(lag / median(previous.lags))) <= abs(log(lag / median(next.lags))) ? index - 1 : index + 1
                    } else { target = index - 1 }
                } else { target = previous != nil ? index - 1 : index + 1 }
                var merged = runs[target]
                merged.first = min(merged.first, runs[index].first); merged.last = max(merged.last, runs[index].last)
                if merged.beat { merged.lags += runs[index].lags.isEmpty ? [] : runs[index].lags }
                let low = min(index, target)
                runs.replaceSubrange(low...(low + 1), with: [merged])
                changed = true
                break
            }
            // Join neighbours that ended up with the same tempo or both beatless.
            var joined: [(first: Int, last: Int, lags: [Double], beat: Bool)] = []
            for run in runs {
                if var last = joined.last, last.beat == run.beat,
                   !run.beat || abs(log(median(run.lags) / median(last.lags))) <= MusicFactsMethod.sameTempo {
                    last.last = run.last; last.lags += run.lags; joined[joined.count - 1] = last
                } else {
                    joined.append(run)
                }
            }
            if joined.count != runs.count { runs = joined; changed = true }
        }
        func centre(_ index: Int) -> Int { (windows[index].range.lowerBound + windows[index].range.upperBound) / 2 }
        var groups: [Group] = []
        for (index, run) in runs.enumerated() {
            let start = index == 0 ? audible.lowerBound : (centre(runs[index - 1].last) + centre(run.first)) / 2
            let end = index == runs.count - 1 ? audible.upperBound : (centre(run.last) + centre(runs[index + 1].first)) / 2
            let lag: Double? = run.beat ? (runs.count == 1 ? global : median(run.lags)) : nil
            groups.append(Group(range: start..<end, lag: lag, lags: run.lags))
        }
        return groups
    }

    /// Where one tempo hands over to the next: in 4 s windows every 0.25 s within 6 s of the rough boundary, the first
    /// window whose pulse at the new period beats the old one (r at the nearer whole lags), interpolated.
    static func refineBoundaries(_ groups: [Group], _ centred: [Double], _ fs: Double) throws -> [Group] {
        var groups = groups
        let half = frames(2, fs), step = frames(0.25, fs), reach = frames(6, fs), margin = frames(2, fs)
        for index in groups.indices.dropFirst() {
            try Task.checkCancellation()
            guard let old = groups[index - 1].lag, let new = groups[index].lag else { continue }
            let rough = groups[index].range.lowerBound
            let low = max(groups[index - 1].range.lowerBound + margin, rough - reach)
            let high = min(groups[index].range.upperBound - margin, rough + reach)
            guard low < high else { continue }
            func lead(_ centre: Int) -> Double {
                let r = autocorrelation(centred, max(0, centre - half)..<min(centred.count, centre + half), maximumLag: Int(max(old, new).rounded(.up)) + 1)
                func at(_ lag: Double) -> Double { max(r[Int(lag.rounded(.down))], r[min(r.count - 1, Int(lag.rounded(.up)))]) }
                return at(old) - at(new)
            }
            var previous: (Int, Double)?
            var centre = low
            while centre <= high {
                let value = lead(centre)
                if let (before, beforeValue) = previous, beforeValue > 0, value <= 0 {
                    let share = beforeValue / (beforeValue - value)
                    let boundary = before + Int(EditingPrimitives.jsRound(share * Double(centre - before)))
                    groups[index - 1].range = groups[index - 1].range.lowerBound..<boundary
                    groups[index].range = boundary..<groups[index].range.upperBound
                    break
                }
                previous = (centre, value)
                centre += step
            }
        }
        return groups
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 1 }
        let sorted = values.sorted()
        return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
    }

    /// Ellis's beat tracker: C(n) = o(n) + max(0, max over m in [n − 2P, n − P/2] of C(m) − tightness × ln((n − m)/P)²),
    /// with o the onset strength over its standard deviation; the best end in the last period, traced back.
    static func trackBeats(_ flux: [Double], _ range: Range<Int>, period: Double) -> [Int] {
        let count = range.count
        guard count > Int(period * 2) else { return [] }
        var mean = 0.0
        for index in range { mean += flux[index] }
        mean /= Double(count)
        var variance = 0.0
        for index in range { variance += (flux[index] - mean) * (flux[index] - mean) }
        let deviation = (variance / Double(count)).squareRoot()
        guard deviation > 0 else { return [] }
        let shortest = max(1, Int(EditingPrimitives.jsRound(period / 2))), longest = Int(EditingPrimitives.jsRound(period * 2))
        var penalty = [Double](repeating: 0, count: longest + 1)
        for gap in shortest...longest { let x = log(Double(gap) / period); penalty[gap] = MusicFactsMethod.tightness * x * x }
        var score = [Double](repeating: 0, count: count)
        var previous = [Int](repeating: -1, count: count)
        for index in 0..<count {
            let onset = flux[range.lowerBound + index] / deviation
            var best = 0.0, from = -1
            if index >= shortest {
                for gap in shortest...min(longest, index) {
                    let value = score[index - gap] - penalty[gap]
                    if value > best { best = value; from = index - gap }
                }
            }
            score[index] = onset + best
            previous[index] = from
        }
        let tail = max(0, count - Int(period.rounded(.up)))
        var end = tail
        for index in tail..<count where score[index] > score[end] { end = index }
        var beats: [Int] = []
        var cursor = end
        while cursor >= 0 { beats.append(range.lowerBound + cursor); cursor = previous[cursor] }
        return beats.reversed()
    }

    /// A beat's time: the onset inside the frame, in the band whose level rose most there.
    static func refineBeat(_ context: AnalysisContext, _ frame: Int) -> Double {
        var bestBand = 0, bestRise = -Double.infinity
        for band in 0..<MusicBands.count where frame > 0 {
            let rise = context.bandDb[band][frame] - context.bandDb[band][frame - 1]
            if rise > bestRise { bestRise = rise; bestBand = band }
        }
        return context.onsetTime(frame, lane: context.bandLanes[bestBand])
    }
}
