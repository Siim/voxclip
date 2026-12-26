import Foundation

/// Bars from accents on the beats. Each beat's accent is the sum of three z-scores (each clipped to −3…4): the rise of the
/// low band at the beat (kick and bass notes), the change of the four middle bands' levels from the beat before to the
/// beat after (chord changes), and half the rise of the whole level (new sections). For 4 and 3 beats a bar, the beats
/// with the same number modulo the bar share a phase; a phase's score is its mean accent minus the other phases'. The bar
/// length whose best phase stands furthest above the rest, weighed over the sections, is the track's. Then each section
/// with at least four bars of beats decides for itself: bars from its accents when its best phase is at least
/// `barMargin` standard errors above its second best; else bars from its strongest drop on one of its beats, when the
/// bar length is clear in it (strength at least `dropBarStrength` and `meterLead` above the other length); else none.
enum BarAnalyzer {
    struct SectionBars {
        let source: BarSource
        let dropSeconds: Double?
        let confidence: Double
        let phase: Int
    }

    struct Meter {
        let beatsPerBar: Int
        let bars: [MusicBar]
        /// Per section of the beat analysis; nil where the section has no bars.
        let sections: [SectionBars?]
    }

    /// One section's phase statistics for one bar length.
    struct Stats { let strength: Double; let margin: Double; let phase: Int; let weight: Double }

    /// `anchors`: drop times, strongest first.
    static func meter(_ context: AnalysisContext, sections: [BeatAnalyzer.Section], anchors: [Double] = []) throws -> Meter? {
        var accents: [[Double]] = sections.map { _ in [] }
        var lowRise: [Double] = [], change: [Double] = [], lift: [Double] = [], onset: [Double] = []
        // The beat windows start 30 ms before the beat's frame, so an onset late in the frame before stays after the line.
        let lead = frames(0.03, context.frameSeconds)
        for section in sections {
            try Task.checkCancellation()
            let beat = max(1, frames(section.beatSeconds, context.frameSeconds))
            for frame in section.frames {
                var rise = 0.0, strength = 0.0
                for offset in -1...1 where frame + offset > 0 && frame + offset < context.count {
                    rise = max(rise, context.lowFlux[frame + offset]); strength = max(strength, context.flux[frame + offset])
                }
                lowRise.append(rise)
                onset.append(strength)
                let at = frame - lead
                var profile = 0.0
                for band in 1...4 {
                    profile += abs(context.bandLanes[band].db(at, at + beat) - context.bandLanes[band].db(at - beat, at))
                }
                change.append(profile)
                lift.append(max(0, context.whole.db(at, at + beat) - context.whole.db(at - beat, at)))
            }
        }
        let z1 = zScores(lowRise), z2 = zScores(change), z3 = zScores(lift), z4 = zScores(onset)
        var cursor = 0
        for (index, section) in sections.enumerated() {
            for _ in section.frames {
                accents[index].append(z1[cursor] + z2[cursor] + 0.5 * z3[cursor] + 0.5 * z4[cursor])
                cursor += 1
            }
        }
        // stats[m][section] for m = 4 (index 0) and 3 (index 1).
        let lengths = [4, 3]
        var stats: [[Stats?]] = []
        for beatsPerBar in lengths {
            stats.append(sections.indices.map { phaseStats(accents[$0], sections[$0].numbers, beatsPerBar) })
        }
        func weighted(_ choice: Int) -> Double? {
            var strength = 0.0, weight = 0.0
            for item in stats[choice] { if let item { strength += item.weight * item.strength; weight += item.weight } }
            return weight > 0 ? strength / weight : nil
        }
        let scores = lengths.indices.compactMap { index in weighted(index).map { (index, $0) } }
        guard let chosen = scores.max(by: { $0.1 < $1.1 })?.0 else { return nil }
        let beatsPerBar = lengths[chosen], other = 1 - chosen

        var decided: [SectionBars?] = []
        for index in sections.indices {
            guard let own = stats[chosen][index] else { decided.append(nil); continue }
            if own.margin >= MusicFactsMethod.barMargin {
                decided.append(SectionBars(source: .accents, dropSeconds: nil,
                                           confidence: Levels.round(max(0, min(1, (own.margin - 1) / 6)), 2), phase: own.phase))
                continue
            }
            let rival = stats[other][index]?.strength ?? 0
            guard own.strength >= MusicFactsMethod.dropBarStrength, own.strength >= rival + MusicFactsMethod.meterLead else {
                decided.append(nil); continue
            }
            var found: SectionBars?
            let section = sections[index]
            search: for anchor in anchors {
                for (number, time) in zip(section.numbers, section.times) where abs(time - anchor) <= MusicFactsMethod.anchorTolerance {
                    found = SectionBars(source: .drop, dropSeconds: anchor,
                                        confidence: Levels.round(max(0, min(MusicFactsMethod.dropBarConfidence, own.strength / 6)), 2),
                                        phase: number % beatsPerBar)
                    break search
                }
            }
            decided.append(found)
        }

        var bars: [MusicBar] = []
        let fs = context.frameSeconds
        let audibleEnd = Double(context.audible?.upperBound ?? context.count) * fs
        let fileEnd = context.features.durationSeconds
        for (index, section) in sections.enumerated() {
            guard let decision = decided[index], let lastNumber = section.numbers.last, let lastTime = section.times.last else { continue }
            var byNumber: [Int: Double] = [:]
            for (number, time) in zip(section.numbers, section.times) { byNumber[number] = time }
            var number = decision.phase
            var starts: [(number: Int, time: Double)] = []
            while number <= lastNumber {
                starts.append((number, byNumber[number] ?? section.origin + Double(number) * section.beatSeconds))
                number += beatsPerBar
            }
            let barLength = Double(beatsPerBar) * section.beatSeconds
            let sectionEnd = min(fileEnd, lastTime + section.beatSeconds)
            for (position, start) in starts.enumerated() where start.time < audibleEnd {
                let beatsThere = start.number + beatsPerBar - 1 <= lastNumber
                var length = position + 1 < starts.count ? starts[position + 1].time - start.time : barLength
                let whole = beatsThere && start.time + length <= fileEnd + 0.001
                if !whole { length = max(0, min(length, sectionEnd - start.time, fileEnd - start.time)) }
                guard length > 0 else { continue }
                let first = frames(start.time, fs), last = max(first + 1, frames(start.time + length, fs))
                bars.append(MusicBar(startSeconds: Levels.ms(start.time), seconds: Levels.ms(length), whole: whole, section: index,
                                wholeDb: Levels.tenth(max(Levels.silenceDb, context.whole.db(first, last))),
                                lowDb: Levels.tenth(max(Levels.silenceDb, context.low.db(first, last))),
                                middleDb: Levels.tenth(max(Levels.silenceDb, context.middle.db(first, last))),
                                highDb: Levels.tenth(max(Levels.silenceDb, context.high.db(first, last)))))
            }
        }
        guard !bars.isEmpty else { return nil }
        let kept = decided.enumerated().map { index, item in bars.contains { $0.section == index } ? item : nil }
        return Meter(beatsPerBar: beatsPerBar, bars: bars, sections: kept)
    }

    /// The phase statistics of one section for `beatsPerBar`: nil with fewer than four bars of beats.
    static func phaseStats(_ values: [Double], _ numbers: [Int], _ beatsPerBar: Int) -> Stats? {
        guard values.count >= 4 * beatsPerBar else { return nil }
        var sums = [Double](repeating: 0, count: beatsPerBar), counts = [Double](repeating: 0, count: beatsPerBar)
        var total = 0.0
        for (value, number) in zip(values, numbers) {
            sums[number % beatsPerBar] += value; counts[number % beatsPerBar] += 1; total += value
        }
        var scores = [Double](repeating: 0, count: beatsPerBar)
        for phase in 0..<beatsPerBar {
            let others = Double(values.count) - counts[phase]
            guard counts[phase] > 0, others > 0 else { continue }
            scores[phase] = sums[phase] / counts[phase] - (total - sums[phase]) / others
        }
        let mean = total / Double(values.count)
        var variance = 0.0
        for value in values { variance += (value - mean) * (value - mean) }
        let deviation = max(1e-9, (variance / Double(values.count)).squareRoot())
        let error = deviation * (2 * Double(beatsPerBar) / Double(values.count)).squareRoot()
        let order = scores.indices.sorted { scores[$0] != scores[$1] ? scores[$0] > scores[$1] : $0 < $1 }
        let best = order[0], second = order[1]
        return Stats(strength: scores[best] / error, margin: (scores[best] - scores[second]) / error, phase: best,
                     weight: Double(values.count))
    }

    static func zScores(_ values: [Double]) -> [Double] {
        guard !values.isEmpty else { return [] }
        var mean = 0.0
        for value in values { mean += value }
        mean /= Double(values.count)
        var variance = 0.0
        for value in values { variance += (value - mean) * (value - mean) }
        let deviation = (variance / Double(values.count)).squareRoot()
        guard deviation > 0 else { return values.map { _ in 0 } }
        return values.map { max(-3, min(4, ($0 - mean) / deviation)) }
    }
}
