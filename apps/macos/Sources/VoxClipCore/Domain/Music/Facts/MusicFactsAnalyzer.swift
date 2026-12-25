import Foundation

/// Stage B: the facts from the 10 ms features. Pure and deterministic: the same features give the same facts, bit for bit,
/// and every step is plain arithmetic over arrays in index order (no dictionaries, no parallel sums).
package enum MusicFactsAnalyzer {
    /// `sha256`: the digest of the file the features were read from (64 lowercase hex digits), as the caller knows it.
    /// Throws `invalidFormat` for another digest form and `CancellationError` when the task is cancelled.
    package static func analyze(_ features: MusicFeatures, sha256: String, cutOff: MusicFacts.CutOff? = nil) throws -> MusicFacts {
        guard MusicFacts.isDigest(sha256) else { throw MusicFactsError.invalidFormat("the digest is not 64 lowercase hex digits") }
        if let cutOff {
            guard cutOff.promisedSeconds.isFinite, cutOff.heldSeconds.isFinite, cutOff.heldSeconds >= 0,
                  cutOff.promisedSeconds > cutOff.heldSeconds else { throw MusicFactsError.invalidFormat("cut-off lengths") }
        }
        try Task.checkCancellation()
        let context = AnalysisContext(features)
        let duration = Levels.ms(features.durationSeconds)
        let peak = features.peak > 0 ? Levels.tenth(20 * log10(Double(features.peak))) : nil
        guard let audible = context.audible else {
            return MusicFacts(method: MusicFactsMethod.identifier, sha256: sha256, durationSeconds: duration, frames: features.sampleFrames,
                              sampleRate: features.sampleRate, silent: true, soundGateDb: Levels.tenth(context.threshold), cutOff: cutOff, audibleStartSeconds: nil,
                              audibleEndSeconds: nil, averageDb: nil, loudDb: nil, peakDbfs: peak, levels: lanes(context),
                              beat: .none(.silent), moments: [], quietSpots: [], silences: [])
        }
        let fs = context.frameSeconds
        try Task.checkCancellation()
        var beatResult = try BeatAnalyzer.analyze(context)
        try Task.checkCancellation()
        let moments = try MomentFinder.find(context, beat: beatResult.facts)
        let anchors = moments.filter { $0.kind == .drop }.sorted { $0.strengthDb > $1.strengthDb }.map(\.seconds)
        try Task.checkCancellation()
        try BeatAnalyzer.addBars(&beatResult, context, anchors: anchors)
        try Task.checkCancellation()
        let quiet = try quietSpots(context)
        var audibleValues: [Double] = []
        for index in 0..<context.count where context.wholeDb[index] > -70 { audibleValues.append(context.wholeDb[index]) }
        let average = MusicFactsAnalyzer.powerMeanDb(audibleValues)
        return MusicFacts(
            method: MusicFactsMethod.identifier, sha256: sha256, durationSeconds: duration, frames: features.sampleFrames,
            sampleRate: features.sampleRate, silent: false,
            soundGateDb: Levels.tenth(context.threshold), cutOff: cutOff,
            audibleStartSeconds: Levels.ms(Double(audible.lowerBound) * fs),
            audibleEndSeconds: Levels.ms(min(features.durationSeconds, Double(audible.upperBound) * fs)),
            averageDb: average.map(Levels.tenth), loudDb: Levels.tenth(context.loudDb), peakDbfs: peak,
            levels: lanes(context), beat: beatResult.facts, moments: moments, quietSpots: quiet, silences: silences(context))
    }

    static func powerMeanDb(_ levels: [Double]) -> Double? {
        guard !levels.isEmpty else { return nil }
        var sum = 0.0
        for level in levels { sum += pow(10, level / 10) }
        return 10 * log10(sum / Double(levels.count))
    }

    /// The level lanes at the step that gives at most 72 numbers.
    static func lanes(_ context: AnalysisContext) -> LevelLanes {
        let duration = context.features.durationSeconds
        let steps: [Double] = [0.25, 0.5, 1, 2, 3, 5, 10, 15, 30, 60]
        let step = steps.first { duration / $0 <= 72 } ?? 60
        let count = max(0, Int((duration / step).rounded(.up)))
        func lane(_ power: PowerLane) -> [Double] {
            (0..<count).map { index in
                let start = frames(Double(index) * step, context.frameSeconds)
                let end = min(context.count, frames(Double(index + 1) * step, context.frameSeconds))
                return Levels.tenth(max(Levels.silenceDb, power.db(start, max(start + 1, end))))
            }
        }
        return LevelLanes(stepSeconds: step, whole: lane(context.whole), low: lane(context.low), middle: lane(context.middle),
                          high: lane(context.high))
    }

    /// Silence inside the sound: runs of at least `minimumSilenceFrames` frames at or under the gate, the longest
    /// `maximumSilences` in time order.
    static func silences(_ context: AnalysisContext) -> [MusicSilence] {
        guard let audible = context.audible else { return [] }
        let fs = context.frameSeconds
        var runs: [Range<Int>] = []
        var index = audible.lowerBound
        while index < audible.upperBound {
            guard context.wholeDb[index] <= context.threshold else { index += 1; continue }
            var end = index + 1
            while end < audible.upperBound && context.wholeDb[end] <= context.threshold { end += 1 }
            if end - index >= MusicFactsMethod.minimumSilenceFrames { runs.append(index..<end) }
            index = end
        }
        if runs.count > MusicFactsMethod.maximumSilences {
            let kept = Set(runs.indices.sorted { runs[$0].count != runs[$1].count ? runs[$0].count > runs[$1].count : $0 < $1 }
                .prefix(MusicFactsMethod.maximumSilences))
            runs = runs.indices.filter { kept.contains($0) }.map { runs[$0] }
        }
        return runs.map { MusicSilence(startSeconds: Levels.ms(Double($0.lowerBound) * fs), endSeconds: Levels.ms(Double($0.upperBound) * fs)) }
    }

    /// Quiet spots: frames whose 50 ms level is the lowest within 0.25 s either side; a flat run of them (a silent gap)
    /// counts once, at its middle. Kept when at least 8 dB under the 2 s around or under the sound threshold; at most 400
    /// (the deepest), in time order.
    static func quietSpots(_ context: AnalysisContext) throws -> [QuietSpot] {
        guard let audible = context.audible else { return [] }
        let fs = context.frameSeconds
        let radius = frames(0.25, fs), around = frames(1.0, fs)
        let short = (0..<context.count).map { context.whole.db($0 - 2, $0 + 3) }
        let first = audible.lowerBound + radius, last = audible.upperBound - radius
        guard first < last else { return [] }
        var isLowest = [Bool](repeating: false, count: context.count)
        for index in first..<last {
            if index % 10_000 == 0 { try Task.checkCancellation() }
            var lowest = true
            for other in (index - radius)...(index + radius) where short[other] < short[index] { lowest = false; break }
            isLowest[index] = lowest
        }
        var spots: [QuietSpot] = []
        var index = first
        while index < last {
            guard isLowest[index] else { index += 1; continue }
            var end = index
            while end + 1 < last && isLowest[end + 1] && short[end + 1] == short[index] { end += 1 }
            let middle = (index + end) / 2
            let level = short[middle]
            let depth = context.whole.db(middle - around, middle + around) - level
            if depth >= 8 || level <= context.threshold {
                let spot = QuietSpot(seconds: Levels.ms((Double(middle) + 0.5) * fs), levelDb: Levels.tenth(max(Levels.silenceDb, level)),
                                     depthDb: Levels.tenth(depth))
                if let previous = spots.last, spot.seconds - previous.seconds < 0.25 {
                    if spot.depthDb > previous.depthDb { spots[spots.count - 1] = spot }
                } else {
                    spots.append(spot)
                }
            }
            index = end + 1
        }
        if spots.count > 400 {
            let kept = Set(spots.indices.sorted { spots[$0].depthDb != spots[$1].depthDb ? spots[$0].depthDb > spots[$1].depthDb : $0 < $1 }.prefix(400))
            spots = spots.indices.filter { kept.contains($0) }.map { spots[$0] }
        }
        return spots
    }
}

/// Everything the steps of stage B share, computed once.
struct AnalysisContext {
    let features: MusicFeatures
    let frameSeconds: Double
    let count: Int
    let whole: PowerLane
    let low: PowerLane
    let middle: PowerLane
    let high: PowerLane
    let bandLanes: [PowerLane]
    let wholeDb: [Double]
    /// 400 ms centred level.
    let shortTermDb: [Double]
    /// The 95th percentile of the short-term level over frames above −90 dBFS.
    let loudDb: Double
    /// Sound: a 10 ms frame above this.
    let threshold: Double
    /// Frames from the first to the last above the threshold; nil when silent.
    let audible: Range<Int>?
    /// Band levels floored at loud − 60 dB, and the onset strength: the mean over the six bands of the rise in dB from
    /// the frame before (falls count 0).
    let bandDb: [[Double]]
    let flux: [Double]
    let lowFlux: [Double]
    let fluxLane: PowerLane

    init(_ features: MusicFeatures) {
        self.features = features
        frameSeconds = features.frameSeconds
        count = features.frameCount
        whole = PowerLane(features.whole)
        bandLanes = features.bands.map { PowerLane($0) }
        low = bandLanes[0]
        middle = PowerLane(sumOf: Array(features.bands[1...4]))
        high = bandLanes[5]
        wholeDb = features.whole.map { Levels.db(Double($0)) }
        let half = frames(0.2, frameSeconds)
        let whole = self.whole
        shortTermDb = (0..<features.frameCount).map { whole.db($0 - half, $0 + half) }
        let audibleShort = shortTermDb.filter { $0 > Levels.silenceDb }
        let loud = Levels.percentile(audibleShort, 0.95) ?? Levels.floorDb
        loudDb = loud
        threshold = max(-70, loud - 50)
        let threshold = self.threshold
        if !audibleShort.isEmpty, let first = wholeDb.firstIndex(where: { $0 > threshold }),
           let last = wholeDb.lastIndex(where: { $0 > threshold }) {
            audible = first..<(last + 1)
        } else {
            audible = nil
        }
        let floorDb = loud - 60
        bandDb = features.bands.map { lane in lane.map { max(floorDb, Levels.db(Double($0))) } }
        var flux = [Double](repeating: 0, count: features.frameCount)
        var lowFlux = [Double](repeating: 0, count: features.frameCount)
        if features.frameCount > 1 {
            for index in 1..<features.frameCount {
                var sum = 0.0
                for band in 0..<MusicBands.count { sum += max(0, bandDb[band][index] - bandDb[band][index - 1]) }
                flux[index] = sum / Double(MusicBands.count)
                lowFlux[index] = max(0, bandDb[0][index] - bandDb[0][index - 1])
            }
        }
        self.flux = flux
        self.lowFlux = lowFlux
        fluxLane = PowerLane(flux.map { Float($0) })
    }

    /// The time of an onset whose rise is centred on frame boundary `index` (between frames index − 1 and index), from how
    /// much of frames index − 1 and index is already at the level after: t = (index − a(index−1) + 1 − a(index)) × frame.
    func onsetTime(_ index: Int, lane: PowerLane? = nil) -> Double {
        let lane = lane ?? whole
        let before = lane.mean(index - 5, index - 1), after = max(lane.mean(index + 1, index + 4), lane.value(index))
        guard after > before else { return Double(index) * frameSeconds }
        func share(_ frame: Int) -> Double { max(0, min(1, (lane.value(frame) - before) / (after - before))) }
        return (Double(index) - share(index - 1) + 1 - share(index)) * frameSeconds
    }

    /// The time of a fall at frame boundary `index`: how much of frames index − 1 and index is still at the level before.
    func fallTime(_ index: Int) -> Double {
        let before = max(whole.mean(index - 4, index - 1), whole.value(index - 1)), after = whole.mean(index + 1, index + 5)
        guard before > after else { return Double(index) * frameSeconds }
        func share(_ frame: Int) -> Double { max(0, min(1, (whole.value(frame) - after) / (before - after))) }
        return (Double(index) - 1 + share(index - 1) + share(index)) * frameSeconds
    }
}
