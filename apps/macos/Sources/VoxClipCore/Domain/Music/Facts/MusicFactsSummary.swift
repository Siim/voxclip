import Foundation

/// The text Claude reads, made from the numbers when asked for (never stored): at most `summaryLimit` characters, and
/// only what was measured. A fixed frame: the track line, the tempo line, the bar line and the main moment always come
/// first, each bounded; then, while they fit, the level line, the other moments (strongest first, shown in time order) and
/// the level lanes. Sharp events are in milliseconds; gradual ones (a build-up's start, a fade's start) are "about" a
/// tenth of a second.
enum MusicFactsSummary {
    static func text(_ facts: MusicFacts) -> String {
        let limit = MusicFactsMethod.summaryLimit
        var lines: [String] = [head(facts)]
        if facts.silent { return clip(lines.joined(separator: "\n"), limit) }
        lines.append(tempo(facts.beat))
        if facts.beat.state != .none { lines.append(bars(facts.beat)) }
        func length(_ lines: [String]) -> Int { lines.joined(separator: "\n").count }
        let ranked = facts.moments.indices.sorted { left, right in
            let a = rank(facts.moments[left]), b = rank(facts.moments[right])
            return a != b ? a > b : left < right
        }
        var chosen: [Int] = []
        if let main = ranked.first { chosen = [main] }
        var optional: [String] = []
        if let average = facts.averageDb, let loud = facts.loudDb, let peak = facts.peakDbfs {
            optional.append("Level: average \(Levels.oneDecimal(average)) dBFS, loud parts \(Levels.oneDecimal(loud)), sample peak \(Levels.oneDecimal(peak)).")
        }
        for line in optional where length(lines + momentLines(facts, chosen) + [line]) <= limit { lines.append(line) }
        for index in ranked.dropFirst() {
            let trial = chosen + [index]
            if length(lines + momentLines(facts, trial)) <= limit { chosen = trial }
        }
        lines += momentLines(facts, chosen)
        let step = facts.levels.stepSeconds
        for line in [lane("Level", facts.levels.whole, step), lane("Low band (below 150 Hz)", facts.levels.low, step),
                     lane("High band (above 4 kHz)", facts.levels.high, step)] where length(lines + [line]) <= limit {
            lines.append(line)
        }
        return clip(lines.joined(separator: "\n"), limit)
    }

    /// The hard limit, kept even if a bounded line ever grows.
    static func clip(_ text: String, _ limit: Int) -> String { text.count <= limit ? text : String(text.prefix(limit - 1)) + "…" }

    static func head(_ facts: MusicFacts) -> String {
        var line = "Track \(Levels.clock(facts.durationSeconds)) (\(facts.method))"
        if facts.silent {
            line += ": silent, nothing above the sound gate of \(Levels.oneDecimal(facts.soundGateDb)) dBFS."
        } else if let start = facts.audibleStartSeconds, let end = facts.audibleEndSeconds {
            line += ", sound from \(Levels.threeDecimals(start)) s to \(Levels.threeDecimals(end)) s."
        } else {
            line += "."
        }
        if let cut = facts.cutOff {
            line += " The file is cut off: its header promises \(Levels.oneDecimal(cut.promisedSeconds)) s, it holds \(Levels.oneDecimal(cut.heldSeconds)) s; these facts are about what it holds."
        }
        return line
    }

    static func tempo(_ beat: BeatFacts) -> String {
        guard beat.state != .none else {
            let why: String
            switch beat.noBeat ?? .faint {
            case .silent: why = "the track is silent"
            case .tooShort: why = "less than \(Int(MusicFactsMethod.minimumBeatSeconds)) s of sound"
            case .noPulse: why = "no repeating pulse between 60 and 200 beats a minute"
            case .lowCoverage: why = "a steady pulse in only \(Levels.whole((beat.coverage ?? 0) * 100)) % of the sound"
            case .noRun: why = "no stretch holds 8 beats in a row"
            case .notOnTheBeat: why = "onsets are hardly stronger on the beat than between beats"
            case .faint: why = "the pulse is too faint or uneven"
            }
            return "No beat: \(why) (confidence \(String(format: "%.2f", beat.confidence))). No bars."
        }
        var line = "Tempo \(Levels.oneDecimal(beat.bpm ?? 0)) BPM, beat \(beat.state == .clear ? "clear" : "weak") (confidence \(String(format: "%.2f", beat.confidence)))"
        if let other = beat.alternativeBPM { line += "; \(Levels.oneDecimal(other)) BPM also fits the pulse" }
        if beat.sections.count > 1 {
            let tempos = beat.sections.map(\.bpm)
            line += "; \(beat.sections.count) tempo sections, \(Levels.oneDecimal(tempos.min() ?? 0))–\(Levels.oneDecimal(tempos.max() ?? 0)) BPM"
            let list = ": " + beat.sections.map { "\(Levels.oneDecimal($0.bpm)) from \(Levels.threeDecimals($0.startSeconds)) s" }.joined(separator: ", ")
            if line.count + list.count <= 400 { line += list }
            line += "; the tempo above is the longest section's"
        } else if beat.steady == true {
            line += ", steady"
        } else if let section = beat.sections.first, abs(section.startBPM - section.endBPM) > 0.01 * section.bpm {
            line += ", drifting from \(Levels.oneDecimal(section.startBPM)) to \(Levels.oneDecimal(section.endBPM))"
        }
        return line + "."
    }

    static func bars(_ beat: BeatFacts) -> String {
        let withBars = beat.sections.indices.filter { beat.sections[$0].barSource != nil }
        guard let perBar = beat.beatsPerBar, !withBars.isEmpty else { return "Bars unclear, none given." }
        let main = beat.mainSection.flatMap { withBars.contains($0) ? $0 : nil } ?? withBars[0]
        let section = beat.sections[main]
        let own = beat.bars.filter { $0.section == main }
        var line = "Bars: \(perBar) beats, \(Levels.threeDecimals(section.barSeconds ?? 0)) s each"
        switch section.barSource {
        case .drop:
            line += ", bar 1 set by the drop at \(Levels.threeDecimals(section.barDropSeconds ?? 0)) s because the accents alone did not settle it (confidence \(String(format: "%.2f", section.barConfidence ?? 0)))"
        default:
            line += ", from the accents (confidence \(String(format: "%.2f", section.barConfidence ?? 0)))"
        }
        if let first = own.first { line += "; bar lines from \(Levels.threeDecimals(first.startSeconds)) s, \(own.count) bars" }
        if let last = own.last, !last.whole { line += ", the last one not whole (\(Levels.threeDecimals(last.seconds)) s)" }
        if beat.sections.count > 1 {
            line += main == beat.mainSection ? "" : " (not in the longest section)"
            line += "; bars in \(withBars.count) of \(beat.sections.count) sections"
        }
        return line + "."
    }

    static func rank(_ moment: MusicMoment) -> Double {
        switch moment.kind {
        case .drop: 100 + abs(moment.strengthDb)
        case .ending: 90
        case .buildUp, .hardStop: 50 + abs(moment.strengthDb)
        case .breakdown: 40 + abs(moment.strengthDb)
        case .firstLoud: 30
        }
    }

    static func momentLines(_ facts: MusicFacts, _ chosen: [Int]) -> [String] {
        guard !chosen.isEmpty else { return [] }
        return ["Moments:"] + chosen.sorted().map { line(facts.moments[$0]) }
    }

    /// "10.029 s" for a sharp event, "about 7.4 s" for a gradual one.
    static func time(_ seconds: Double, sharp: Bool) -> String {
        sharp ? "\(Levels.threeDecimals(seconds)) s" : "about \(Levels.oneDecimal(seconds)) s"
    }

    static func parts(_ parts: [MusicMoment.Part], rising: Bool) -> String? {
        guard !parts.isEmpty else { return nil }
        let names = parts.map { part -> String in
            switch part {
            case .low: "low sounds"
            case .attacks: rising ? "stronger attacks" : "the attacks"
            case .high: "high sounds"
            }
        }
        let list = names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names.last!
        return list + (rising ? " come in" : " fall away")
    }

    static func line(_ moment: MusicMoment) -> String {
        let at = time(moment.seconds, sharp: moment.sharp)
        let strength = Levels.oneDecimal(abs(moment.strengthDb))
        switch moment.kind {
        case .drop:
            var text = "\(at): drop, \(strength) dB louder"
            if let what = parts(moment.parts, rising: true) { text += ": \(what)" }
            if let pause = moment.afterStopSeconds { text += ", after a \(String(format: "%.2f", pause)) s stop" }
            return text
        case .breakdown:
            var text = "\(at): break, \(strength) dB quieter"
            if let end = moment.endSeconds { text += " for \(Levels.oneDecimal(end - moment.seconds)) s" }
            if let what = parts(moment.parts, rising: false) { text += ": \(what)" }
            return text
        case .hardStop:
            return "\(at): hard stop, silent for \(String(format: "%.2f", (moment.endSeconds ?? moment.seconds) - moment.seconds)) s"
        case .buildUp:
            let what = moment.parts.contains(.high) ? "the high band rises" : "the level rises"
            let into = moment.endSeconds.map { " into the drop at \(Levels.threeDecimals($0)) s" } ?? ""
            let length = moment.endSeconds.map { " for \(Levels.oneDecimal($0 - moment.seconds)) s" } ?? ""
            return "\(at): build-up\(length), \(what) \(strength) dB\(into)"
        case .firstLoud:
            return "\(at): first loud point, \(Levels.oneDecimal(moment.strengthDb)) dBFS"
        case .ending:
            let end = moment.endSeconds ?? moment.seconds
            switch moment.ending ?? .ringsOut {
            case .fadesOut: return "\(at): ending, fades out over \(Levels.oneDecimal(end - moment.seconds)) s, silent from \(Levels.threeDecimals(end)) s"
            case .fadesToFileEnd: return "\(at): ending, fades \(strength) dB over \(Levels.oneDecimal(end - moment.seconds)) s, still sounding when the file ends at \(Levels.threeDecimals(end)) s"
            case .fileStops: return "\(at): ending, the file stops while the music still sounds"
            case .stopsCold: return "\(at): ending, stops cold"
            case .ringsOut: return "\(at): ending, a last onset rings out for \(Levels.oneDecimal(end - moment.seconds)) s"
            }
        }
    }

    static func lane(_ name: String, _ values: [Double], _ step: Double) -> String {
        let stepText = step < 1 ? String(format: "%.2g", step) : Levels.whole(step)
        return "\(name) every \(stepText) s from 0:00, dBFS: " + values.map { Levels.whole($0) }.joined(separator: " ")
    }
}
