import Foundation

/// The analysis method. A saved result whose `method` differs from `identifier` is stale: throw it away and measure again.
/// Bump `version` whenever any number below or any step of the analysis changes what it answers.
package enum MusicFactsMethod {
    package static let name = "music-facts"
    package static let version = 4
    package static var identifier: String { "\(name)-\(version)" }

    /// Analysis frames: 10 ms (round(rate × 0.01) samples).
    package static let frameSeconds = 0.01
    /// A track needs this much sound before a beat is looked for.
    package static let minimumBeatSeconds = 6.0
    /// Beat periods looked for: 0.3–1.0 s (60–200 beats a minute).
    package static let shortestBeat = 0.3
    package static let longestBeat = 1.0
    /// The tempo prior's centre: exp(−½ log2(bpm / 105)²) weighs each candidate period.
    package static let preferredBPM = 105.0
    /// Half the period wins when its pulse is at least this strong relative to the chosen one and not above 180 BPM.
    package static let fasterLevelShare = 0.92
    package static let fastestPreferredBPM = 180.0
    /// A tempo at double or half the chosen one is named as the other reading when its pulse is at least this strong
    /// relative to the chosen one.
    package static let alternativeShare = 0.7
    /// Local tempo windows.
    package static let windowSeconds = 10.0
    package static let windowHopSeconds = 2.5
    /// A window has a beat when its pulse clarity reaches this.
    package static let windowClarityFloor = 0.15
    /// Windows whose periods differ by less than this (natural log) are the same tempo.
    package static let sameTempo = 0.04
    /// Beat tracking tightness (Ellis 2007): the cost of a beat interval off the period is tightness × ln(interval / period)².
    package static let tightness = 100.0
    /// The share of the sound that must carry a beat for the track to have one.
    package static let minimumBeatCoverage = 0.4
    /// Beat confidence: clear at or above `clearBeat`, beats given (as weak) at or above `weakBeat`, none below.
    package static let clearBeat = 0.5
    package static let weakBeat = 0.25
    /// A section's bars come from accents only when its bar phase stands this many standard errors above its next best.
    package static let barMargin = 2.0
    /// Bars from a drop: the section's accent strength for the bar length must reach this and beat the other bar length's
    /// by `meterLead`.
    package static let dropBarStrength = 0.8
    package static let meterLead = 0.3
    /// A drop sets bar 1 when it is this close to a beat.
    package static let anchorTolerance = 0.04
    /// Bars from a drop are never more sure than this.
    package static let dropBarConfidence = 0.5
    /// Beat salience (onsets on the beat ÷ between beats): no confidence at the floor, full at `salienceFull`.
    package static let salienceFloor = 1.2
    package static let salienceFull = 2.0
    /// Change detection compares the 2 s before and after each frame.
    package static let changeSeconds = 2.0
    package static let changeFloorDb = 5.0
    package static let dropDb = 6.0
    package static let breakDb = -6.0
    /// A summary for Claude is at most this long.
    package static let summaryLimit = 1_500
    /// A silence: at least this many 10 ms frames at or under the sound gate, inside the sound.
    package static let minimumSilenceFrames = 3
    package static let maximumSilences = 400
}

/// What is in a track, measured; doc for the lead in README.md. Times are seconds from the start of the file, rounded to
/// the millisecond; levels are dBFS rounded to 0.1 dB, −90 meaning silence. There is no prose in here: the text for
/// Claude is `summary`, made from these numbers each time it is asked for.
package struct MusicFacts: Codable, Sendable, Equatable {
    package var method: String
    /// SHA-256 (64 lowercase hex digits) of the file these facts were measured on, as the caller gave it and the reader
    /// checked it.
    package var sha256: String
    package var durationSeconds: Double
    /// The decoded frames at `sampleRate`: the track's length as the bed renderer reads it.
    package var frames: Int
    /// The rate the analysis read (Media decodes everything at 48 kHz).
    package var sampleRate: Double
    package var silent: Bool
    /// A 10 ms frame above this is sound: max(−70, loud − 50) dBFS.
    package var soundGateDb: Double
    /// The file holds less audio than its header promises (Media sets this); the audio there was read to its end.
    package var cutOff: CutOff?
    /// First and last sound (10 ms frames above `soundGateDb`).
    package var audibleStartSeconds: Double?
    package var audibleEndSeconds: Double?
    /// The power mean of the 10 ms frames above −70 dBFS: the app's music level (MusicMix.musicLevelDb).
    package var averageDb: Double?
    /// The 95th percentile of 400 ms levels: how loud the loud part is.
    package var loudDb: Double?
    /// Sample peak, dBFS.
    package var peakDbfs: Double?
    package var levels: LevelLanes
    package var beat: BeatFacts
    package var moments: [MusicMoment]
    /// Places to cut when there are no bars: short dips well below their surroundings, in time order.
    package var quietSpots: [QuietSpot]
    /// Silence inside the sound: runs of `MusicFactsMethod.minimumSilenceFrames` or more 10 ms frames at or under
    /// `soundGateDb`, in time order: the longest `maximumSilences`, a short list for reading.
    package var silences: [MusicSilence]
    /// Every 10 ms frame at or under `soundGateDb`, over the whole track, one bit each: what a placement checks, so no
    /// gap is ever left out of it (`sounds(atFrame:)`).
    package var silentFrames: MusicFrameBits

    package struct CutOff: Codable, Sendable, Equatable {
        package var promisedSeconds: Double
        package var heldSeconds: Double
        package init(promisedSeconds: Double, heldSeconds: Double) { self.promisedSeconds = promisedSeconds; self.heldSeconds = heldSeconds }
    }

    /// Whether a saved result can be reused: the same method, and measured on the file the caller holds.
    package func isCurrent(for sha256: String) -> Bool { method == MusicFactsMethod.identifier && self.sha256 == sha256 }

    /// The text Claude reads (at most `MusicFactsMethod.summaryLimit` characters), made from the numbers now.
    package var summary: String { MusicFactsSummary.text(self) }

    /// Sorted keys, so the same facts are the same bytes.
    package func json(pretty: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    /// 64 lowercase hexadecimal digits.
    package static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// Level over time: the power mean of each step, whole and in three bands (low below 150 Hz, middle 150 Hz–4 kHz,
/// high above 4 kHz). The step is the first of 0.25, 0.5, 1, 2, 3, 5, 10, 15, 30, 60 s that gives at most 72 numbers.
package struct LevelLanes: Codable, Sendable, Equatable {
    package var stepSeconds: Double
    package var whole: [Double]
    package var low: [Double]
    package var middle: [Double]
    package var high: [Double]
}

package struct BeatFacts: Codable, Sendable, Equatable {
    package enum State: String, Codable, Sendable { case clear, weak, none }
    /// Why there is no beat.
    package enum NoBeat: String, Codable, Sendable {
        /// No audio at all, or nothing above the sound gate.
        case silent
        /// Less than `minimumBeatSeconds` of sound.
        case tooShort
        /// No repeating pulse between 60 and 200 beats a minute.
        case noPulse
        /// A pulse in less than `minimumBeatCoverage` of the sound (`coverage`).
        case lowCoverage
        /// No stretch holds 8 beats in a row.
        case noRun
        /// Onsets are hardly stronger on the beat than between beats.
        case notOnTheBeat
        /// The pulse is too faint or uneven.
        case faint
    }
    package var state: State
    /// 0…1.
    package var confidence: Double
    package var noBeat: NoBeat?
    /// The share of the sound inside a stretch with a pulse, 0…1; nil when no pulse was looked for.
    package var coverage: Double?
    /// The tempo of the longest section.
    package var bpm: Double?
    /// Double or half `bpm`, when the track's pulse there is nearly as strong: the other reading of the same music.
    package var alternativeBPM: Double?
    package var steady: Bool?
    package var sections: [TempoSection]
    package var beats: [Double]
    /// Beats in a bar where any section has bars.
    package var beatsPerBar: Int?
    /// Every bar, in time order, each with its section; a section's bars and where they come from are on the section.
    package var bars: [MusicBar]

    init(state: State, confidence: Double, noBeat: NoBeat? = nil, coverage: Double? = nil, bpm: Double? = nil,
         alternativeBPM: Double? = nil, steady: Bool? = nil, sections: [TempoSection] = [], beats: [Double] = [],
         beatsPerBar: Int? = nil, bars: [MusicBar] = []) {
        self.state = state; self.confidence = confidence; self.noBeat = noBeat; self.coverage = coverage; self.bpm = bpm
        self.alternativeBPM = alternativeBPM; self.steady = steady; self.sections = sections; self.beats = beats
        self.beatsPerBar = beatsPerBar; self.bars = bars
    }

    static func none(_ reason: NoBeat, confidence: Double = 0, coverage: Double? = nil) -> BeatFacts {
        BeatFacts(state: .none, confidence: confidence, noBeat: reason, coverage: coverage)
    }

    /// The longest section (the one `bpm` is from).
    package var mainSection: Int? {
        sections.indices.max { sections[$0].endSeconds - sections[$0].startSeconds < sections[$1].endSeconds - sections[$1].startSeconds }
    }
}

/// Where a section's bar 1 comes from.
package enum BarSource: String, Codable, Sendable {
    /// One beat of the bar stands out in this section's accents (by `barMargin` or more).
    case accents
    /// The accents did not settle it; the strongest drop on one of this section's beats was taken as a bar line.
    case drop
}

package struct TempoSection: Codable, Sendable, Equatable {
    package var startSeconds: Double
    /// The last beat plus one beat, never past the end of the file.
    package var endSeconds: Double
    package var bpm: Double
    package var beatSeconds: Double
    /// Beat-to-beat unevenness (each beat against the midpoint of its neighbours), milliseconds.
    package var jitterMs: Double
    /// RMS distance from one straight grid, milliseconds: large when the tempo drifts.
    package var driftMs: Double
    /// Tempo over the first and the last quarter of the section.
    package var startBPM: Double
    package var endBPM: Double
    package var beatCount: Int
    /// Nil when this section has no bars of its own.
    package var barSource: BarSource?
    /// With `barSource == .drop`: the drop that set bar 1.
    package var barDropSeconds: Double?
    /// 0…1 (at most `dropBarConfidence` for bars from a drop).
    package var barConfidence: Double?
    /// The bar length in this section.
    package var barSeconds: Double?
}

package struct MusicBar: Codable, Sendable, Equatable {
    package var startSeconds: Double
    /// Up to the next bar line; for a bar that is not whole, only the part the track holds.
    package var seconds: Double
    /// False when the section or the file ends inside this bar (its beats are not all there).
    package var whole: Bool
    /// Index into `BeatFacts.sections`.
    package var section: Int
    package var wholeDb: Double
    package var lowDb: Double
    package var middleDb: Double
    package var highDb: Double
}

package struct MusicMoment: Codable, Sendable, Equatable {
    package enum Kind: String, Codable, Sendable, CaseIterable {
        case drop, buildUp, breakdown = "break", hardStop, firstLoud, ending
    }
    /// What changed, as measured: the low band (below 150 Hz) by 6 dB or more, the attacks (onset strength ×1.8, or the
    /// low band's rises ×2), the high band (above 4 kHz) by 6 dB or more when the attacks did not change.
    package enum Part: String, Codable, Sendable { case low, attacks, high }
    package enum Ending: String, Codable, Sendable {
        /// The level falls 2 s or longer to silence.
        case fadesOut
        /// It fades, but the file ends while it still sounds.
        case fadesToFileEnd
        /// Full level, then silence.
        case stopsCold
        /// Sound to the last frame of the file.
        case fileStops
        /// The last onset dies away.
        case ringsOut
    }
    package var kind: Kind
    package var seconds: Double
    /// True when `seconds` is an onset or a cut measured to the 10 ms frame and inside it; false for gradual changes (the
    /// start of a build-up or a fade), which are only about there.
    package var sharp: Bool
    package var endSeconds: Double?
    /// The change in dB at `seconds` (the 2 s after against the 2 s before, positive louder); for firstLoud the level
    /// reached; for a build-up its rise; for a hard stop the fall.
    package var strengthDb: Double
    package var parts: [Part]
    /// A drop straight after a hard stop: the stop's length.
    package var afterStopSeconds: Double?
    package var ending: Ending?
}

/// One bit per 10 ms frame, eight to a byte, the first frame in the lowest bit of the first byte. JSON keeps the count and
/// the bytes in base64: 22.5 kB for the longest track (30 minutes).
package struct MusicFrameBits: Codable, Sendable, Equatable {
    package static let maximumCount = Int(ProjectMusic.maximumDuration / MusicFactsMethod.frameSeconds) + 1
    package let count: Int
    package let bytes: [UInt8]

    package init(count: Int, isSet: (Int) -> Bool) {
        let count = max(0, count)
        var bytes = [UInt8](repeating: 0, count: (count + 7) / 8)
        for index in 0..<count where isSet(index) { bytes[index >> 3] |= 1 << UInt8(index & 7) }
        self.count = count
        self.bytes = bytes
    }

    package subscript(index: Int) -> Bool {
        index >= 0 && index < count && bytes[index >> 3] & (1 << UInt8(index & 7)) != 0
    }

    /// The runs of set frames, in order.
    package var runs: [Range<Int>] {
        var runs: [Range<Int>] = []
        var index = 0
        while index < count {
            guard self[index] else { index += 1; continue }
            var end = index + 1
            while end < count && self[end] { end += 1 }
            runs.append(index..<end)
            index = end
        }
        return runs
    }

    private enum CodingKeys: String, CodingKey { case count, bits }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let count = try container.decode(Int.self, forKey: .count)
        let text = try container.decode(String.self, forKey: .bits)
        guard count >= 0, count <= Self.maximumCount, let data = Data(base64Encoded: text), data.count == (count + 7) / 8,
              count % 8 == 0 || (data.last ?? 0) >> UInt8(count % 8) == 0 else {
            throw DecodingError.dataCorruptedError(forKey: .bits, in: container, debugDescription: "not the bits of \(count) frames")
        }
        self.count = count
        bytes = [UInt8](data)
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(count, forKey: .count)
        try container.encode(Data(bytes).base64EncodedString(), forKey: .bits)
    }
}

package struct MusicSilence: Codable, Sendable, Equatable {
    package var startSeconds: Double
    /// The first sound after it (the run is half-open).
    package var endSeconds: Double
}

package struct QuietSpot: Codable, Sendable, Equatable {
    package var seconds: Double
    /// The 50 ms level there.
    package var levelDb: Double
    /// How far below the 2 s around it.
    package var depthDb: Double
}

extension MusicFacts {
    /// Facts read back from a cache are numbers someone could have edited: the placer uses only facts that make sense
    /// for the file they say they measured. Anything odd means: measure again.
    package var problem: String? {
        let facts = self
        let again = " Measure the track again."
        guard facts.sampleRate == MusicBedLayout.rate else { return "The facts were measured at \(facts.sampleRate) Hz, not as the renderer decodes (48 kHz)." + again }
        guard facts.frames > 0, Double(facts.frames) <= ProjectMusic.maximumDuration * MusicBedLayout.rate,
              facts.durationSeconds.isFinite, abs(facts.durationSeconds - Double(facts.frames) / MusicBedLayout.rate) <= 0.001 else {
            return "The facts' length does not fit their frames." + again
        }
        let end = facts.durationSeconds
        func inside(_ value: Double?) -> Bool { value.map { $0.isFinite && $0 >= 0 && $0 <= end + 0.01 } ?? true }
        func level(_ value: Double) -> Bool { value.isFinite && value >= -400 && value <= 40 }
        guard inside(facts.audibleStartSeconds), inside(facts.audibleEndSeconds),
              (facts.audibleStartSeconds ?? 0) <= (facts.audibleEndSeconds ?? end) else { return "The facts' sound range does not fit the track." + again }
        guard facts.beat.bars.count <= 5_000, facts.beat.sections.count <= 1_000, facts.quietSpots.count <= 400,
              facts.silences.count <= MusicFactsMethod.maximumSilences, facts.moments.count <= 1_000, facts.beat.beats.count <= 20_000 else {
            return "The facts hold too many bars, sections, quiet spots, silences or moments." + again
        }
        var previousStart = 0.0
        for section in facts.beat.sections {
            let times = inside(section.startSeconds) && inside(section.endSeconds) && section.startSeconds >= previousStart
                && section.endSeconds > section.startSeconds
            let tempo = section.bpm.isFinite && section.bpm > 0 && section.beatSeconds.isFinite && section.beatSeconds > 0 && section.beatCount >= 0
            let barSeconds: Bool = section.barSeconds.map { $0.isFinite && $0 > 0 } ?? true
            let confidence: Bool = section.barConfidence.map { $0.isFinite && $0 >= 0 && $0 <= 1 } ?? true
            guard times, tempo, barSeconds, confidence, inside(section.barDropSeconds) else {
                return "A tempo section in the facts does not fit the track." + again
            }
            previousStart = section.startSeconds
        }
        for (bar, next) in zip(facts.beat.bars, facts.beat.bars.dropFirst()) where !(next.startSeconds > bar.startSeconds) {
            return "The facts' bars are not in time order." + again
        }
        for bar in facts.beat.bars {
            guard inside(bar.startSeconds), bar.seconds.isFinite, bar.seconds > 0, bar.seconds <= 10,
                  facts.beat.sections.indices.contains(bar.section) else {
                return "A bar in the facts does not fit the track or its section." + again
            }
            let section = facts.beat.sections[bar.section]
            let inSection = bar.startSeconds >= section.startSeconds - 0.01 && bar.startSeconds < section.endSeconds + 0.01
            let levels = level(bar.wholeDb) && level(bar.lowDb) && level(bar.middleDb) && level(bar.highDb)
            guard inSection, levels else { return "A bar in the facts does not fit the track or its section." + again }
        }
        for beat in facts.beat.beats where !inside(beat) { return "A beat in the facts does not fit the track." + again }
        for spot in facts.quietSpots where !(inside(spot.seconds) && level(spot.levelDb) && spot.depthDb.isFinite) {
            return "A quiet spot in the facts does not fit the track." + again
        }
        guard let hop = MusicFeatures.hop(rate: facts.sampleRate), facts.silentFrames.count == (facts.frames + hop - 1) / hop else {
            return "The facts' silent frames do not fit the track." + again
        }
        let measured = facts.silent ? [] : MusicFactsAnalyzer.silences(facts.silentFrames, frameSeconds: Double(hop) / facts.sampleRate)
        guard facts.silences == measured else { return "The facts' silences are not the silent frames' (a list cut short or edited)." + again }
        for moment in facts.moments where !(inside(moment.seconds) && moment.strengthDb.isFinite && inside(moment.endSeconds)) {
            return "A moment in the facts does not fit the track." + again
        }
        return nil
    }

    /// Whether decoded track frame `frame` (at `sampleRate`) is in a 10 ms frame above the sound gate. That is as fine
    /// as the facts know sound: where a gap starts or ends inside a frame, a sounding frame holds some of its silence.
    package func sounds(atFrame frame: Int) -> Bool {
        guard frame >= 0, let hop = MusicFeatures.hop(rate: sampleRate) else { return false }
        let index = frame / hop
        return index < silentFrames.count && !silentFrames[index]
    }
}
