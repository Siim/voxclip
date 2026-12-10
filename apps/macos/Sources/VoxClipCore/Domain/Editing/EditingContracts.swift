import Foundation

public enum VoiceLabEditCommand: Sendable {
    case accept(VoiceLabSegment, assets: [VoiceLabAsset], voice: VoiceLabVoiceReference)
    /// `voice` is nil when every segment is the user's own recorded take, which uses no clone (VoiceLabRecordedTake).
    case acceptAll(segments: [VoiceLabSegment], assets: [VoiceLabAsset], voice: VoiceLabVoiceReference?)
    case setEnabled(segmentID: String, enabled: Bool)
    case delete(segmentID: String)
    case chooseCandidate(segmentID: String, index: Int)

    public var actionName: String {
        switch self {
        case .accept: "Accept Voice Lab take"
        case .acceptAll: "Accept Voice Lab takes"
        case .setEnabled(_, true): "Turn on Voice Lab"
        case .setEnabled(_, false): "Turn off Voice Lab"
        case .delete: "Delete Voice Lab segment"
        case .chooseCandidate: "Choose Voice Lab take"
        }
    }
    public func applying(to project: Project, outputScope: VoiceLabOutputScope = .full,
                         videoAssets: [VoiceLabVideoAsset] = []) throws -> Project {
        var project = project
        if !videoAssets.isEmpty {
            project = try VoiceLabProject.upgradeToV3(project)
            var existing = project.voiceLab.videoAssets ?? []
            for asset in videoAssets {
                if let previous = existing.first(where: { $0.id == asset.id }) {
                    guard previous == asset else { throw VoiceLabProjectError.invalidAsset }
                } else { existing.append(asset) }
            }
            project.voiceLab.videoAssets = existing
        }
        switch self {
        case .accept(let segment, let assets, let voice):
            return try VoiceLabEditCommand.acceptAll(segments: [segment], assets: assets, voice: voice)
                .applying(to: project, outputScope: outputScope)
        case .acceptAll(let segments, let assets, let voice):
            guard !segments.isEmpty else { throw VoiceLabProjectError.invalidSegment }
            var result = try VoiceLabProject.upgradeToV3(project)
            if let voice {
                if let existing = result.voiceLab.voices?.first(where: { $0.id == voice.id }) {
                    guard existing == voice else { throw VoiceLabProjectError.consentUnverified }
                } else { result = try VoiceLabProject.addVoiceReference(voice, to: result) }
            }
            guard Set(assets.map(\.id)).count == assets.count else { throw VoiceLabProjectError.invalidAsset }
            let existing = result.voiceLab.assets ?? []
            for asset in assets {
                if let previous = existing.first(where: { $0.id == asset.id }), previous != asset { throw VoiceLabProjectError.invalidAsset }
            }
            result = try VoiceLabProject.acceptAll(segments, assets: assets.filter { asset in !existing.contains(where: { $0.id == asset.id }) }, into: result)
            try VoiceLabProject.validate(result, scope: outputScope, accepting: segments)
            return result
        case .setEnabled(let id, let enabled): return try VoiceLabProject.setEnabled(enabled, id: id, in: project)
        case .delete(let id): return try VoiceLabProject.delete(id: id, in: project)
        case .chooseCandidate(let id, let index): return try VoiceLabProject.selectCandidate(index, id: id, in: project)
        }
    }
}

public enum EditingLimits {
    public static let maxCorrectionScalars = 200
    public static let maxClipTitleScalars = 120
    public static let clipIDPattern = "[A-Za-z0-9][A-Za-z0-9._:-]{0,63}"
}

/// Derived source pause; editing §2.4.
public struct Pause: Codable, Sendable, Equatable {
    /// id; Derived source pause; editing §2.4.
    public var id: String
    /// afterIndex; Derived source pause; editing §2.4.
    public var afterIndex: Int
    /// start; Derived source pause; editing §2.4.
    public var start: Double
    /// end; Derived source pause; editing §2.4.
    public var end: Double

    /// Creates an explicit value without I/O or generated identifiers.
    public init(id: String, afterIndex: Int, start: Double, end: Double) {
        self.id = id
        self.afterIndex = afterIndex
        self.start = start
        self.end = end
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case afterIndex
        case start
        case end
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try values.decode(String.self, forKey: .id)
        self.afterIndex = try values.decode(Int.self, forKey: .afterIndex)
        self.start = try values.decode(Double.self, forKey: .start)
        self.end = try values.decode(Double.self, forKey: .end)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.id, forKey: .id)
        try values.encode(self.afterIndex, forKey: .afterIndex)
        try values.encode(self.start, forKey: .start)
        try values.encode(self.end, forKey: .end)
    }
    public var duration: Double { end - start }
    public var label: String { "pause " + toFixed1(duration) + "s" }
}

/// Half-open source sample interval; editing §2.7.
public struct MediaInterval: Codable, Sendable, Equatable {
    /// startSample; Half-open source sample interval; editing §2.7.
    public var startSample: Int64
    /// endSample; Half-open source sample interval; editing §2.7.
    public var endSample: Int64

    /// Creates an explicit value without I/O or generated identifiers.
    public init(startSample: Int64, endSample: Int64) {
        self.startSample = startSample
        self.endSample = endSample
    }

    private enum CodingKeys: String, CodingKey {
        case startSample
        case endSample
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.startSample = try values.decode(Int64.self, forKey: .startSample)
        self.endSample = try values.decode(Int64.self, forKey: .endSample)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.startSample, forKey: .startSample)
        try values.encode(self.endSample, forKey: .endSample)
    }
    public var count: Int64 { endSample - startSample }
}

/// Source seconds interval; editing §7.2.
public struct TimeRange: Codable, Sendable, Equatable {
    /// start; Source seconds interval; editing §7.2.
    public var start: Double
    /// end; Source seconds interval; editing §7.2.
    public var end: Double

    /// Creates an explicit value without I/O or generated identifiers.
    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }

    private enum CodingKeys: String, CodingKey {
        case start
        case end
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.start = try values.decode(Double.self, forKey: .start)
        self.end = try values.decode(Double.self, forKey: .end)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.start, forKey: .start)
        try values.encode(self.end, forKey: .end)
    }

}

/// Reducer state; editing §2.5. ProjectEdits is the serialized subset.
public struct EditState: Codable, Sendable, Equatable {
    public internal(set) var projectClock: ProjectClock? = nil
    /// transcript; Reducer state; editing §2.5. ProjectEdits is the serialized subset.
    public var transcript: Transcript
    /// pauses; Reducer state; editing §2.5. ProjectEdits is the serialized subset.
    public var pauses: [Pause]
    /// pauseThresholdSeconds; Reducer state; editing §2.5. ProjectEdits is the serialized subset.
    public var pauseThresholdSeconds: Double
    /// pauseKeepSeconds; Reducer state; editing §2.5. ProjectEdits is the serialized subset.
    public var pauseKeepSeconds: Double
    /// cutWordIds; Reducer state; editing §2.5. ProjectEdits is the serialized subset.
    public var cutWordIds: Set<String>
    /// cutPauseIds; Reducer state; editing §2.5. ProjectEdits is the serialized subset.
    public var cutPauseIds: Set<String>
    public var keptPauseIds: Set<String> = []
    /// corrections; Reducer state; editing §2.5. ProjectEdits is the serialized subset.
    public var corrections: [String: String]
    /// clips; Reducer state; editing §2.5. ProjectEdits is the serialized subset.
    public var clips: [ClipRange]
    /// activeClipId; Reducer state; editing §2.5. ProjectEdits is the serialized subset.
    public var activeClipId: String?
    /// Stored cut edges (editing §5.10): later word id to that recording's local seconds; the planner reads them.
    public var cutEdges: [String: Double]

    /// Creates an explicit value without I/O or generated identifiers.
    public init(transcript: Transcript, pauses: [Pause] = [], pauseThresholdSeconds: Double = 1, pauseKeepSeconds: Double = 0.15, cutWordIds: Set<String> = [], cutPauseIds: Set<String> = [], corrections: [String: String] = [:], clips: [ClipRange] = [], activeClipId: String? = nil, cutEdges: [String: Double] = [:]) {
        self.transcript = transcript
        self.pauses = pauses
        self.pauseThresholdSeconds = pauseThresholdSeconds
        self.pauseKeepSeconds = pauseKeepSeconds
        self.cutWordIds = cutWordIds
        self.cutPauseIds = cutPauseIds
        self.corrections = corrections
        self.clips = clips
        self.activeClipId = activeClipId
        self.cutEdges = cutEdges
    }

    private enum CodingKeys: String, CodingKey {
        case transcript
        case pauses
        case pauseThresholdSeconds
        case pauseKeepSeconds
        case cutWordIds
        case cutPauseIds
        case keptPauseIds
        case corrections
        case clips
        case activeClipId
        case cutEdges
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.transcript = try values.decode(Transcript.self, forKey: .transcript)
        self.pauses = try values.decodeIfPresent([Pause].self, forKey: .pauses) ?? []
        self.pauseThresholdSeconds = try values.decodeIfPresent(Double.self, forKey: .pauseThresholdSeconds) ?? 1
        self.pauseKeepSeconds = try values.decodeIfPresent(Double.self, forKey: .pauseKeepSeconds) ?? 0.15
        self.cutWordIds = try values.decodeIfPresent(Set<String>.self, forKey: .cutWordIds) ?? []
        self.cutPauseIds = try values.decodeIfPresent(Set<String>.self, forKey: .cutPauseIds) ?? []
        self.corrections = try values.decodeIfPresent([String: String].self, forKey: .corrections) ?? [:]
        self.clips = try values.decodeIfPresent([ClipRange].self, forKey: .clips) ?? []
        self.activeClipId = try values.decodeIfPresent(String.self, forKey: .activeClipId) ?? nil
        self.cutEdges = try values.decodeIfPresent([String: Double].self, forKey: .cutEdges) ?? [:]
        self.keptPauseIds = try values.decodeIfPresent(Set<String>.self, forKey: .keptPauseIds) ?? []
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.transcript, forKey: .transcript)
        try values.encode(self.pauses, forKey: .pauses)
        try values.encode(self.pauseThresholdSeconds, forKey: .pauseThresholdSeconds)
        try values.encode(self.pauseKeepSeconds, forKey: .pauseKeepSeconds)
        try values.encode(self.cutWordIds, forKey: .cutWordIds)
        try values.encode(self.cutPauseIds, forKey: .cutPauseIds)
        try values.encode(self.corrections, forKey: .corrections)
        try values.encode(self.clips, forKey: .clips)
        try values.encode(self.activeClipId, forKey: .activeClipId)
        if !self.cutEdges.isEmpty { try values.encode(self.cutEdges, forKey: .cutEdges) }
        if !self.keptPauseIds.isEmpty { try values.encode(self.keptPauseIds.sorted(), forKey: .keptPauseIds) }
    }

}

public enum RecordingEdit: Sendable {
    case addSpokenSource(key: String, label: String? = nil, transcript: Transcript, gainDb: Double? = nil)
    case removeSpokenSource(key: String)
    case addPart(clipId: String, part: ClipPart, afterPartId: String? = nil)
    case movePart(clipId: String, partId: String, afterPartId: String?)
    case removePart(clipId: String, partId: String)
    case trimPart(clipId: String, partId: String, startWordId: String, endWordId: String)
    case swapTake(clipId: String, partId: String, startWordId: String, endWordId: String, takeReason: String? = nil)
    case startFromRecording(key: String)
    case useLineVersion(clipId: String, beatId: String, key: String)
    case insertLine(clipId: String, key: String, startWordId: String, endWordId: String, afterWordId: String? = nil)
}

/// Explicit segment identity; editing §2.6. Never infer it from IDs.
public enum EditSegmentKind: String, Codable, Sendable, Hashable, CaseIterable {
    case word
    case pause
    case range
}

/// Planner input; editing §2.6.
public struct EditSegment: Codable, Sendable, Equatable {
    /// id; Planner input; editing §2.6.
    public var id: String
    /// kind; Planner input; editing §2.6.
    public var kind: EditSegmentKind
    /// wordKind; Planner input; editing §2.6.
    public var wordKind: WordKind
    /// text; Planner input; editing §2.6.
    public var text: String
    /// start; Planner input; editing §2.6.
    public var start: Double
    /// end; Planner input; editing §2.6.
    public var end: Double
    /// cut; Planner input; editing §2.6.
    public var cut: Bool
    /// A stored cut edge (editing §5.10) that replaces a cut word's padded start, in clock seconds.
    public var cutStart: Double?
    /// A stored cut edge that replaces a cut word's padded end, in clock seconds.
    public var cutEnd: Double?

    /// Creates an explicit value without I/O or generated identifiers.
    public init(id: String, kind: EditSegmentKind, wordKind: WordKind = .word, text: String = "", start: Double, end: Double, cut: Bool, cutStart: Double? = nil, cutEnd: Double? = nil) {
        self.id = id
        self.kind = kind
        self.wordKind = wordKind
        self.text = text
        self.start = start
        self.end = end
        self.cut = cut
        self.cutStart = cutStart
        self.cutEnd = cutEnd
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case wordKind
        case text
        case start
        case end
        case cut
        case cutStart
        case cutEnd
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try values.decode(String.self, forKey: .id)
        self.kind = try values.decode(EditSegmentKind.self, forKey: .kind)
        self.wordKind = try values.decodeIfPresent(WordKind.self, forKey: .wordKind) ?? .word
        self.text = try values.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.start = try values.decode(Double.self, forKey: .start)
        self.end = try values.decode(Double.self, forKey: .end)
        self.cut = try values.decode(Bool.self, forKey: .cut)
        self.cutStart = try values.decodeIfPresent(Double.self, forKey: .cutStart)
        self.cutEnd = try values.decodeIfPresent(Double.self, forKey: .cutEnd)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.id, forKey: .id)
        try values.encode(self.kind, forKey: .kind)
        try values.encode(self.wordKind, forKey: .wordKind)
        try values.encode(self.text, forKey: .text)
        try values.encode(self.start, forKey: .start)
        try values.encode(self.end, forKey: .end)
        try values.encode(self.cut, forKey: .cut)
        try values.encodeIfPresent(self.cutStart, forKey: .cutStart)
        try values.encodeIfPresent(self.cutEnd, forKey: .cutEnd)
    }

}

/// Join fades on the edited sample grid; architecture §5.3.
public struct Join: Codable, Sendable, Equatable {
    /// outSample; Join fades on the edited sample grid; architecture §5.3.
    public var outSample: Int64
    /// fadeOutLen; Join fades on the edited sample grid; architecture §5.3.
    public var fadeOutLen: Int64
    /// fadeInLen; Join fades on the edited sample grid; architecture §5.3.
    public var fadeInLen: Int64

    /// Creates an explicit value without I/O or generated identifiers.
    public init(outSample: Int64, fadeOutLen: Int64, fadeInLen: Int64) {
        self.outSample = outSample
        self.fadeOutLen = fadeOutLen
        self.fadeInLen = fadeInLen
    }

    private enum CodingKeys: String, CodingKey {
        case outSample
        case fadeOutLen
        case fadeInLen
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.outSample = try values.decode(Int64.self, forKey: .outSample)
        self.fadeOutLen = try values.decode(Int64.self, forKey: .fadeOutLen)
        self.fadeInLen = try values.decode(Int64.self, forKey: .fadeInLen)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.outSample, forKey: .outSample)
        try values.encode(self.fadeOutLen, forKey: .fadeOutLen)
        try values.encode(self.fadeInLen, forKey: .fadeInLen)
    }

}

/// Sample-grid plan; editing §2.7 and §7.4–7.7.
public struct EditPlan: Codable, Sendable, Equatable {
    /// sampleRate; Sample-grid plan; editing §2.7 and §7.4–7.7.
    public var sampleRate: Double {
        didSet { rebuildDerivedValues() }
    }
    /// totalSamples; Sample-grid plan; editing §2.7 and §7.4–7.7.
    public var totalSamples: Int64 {
        didSet { rebuildDerivedValues() }
    }
    /// cuts; Sample-grid plan; editing §2.7 and §7.4–7.7.
    public var cuts: [MediaInterval]
    /// kept; Sample-grid plan; editing §2.7 and §7.4–7.7.
    public var kept: [MediaInterval] {
        didSet { rebuildDerivedValues() }
    }
    /// outputSamples; Sample-grid plan; editing §2.7 and §7.4–7.7.
    public var outputSamples: Int64 {
        didSet { outputSamples = kept.reduce(0) { $0 + $1.count } }
    }
    /// joins; Sample-grid plan; editing §2.7 and §7.4–7.7.
    public var joins: [Join] {
        didSet { joins = Self.makeJoins(parts: fadeParts, outputSamples: outputSamples) }
    }
    public private(set) var fadeParts: [FadePart]
    public private(set) var partSeams: [Int64]
    let joinPartIDs: [String?]
    private(set) var recordingRegions: [MediaInterval]
    var recordingSeams: [Int64] {
        guard !recordingRegions.isEmpty else { return [] }
        return recordingSeamSamples(Array(kept.indices), regions: recordingRegions, source: { kept[$0].startSample }, output: { fadeParts[$0].outputStart })
    }
    var captionSeams: [Int64] { recordingRegions.isEmpty ? partSeams : Array(Set(partSeams + recordingSeams)).sorted() }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sampleRate == rhs.sampleRate && lhs.totalSamples == rhs.totalSamples && lhs.cuts == rhs.cuts &&
            lhs.kept == rhs.kept && lhs.partSeams == rhs.partSeams && lhs.recordingRegions == rhs.recordingRegions
    }
    private var sourceIndex: [SourceMapEntry]

    /// Creates an explicit value without I/O or generated identifiers.
    public init(sampleRate: Double, totalSamples: Int64, cuts: [MediaInterval] = [], kept: [MediaInterval] = [], partSeams: [Int64] = []) {
        self.init(sampleRate: sampleRate, totalSamples: totalSamples, cuts: cuts, kept: kept, partSeams: partSeams, recordingRegions: [])
    }

    init(sampleRate: Double, totalSamples: Int64, cuts: [MediaInterval], kept: [MediaInterval], partSeams: [Int64], recordingRegions: [MediaInterval], joinPartIDs: [String?] = []) {
        self.sampleRate = sampleRate
        self.totalSamples = totalSamples
        self.cuts = cuts
        self.kept = kept
        let parts = Self.makeFadeParts(kept: kept, totalSamples: totalSamples, sampleRate: sampleRate, regions: recordingRegions)
        self.outputSamples = kept.reduce(0) { $0 + $1.count }
        self.joins = Self.makeJoins(parts: parts, outputSamples: self.outputSamples)
        self.fadeParts = parts
        self.partSeams = partSeams
        self.joinPartIDs = joinPartIDs
        self.recordingRegions = recordingRegions
        self.sourceIndex = Self.makeSourceIndex(kept, parts: parts)
    }

    @available(*, deprecated, message: "outputSamples and joins are derived from kept")
    public init(sampleRate: Double, totalSamples: Int64, cuts: [MediaInterval] = [], kept: [MediaInterval] = [], outputSamples: Int64, joins: [Join] = []) {
        self.init(sampleRate: sampleRate, totalSamples: totalSamples, cuts: cuts, kept: kept)
        #if DEBUG
        assert(outputSamples == self.outputSamples && joins == self.joins, "outputSamples and joins are derived from kept")
        #endif
    }

    private mutating func rebuildDerivedValues() {
        fadeParts = Self.makeFadeParts(kept: kept, totalSamples: totalSamples, sampleRate: sampleRate, regions: recordingRegions)
        outputSamples = kept.reduce(0) { $0 + $1.count }
        joins = Self.makeJoins(parts: fadeParts, outputSamples: outputSamples)
        sourceIndex = Self.makeSourceIndex(kept, parts: fadeParts)
    }

    private static func makeSourceIndex(_ kept: [MediaInterval], parts: [FadePart]) -> [SourceMapEntry] {
        zip(kept, parts).map { SourceMapEntry(source: $0, outputStart: $1.outputStart, outputEnd: $1.outputStart + $1.length) }
            .sorted { $0.source.startSample < $1.source.startSample }
    }

    private enum CodingKeys: String, CodingKey {
        case sampleRate
        case totalSamples
        case cuts
        case kept
        case outputSamples
        case joins
        case partSeams
        case recordingRegions
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(sampleRate: try values.decode(Double.self, forKey: .sampleRate),
                  totalSamples: try values.decode(Int64.self, forKey: .totalSamples),
                  cuts: try values.decodeIfPresent([MediaInterval].self, forKey: .cuts) ?? [],
                  kept: try values.decodeIfPresent([MediaInterval].self, forKey: .kept) ?? [],
                  partSeams: try values.decodeIfPresent([Int64].self, forKey: .partSeams) ?? [],
                  recordingRegions: try values.decodeIfPresent([MediaInterval].self, forKey: .recordingRegions) ?? [])
        _ = try values.decode(Int64.self, forKey: .outputSamples)
        _ = try values.decodeIfPresent([Join].self, forKey: .joins)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.sampleRate, forKey: .sampleRate)
        try values.encode(self.totalSamples, forKey: .totalSamples)
        try values.encode(self.cuts, forKey: .cuts)
        try values.encode(self.kept, forKey: .kept)
        try values.encode(self.outputSamples, forKey: .outputSamples)
        try values.encode(self.joins, forKey: .joins)
        if !partSeams.isEmpty { try values.encode(partSeams, forKey: .partSeams) }
        if !recordingRegions.isEmpty { try values.encode(recordingRegions, forKey: .recordingRegions) }
    }

    public var duration: Double { sampleRate > 0 ? Double(outputSamples) / sampleRate : 0 }
    /// mac-editing supplies validation and the exact fixture-tested planner.
    public static func build(transcript: Transcript, editState: EditState, activeClip: ClipRange?, duration: Double, sampleRate: Double) throws -> EditPlan {
        var snapshot = editState
        if snapshot.projectClock == nil { snapshot.transcript = transcript }
        if let activeClip, activeClip.parts != nil {
            return try buildStoryPlan(snapshot, clip: activeClip, duration: duration, sampleRate: sampleRate)
        }
        return try buildScopedEditPlan(buildSegments(snapshot, activeClip: activeClip), state: snapshot, activeClip: activeClip,
                                       duration: duration, rate: sampleRate)
    }
    public func mapTime(_ source: Double) -> Double {
        mapTime(source, end: false)
    }
    func mapTime(_ source: Double, end: Bool) -> Double {
        let sample = clampSample(source.isFinite ? source : 0)
        let probe = end && !partSeams.isEmpty && sample > 0 ? sample - 1 : sample
        guard let entry = sourceMapEntry(sourceIndex, at: probe) else { return 0 }
        return Double(min(entry.outputEnd, entry.outputStart + sample - entry.source.startSample)) / sampleRate
    }
    public func sourceTime(_ edited: Double) -> Double {
        let rounded = EditingPrimitives.jsRound((edited.isFinite ? edited : 0) * sampleRate)
        if rounded >= Double(outputSamples) { return Double(totalSamples) / sampleRate }
        var remaining = Int64(max(0, rounded))
        for interval in kept {
            if remaining < interval.count { return Double(interval.startSample + remaining) / sampleRate }
            remaining -= interval.count
        }
        return Double(totalSamples) / sampleRate
    }
    public func editedTime(fromSource source: Double) -> Double { mapTime(source) }
    public func sourceTime(fromEdited edited: Double) -> Double { sourceTime(edited) }
    public func joinGain(at sample: Int64) -> Double {
        guard sample >= 0 else { return 1 }
        var lower = 0, upper = fadeParts.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if fadeParts[middle].outputStart <= sample { lower = middle + 1 }
            else { upper = middle }
        }
        guard lower > 0 else { return 1 }
        let part = fadeParts[lower - 1]
        if sample - part.outputStart < part.length {
            let index = sample - part.outputStart, remaining = part.length - 1 - index
            var gain = 1.0
            if index < part.fadeIn { gain = gain * Double(index) / Double(part.fadeIn) }
            if remaining < part.fadeOut { gain = gain * Double(remaining) / Double(part.fadeOut) }
            return gain
        }
        return 1
    }
}

/// Scoped summary; editing §6.4.
public struct EditSummary: Codable, Sendable, Equatable {
    /// fillerCount; Scoped summary; editing §6.4.
    public var fillerCount: Int
    /// cutWordCount; Scoped summary; editing §6.4.
    public var cutWordCount: Int
    /// pauseCount; Scoped summary; editing §6.4.
    public var pauseCount: Int
    /// cutPauseCount; Scoped summary; editing §6.4.
    public var cutPauseCount: Int
    /// canCutFillers; Scoped summary; editing §6.4.
    public var canCutFillers: Bool
    /// canTighten; Scoped summary; editing §6.4.
    public var canTighten: Bool
    /// hasEdits; Scoped summary; editing §6.4.
    public var hasEdits: Bool
    /// canExport; Scoped summary; editing §6.4.
    public var canExport: Bool

    /// Creates an explicit value without I/O or generated identifiers.
    public init(fillerCount: Int = 0, cutWordCount: Int = 0, pauseCount: Int = 0, cutPauseCount: Int = 0, canCutFillers: Bool = false, canTighten: Bool = false, hasEdits: Bool = false, canExport: Bool = false) {
        self.fillerCount = fillerCount
        self.cutWordCount = cutWordCount
        self.pauseCount = pauseCount
        self.cutPauseCount = cutPauseCount
        self.canCutFillers = canCutFillers
        self.canTighten = canTighten
        self.hasEdits = hasEdits
        self.canExport = canExport
    }

    private enum CodingKeys: String, CodingKey {
        case fillerCount
        case cutWordCount
        case pauseCount
        case cutPauseCount
        case canCutFillers
        case canTighten
        case hasEdits
        case canExport
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.fillerCount = try values.decodeIfPresent(Int.self, forKey: .fillerCount) ?? 0
        self.cutWordCount = try values.decodeIfPresent(Int.self, forKey: .cutWordCount) ?? 0
        self.pauseCount = try values.decodeIfPresent(Int.self, forKey: .pauseCount) ?? 0
        self.cutPauseCount = try values.decodeIfPresent(Int.self, forKey: .cutPauseCount) ?? 0
        self.canCutFillers = try values.decodeIfPresent(Bool.self, forKey: .canCutFillers) ?? false
        self.canTighten = try values.decodeIfPresent(Bool.self, forKey: .canTighten) ?? false
        self.hasEdits = try values.decodeIfPresent(Bool.self, forKey: .hasEdits) ?? false
        self.canExport = try values.decodeIfPresent(Bool.self, forKey: .canExport) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.fillerCount, forKey: .fillerCount)
        try values.encode(self.cutWordCount, forKey: .cutWordCount)
        try values.encode(self.pauseCount, forKey: .pauseCount)
        try values.encode(self.cutPauseCount, forKey: .cutPauseCount)
        try values.encode(self.canCutFillers, forKey: .canCutFillers)
        try values.encode(self.canTighten, forKey: .canTighten)
        try values.encode(self.hasEdits, forKey: .hasEdits)
        try values.encode(self.canExport, forKey: .canExport)
    }

}

/// Reducer commands; editing §6.3. IDs are caller-supplied so Domain never generates randomness.
public enum EditCommand: Sendable, Equatable {
    case mergeTranscribedSpots([String: [TimedWord]])
    case toggle(id: String)
    case cutSelection(ids: [String])
    case restoreSelection(ids: [String])
    case cutFillers, tightenPauses, restoreCuts
    case correct(id: String, text: String)
    case setActiveClip(clipId: String?)
    case addClip(ClipRange)
    /// Adds one prepared batch; callers supply ids, and the reducer deduplicates ranges. Editing §6.3.
    case addAIClips(resultId: String, clips: [ClipRange])
    case updateClip(id: String, startIndex: Int, endIndex: Int)
    case setClipParts(id: String, parts: [ClipPart], kind: StoryClipKind? = nil)
    case setClipPacingPauseCuts(id: String, cuts: [String: Bool]?)
    case restoreClipPacingPauseCuts(id: String, before: [String: Bool], after: [String: Bool])
    case makeClipOfPart(clipId: String, partId: String)
    case renameClip(id: String, title: String?)
    case setClipSelected(id: String, selected: Bool)
    case removeClip(id: String)
    case setPauseKeep(seconds: Double)
    case setPauseThreshold(seconds: Double)
}

/// Pure reducer entry point; editing §6.3.
public enum EditReducer {
    public static func reduce(_ state: EditState, command: EditCommand) -> EditState {
        (try? reduceEditingState(state, command: command)) ?? state
    }

    public static func reduce(_ state: EditState, command: EditCommand, aiResults: [ProjectAIResult]) -> EditState {
        (try? reduceEditingState(state, command: command, aiResults: aiResults)) ?? state
    }
}

/// Snapshot history, capped at 500 operations; architecture §4.4 and editing §6.3.
public struct EditHistory: Sendable, Equatable {
    public private(set) var state: EditState
    public private(set) var undoStates: [EditState] = []
    public private(set) var redoStates: [EditState] = []
    public init(state: EditState) { self.state = state }
    public var canUndo: Bool { !undoStates.isEmpty }
    public var canRedo: Bool { !redoStates.isEmpty }
    public mutating func apply(_ command: EditCommand) {
        record(EditReducer.reduce(state, command: command))
    }
    public mutating func apply(_ command: EditCommand, aiResults: [ProjectAIResult]) {
        record(EditReducer.reduce(state, command: command, aiResults: aiResults))
    }
    private mutating func record(_ next: EditState) {
        guard next != state else { return }
        undoStates.append(state)
        if undoStates.count > 500 { undoStates.removeFirst() }
        redoStates.removeAll()
        state = next
    }
    public mutating func undo() {
        guard let previous = undoStates.popLast() else { return }
        redoStates.append(state)
        state = previous
    }
    public mutating func redo() {
        guard let next = redoStates.popLast() else { return }
        undoStates.append(state)
        state = next
    }
}
