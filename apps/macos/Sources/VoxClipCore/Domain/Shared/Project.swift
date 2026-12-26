import Foundation

/// doc/architecture.md §3; shared/schemas/project.schema.json
public enum ProjectPlatform: String, Codable, Sendable, Hashable, CaseIterable {
    case macos
    case windows
}

/// Clip range provenance; editing §2.5.
public enum ClipOrigin: String, Codable, Sendable, Hashable, CaseIterable {
    case manual
    case ai
}

/// Persisted output aspect; architecture §4.1 and project schema `$defs.export`.
public enum AspectRatio: String, Codable, Sendable, Hashable, CaseIterable {
    case source
    case landscape = "16:9"
    case portrait = "9:16"
    case square = "1:1"
}

/// Output codec capability; architecture §4.1. M1 exports only H.264.
public enum VideoCodec: String, Codable, Sendable, Hashable, CaseIterable {
    case h264
    case hevc
}

/// Export bitrate multiplier; architecture §4.1.
public enum ExportQuality: String, Codable, Sendable, Hashable, CaseIterable {
    case standard
    case high
}

/// Runtime frame rate selection; architecture §4.1. Never stored in ProjectExport.
public enum ExportFrameRate: Codable, Sendable, Equatable {
    case source
    case fixed(Double)
    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let text = try? value.decode(String.self), text == "source" { self = .source }
        else { self = .fixed(try value.decode(Double.self)) }
    }
    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self { case .source: try value.encode("source"); case .fixed(let fps): try value.encode(fps) }
    }
}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct ProjectWriter: Codable, Sendable, Equatable {
    /// app; doc/architecture.md §3; shared/schemas/project.schema.json
    public var app: String
    /// version; doc/architecture.md §3; shared/schemas/project.schema.json
    public var version: String
    /// platform; doc/architecture.md §3; shared/schemas/project.schema.json
    public var platform: ProjectPlatform

    /// Creates an explicit value without I/O or generated identifiers.
    public init(app: String = "VoxClip", version: String, platform: ProjectPlatform = .macos) {
        self.app = app
        self.version = version
        self.platform = platform
    }

    private enum CodingKeys: String, CodingKey {
        case app
        case version
        case platform
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.app = try values.decode(String.self, forKey: .app)
        self.version = try values.decode(String.self, forKey: .version)
        self.platform = try values.decode(ProjectPlatform.self, forKey: .platform)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.app, forKey: .app)
        try values.encode(self.version, forKey: .version)
        try values.encode(self.platform, forKey: .platform)
    }

}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct MediaVideo: Codable, Sendable, Equatable {
    /// width; doc/architecture.md §3; shared/schemas/project.schema.json
    public var width: Int
    /// height; doc/architecture.md §3; shared/schemas/project.schema.json
    public var height: Int
    /// frameRate; doc/architecture.md §3; shared/schemas/project.schema.json
    public var frameRate: Double
    /// rotationDegrees; doc/architecture.md §3; shared/schemas/project.schema.json
    public var rotationDegrees: Int

    /// Creates an explicit value without I/O or generated identifiers.
    public init(width: Int, height: Int, frameRate: Double, rotationDegrees: Int = 0) {
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.rotationDegrees = rotationDegrees
    }

    private enum CodingKeys: String, CodingKey {
        case width
        case height
        case frameRate
        case rotationDegrees
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.width = try values.decode(Int.self, forKey: .width)
        self.height = try values.decode(Int.self, forKey: .height)
        self.frameRate = try values.decode(Double.self, forKey: .frameRate)
        self.rotationDegrees = try values.decode(Int.self, forKey: .rotationDegrees)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.width, forKey: .width)
        try values.encode(self.height, forKey: .height)
        try values.encode(self.frameRate, forKey: .frameRate)
        try values.encode(self.rotationDegrees, forKey: .rotationDegrees)
    }

}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct MediaAudio: Codable, Sendable, Equatable {
    /// sampleRate; doc/architecture.md §3; shared/schemas/project.schema.json
    public var sampleRate: Int
    /// channels; doc/architecture.md §3; shared/schemas/project.schema.json
    public var channels: Int

    /// Creates an explicit value without I/O or generated identifiers.
    public init(sampleRate: Int, channels: Int) {
        self.sampleRate = sampleRate
        self.channels = channels
    }

    private enum CodingKeys: String, CodingKey {
        case sampleRate
        case channels
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.sampleRate = try values.decode(Int.self, forKey: .sampleRate)
        self.channels = try values.decode(Int.self, forKey: .channels)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.sampleRate, forKey: .sampleRate)
        try values.encode(self.channels, forKey: .channels)
    }

}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct MediaReference: Codable, Sendable, Equatable {
    /// absolutePath; doc/architecture.md §3; shared/schemas/project.schema.json
    public var absolutePath: String
    /// relativePath; doc/architecture.md §3; shared/schemas/project.schema.json
    public var relativePath: String?
    /// sizeBytes; doc/architecture.md §3; shared/schemas/project.schema.json
    public var sizeBytes: Int64
    /// durationSeconds; doc/architecture.md §3; shared/schemas/project.schema.json
    public var durationSeconds: Double
    /// contentKey; doc/architecture.md §3; shared/schemas/project.schema.json
    public var contentKey: String
    public var recordingHash: String?
    public var footageKey: String { recordingHash ?? contentKey }
    /// video; doc/architecture.md §3; shared/schemas/project.schema.json
    public var video: MediaVideo?
    /// audio; doc/architecture.md §3; shared/schemas/project.schema.json
    public var audio: MediaAudio?

    /// Creates an explicit value without I/O or generated identifiers.
    public init(absolutePath: String, relativePath: String? = nil, sizeBytes: Int64, durationSeconds: Double, contentKey: String, video: MediaVideo? = nil, audio: MediaAudio? = nil) {
        self.absolutePath = absolutePath
        self.relativePath = relativePath
        self.sizeBytes = sizeBytes
        self.durationSeconds = durationSeconds
        self.contentKey = contentKey
        self.video = video
        self.audio = audio
    }

    private enum CodingKeys: String, CodingKey {
        case absolutePath
        case relativePath
        case sizeBytes
        case durationSeconds
        case contentKey
        case recordingHash
        case video
        case audio
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.absolutePath = try values.decode(String.self, forKey: .absolutePath)
        self.relativePath = try values.decode(Optional<String>.self, forKey: .relativePath)
        self.sizeBytes = try values.decode(Int64.self, forKey: .sizeBytes)
        self.durationSeconds = try values.decode(Double.self, forKey: .durationSeconds)
        self.contentKey = try values.decode(String.self, forKey: .contentKey)
        self.recordingHash = try values.decodeIfPresent(String.self, forKey: .recordingHash)
        self.video = try values.decode(Optional<MediaVideo>.self, forKey: .video)
        self.audio = try values.decode(Optional<MediaAudio>.self, forKey: .audio)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.absolutePath, forKey: .absolutePath)
        try values.encode(self.relativePath, forKey: .relativePath)
        try values.encode(self.sizeBytes, forKey: .sizeBytes)
        try values.encode(self.durationSeconds, forKey: .durationSeconds)
        try values.encode(self.contentKey, forKey: .contentKey)
        try values.encodeIfPresent(self.recordingHash, forKey: .recordingHash)
        try values.encode(self.video, forKey: .video)
        try values.encode(self.audio, forKey: .audio)
    }

}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct ProjectMedia: Codable, Sendable, Equatable {
    /// source; doc/architecture.md §3; shared/schemas/project.schema.json
    public var source: MediaReference
    public var additionalSources: [MediaReference]
    public var footage: [ClipFootage]
    public var spokenSources: [SpokenSource]?

    var clockDurationSeconds: Double {
        guard let last = spokenSources?.last, let companion = additionalSources.first(where: { $0.contentKey == last.sourceKey }) else {
            return source.durationSeconds
        }
        return Double(last.offsetSeconds) + companion.durationSeconds
    }

    /// Creates an explicit value without I/O or generated identifiers.
    public init(source: MediaReference, additionalSources: [MediaReference] = [], footage: [ClipFootage] = [], spokenSources: [SpokenSource]? = nil) {
        self.source = source
        var seen = Set([source.footageKey])
        self.additionalSources = additionalSources.filter { seen.insert($0.footageKey).inserted }
        self.footage = footage
        self.spokenSources = spokenSources
    }

    private enum CodingKeys: String, CodingKey {
        case source, additionalSources, footage, spokenSources
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(source: try values.decode(MediaReference.self, forKey: .source),
                  additionalSources: try values.decodeIfPresent([MediaReference].self, forKey: .additionalSources) ?? [],
                  footage: try values.decodeIfPresent([ClipFootage].self, forKey: .footage) ?? [],
                  spokenSources: try values.decodeIfPresent([SpokenSource].self, forKey: .spokenSources))
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.source, forKey: .source)
        if !additionalSources.isEmpty { try values.encode(additionalSources, forKey: .additionalSources) }
        if !footage.isEmpty { try values.encode(footage, forKey: .footage) }
        try values.encodeIfPresent(spokenSources, forKey: .spokenSources)
    }

}

public struct SpokenSource: Codable, Sendable, Equatable {
    public var sourceKey: String
    public var label: String?
    public var offsetSeconds: Int
    public var wordIdPrefix: String
    public var gainDb: Double?
    public var transcript: Transcript

    public init(sourceKey: String, label: String? = nil, offsetSeconds: Int, wordIdPrefix: String,
                gainDb: Double? = nil, transcript: Transcript) {
        self.sourceKey = sourceKey
        self.label = label
        self.offsetSeconds = offsetSeconds
        self.wordIdPrefix = wordIdPrefix
        self.gainDb = gainDb
        self.transcript = transcript
    }
}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public enum StoryClipKind: String, Codable, Sendable { case story, showreel }

public enum JoinTransition: String, Codable, Sendable, CaseIterable {
    case cut, dissolve, dipBlack, dipWhite, push, whip
}

public struct ClipPart: Codable, Sendable, Equatable {
    public var id: String
    public var startWordId: String
    public var endWordId: String
    public var reframe: ReframeSettings?
    public var takeReason: String?
    public var transition: JoinTransition?
    public var transitionSeconds: Double?
    public var audioOffsetSeconds: Double?

    public init(id: String, startWordId: String, endWordId: String, reframe: ReframeSettings? = nil, takeReason: String? = nil,
                transition: JoinTransition? = nil, transitionSeconds: Double? = nil, audioOffsetSeconds: Double? = nil) {
        self.id = id
        self.startWordId = startWordId
        self.endWordId = endWordId
        self.reframe = reframe
        self.takeReason = takeReason
        self.transition = transition == .cut ? nil : transition
        self.transitionSeconds = transition == .cut ? nil : transitionSeconds
        self.audioOffsetSeconds = audioOffsetSeconds
    }
}

public struct ClipWordRange: Codable, Sendable, Equatable {
    public var startWordId: String
    public var endWordId: String
    public var takeReason: String?

    public init(startWordId: String, endWordId: String, takeReason: String? = nil) {
        self.startWordId = startWordId
        self.endWordId = endWordId
        self.takeReason = takeReason
    }
}

public struct ClipRange: Codable, Sendable, Equatable {
    public var pacingPauseCuts: [String: Bool]?
    var manualPacingRecutIds: Set<String> = []
    var storyPartPacingPauseCuts: [String: Bool]? = nil
    /// id; doc/architecture.md §3; shared/schemas/project.schema.json
    public var id: String
    /// startWordId; doc/architecture.md §3; shared/schemas/project.schema.json
    public var startWordId: String
    /// endWordId; doc/architecture.md §3; shared/schemas/project.schema.json
    public var endWordId: String
    /// title; doc/architecture.md §3; shared/schemas/project.schema.json
    public var title: String?
    /// origin; doc/architecture.md §3; shared/schemas/project.schema.json
    public var origin: ClipOrigin
    /// aiResultId; doc/architecture.md §3; shared/schemas/project.schema.json
    public var aiResultId: String?
    /// aiClipIndex; doc/architecture.md §3; shared/schemas/project.schema.json
    public var aiClipIndex: Int?
    /// Export-list checkbox; editing §2.4 and project schema. New clips start selected.
    public var selected: Bool
    /// Schema v4 only, omitted when nil: the clip opens this many seconds before its first word, in the silence before it
    /// (0 < s ≤ 0.6), never across the item before it ("Opens on a clear look at you", ADR-R48). `clipTimes` honours it.
    public var leadInSeconds: Double?
    public var parts: [ClipPart]?
    public var kind: StoryClipKind?
    public var displacedVersions: [ClipWordRange]?
    public var listenThrough: ClipListenThroughVerdict?

    public var playParts: [ClipPart] {
        if let parts, !parts.isEmpty { return parts }
        return [ClipPart(id: id, startWordId: startWordId, endWordId: endWordId)]
    }

    /// Creates an explicit value without I/O or generated identifiers.
    public init(id: String, startWordId: String, endWordId: String, title: String? = nil, origin: ClipOrigin = .manual, aiResultId: String? = nil, aiClipIndex: Int? = nil, selected: Bool = true, leadInSeconds: Double? = nil, parts: [ClipPart]? = nil, kind: StoryClipKind? = nil) {
        self.leadInSeconds = leadInSeconds
        self.parts = parts
        self.kind = kind
        self.id = id
        self.startWordId = startWordId
        self.endWordId = endWordId
        self.title = title
        self.origin = origin
        self.aiResultId = aiResultId
        self.aiClipIndex = aiClipIndex
        self.selected = selected
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case startWordId
        case endWordId
        case title
        case origin
        case aiResultId
        case aiClipIndex
        case selected
        case leadInSeconds
        case parts
        case kind
        case listenThrough
        case displacedVersions
        case pacingPauseCuts
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.leadInSeconds = try values.decodeIfPresent(Double.self, forKey: .leadInSeconds)
        self.parts = try values.decodeIfPresent([ClipPart].self, forKey: .parts)
        self.kind = try values.decodeIfPresent(StoryClipKind.self, forKey: .kind)
        self.listenThrough = try values.decodeIfPresent(ClipListenThroughVerdict.self, forKey: .listenThrough)
        self.displacedVersions = try values.decodeIfPresent([ClipWordRange].self, forKey: .displacedVersions)
        self.pacingPauseCuts = try values.decodeIfPresent([String: Bool].self, forKey: .pacingPauseCuts)
        self.id = try values.decode(String.self, forKey: .id)
        self.startWordId = try values.decode(String.self, forKey: .startWordId)
        self.endWordId = try values.decode(String.self, forKey: .endWordId)
        self.title = try values.decode(Optional<String>.self, forKey: .title)
        self.origin = try values.decode(ClipOrigin.self, forKey: .origin)
        self.aiResultId = try values.decode(Optional<String>.self, forKey: .aiResultId)
        self.aiClipIndex = try values.decode(Optional<Int>.self, forKey: .aiClipIndex)
        self.selected = try values.decode(Bool.self, forKey: .selected)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.id, forKey: .id)
        try values.encode(self.startWordId, forKey: .startWordId)
        try values.encode(self.endWordId, forKey: .endWordId)
        try values.encode(self.title, forKey: .title)
        try values.encode(self.origin, forKey: .origin)
        try values.encode(self.aiResultId, forKey: .aiResultId)
        try values.encode(self.aiClipIndex, forKey: .aiClipIndex)
        try values.encode(self.selected, forKey: .selected)
        try values.encodeIfPresent(self.leadInSeconds, forKey: .leadInSeconds)
        try values.encodeIfPresent(self.parts, forKey: .parts)
        try values.encodeIfPresent(self.kind, forKey: .kind)
        try values.encodeIfPresent(self.listenThrough, forKey: .listenThrough)
        try values.encodeIfPresent(self.displacedVersions, forKey: .displacedVersions)
        try values.encodeIfPresent(self.pacingPauseCuts, forKey: .pacingPauseCuts)
    }

}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct ProjectEdits: Codable, Sendable, Equatable {
    /// pauseThresholdSeconds; doc/architecture.md §3; shared/schemas/project.schema.json
    public var pauseThresholdSeconds: Double
    /// pauseKeepSeconds; doc/architecture.md §3; shared/schemas/project.schema.json
    public var pauseKeepSeconds: Double
    /// cutWordIds; doc/architecture.md §3; shared/schemas/project.schema.json
    public var cutWordIds: [String]
    /// cutPauseIds; doc/architecture.md §3; shared/schemas/project.schema.json
    public var cutPauseIds: [String]
    public var keptPauseIds: [String] = []
    /// corrections; doc/architecture.md §3; shared/schemas/project.schema.json
    public var corrections: [String: String]
    /// clips; doc/architecture.md §3; shared/schemas/project.schema.json
    public var clips: [ClipRange]
    /// activeClipId; doc/architecture.md §3; shared/schemas/project.schema.json
    public var activeClipId: String?
    /// Cut edges seated in the quiet (editing §5.10): the later word's clock id at a kept/cut boundary to that recording's
    /// local seconds, sample-rounded. Schema v8 only; omitted when empty.
    public var cutEdges: [String: Double]

    /// Creates an explicit value without I/O or generated identifiers.
    public init(pauseThresholdSeconds: Double = 1.0, pauseKeepSeconds: Double = 0.15, cutWordIds: [String] = [], cutPauseIds: [String] = [], corrections: [String: String] = [:], clips: [ClipRange] = [], activeClipId: String? = nil, cutEdges: [String: Double] = [:]) {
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
        self.pauseThresholdSeconds = try values.decode(Double.self, forKey: .pauseThresholdSeconds)
        self.pauseKeepSeconds = try values.decode(Double.self, forKey: .pauseKeepSeconds)
        self.cutWordIds = try values.decode([String].self, forKey: .cutWordIds)
        self.cutPauseIds = try values.decode([String].self, forKey: .cutPauseIds)
        self.keptPauseIds = try values.decodeIfPresent([String].self, forKey: .keptPauseIds) ?? []
        self.corrections = try values.decode([String: String].self, forKey: .corrections)
        self.clips = try values.decode([ClipRange].self, forKey: .clips)
        self.activeClipId = try values.decode(Optional<String>.self, forKey: .activeClipId)
        self.cutEdges = try values.decodeIfPresent([String: Double].self, forKey: .cutEdges) ?? [:]
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.pauseThresholdSeconds, forKey: .pauseThresholdSeconds)
        try values.encode(self.pauseKeepSeconds, forKey: .pauseKeepSeconds)
        try values.encode(self.cutWordIds, forKey: .cutWordIds)
        try values.encode(self.cutPauseIds, forKey: .cutPauseIds)
        if !self.keptPauseIds.isEmpty { try values.encode(self.keptPauseIds, forKey: .keptPauseIds) }
        try values.encode(self.corrections, forKey: .corrections)
        try values.encode(self.clips, forKey: .clips)
        try values.encode(self.activeClipId, forKey: .activeClipId)
        if !self.cutEdges.isEmpty { try values.encode(self.cutEdges, forKey: .cutEdges) }
    }

}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct CaptionPosition: Codable, Sendable, Equatable {
    /// x; doc/architecture.md §3; shared/schemas/project.schema.json
    public var x: Double
    /// y; doc/architecture.md §3; shared/schemas/project.schema.json
    public var y: Double

    /// Creates an explicit value without I/O or generated identifiers.
    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    private enum CodingKeys: String, CodingKey {
        case x
        case y
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.x = try values.decode(Double.self, forKey: .x)
        self.y = try values.decode(Double.self, forKey: .y)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.x, forKey: .x)
        try values.encode(self.y, forKey: .y)
    }

}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct CaptionSettings: Codable, Sendable, Equatable {
    /// styleId; doc/architecture.md §3; shared/schemas/project.schema.json
    public var styleId: String
    /// overrides; doc/architecture.md §3; shared/schemas/project.schema.json
    public var overrides: [String: JSONValue]
    /// position; doc/architecture.md §3; shared/schemas/project.schema.json
    public var position: CaptionPosition?
    /// positionByAspect; doc/architecture.md §3; shared/schemas/project.schema.json
    public var positionByAspect: [String: CaptionPosition]

    /// Creates an explicit value without I/O or generated identifiers.
    public init(styleId: String = "off", overrides: [String: JSONValue] = [:], position: CaptionPosition? = nil, positionByAspect: [String: CaptionPosition] = [:]) {
        self.styleId = styleId
        self.overrides = overrides
        self.position = position
        self.positionByAspect = positionByAspect
    }

    private enum CodingKeys: String, CodingKey {
        case styleId
        case overrides
        case position
        case positionByAspect
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.styleId = try values.decode(String.self, forKey: .styleId)
        self.overrides = try values.decode([String: JSONValue].self, forKey: .overrides)
        self.position = try values.decode(Optional<CaptionPosition>.self, forKey: .position)
        self.positionByAspect = try values.decode([String: CaptionPosition].self, forKey: .positionByAspect)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.styleId, forKey: .styleId)
        try values.encode(self.overrides, forKey: .overrides)
        try values.encode(self.position, forKey: .position)
        try values.encode(self.positionByAspect, forKey: .positionByAspect)
    }

}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct ReframeSettings: Codable, Sendable, Equatable {
    /// mode; doc/architecture.md §3; shared/schemas/project.schema.json
    public var mode: String
    /// zoom; doc/architecture.md §3; shared/schemas/project.schema.json
    public var zoom: Double
    /// Mode `face` (a clip's "9:16 follows your face", ADR-R48): the crop's centre in picture space, top-left origin, the
    /// median measured face centre (`FaceFollowCrop.plan`). Omitted for the centre crop.
    public var centerX: Double?
    public var centerY: Double?

    /// The mode of a crop centred on the measured face.
    public static let faceMode = "face"

    /// Creates an explicit value without I/O or generated identifiers.
    public init(mode: String = "center", zoom: Double = 1, centerX: Double? = nil, centerY: Double? = nil) {
        self.mode = mode
        self.zoom = zoom
        self.centerX = centerX
        self.centerY = centerY
    }

    /// A static crop centred on `x`, `y` of the picture.
    public static func face(x: Double, y: Double) -> ReframeSettings { ReframeSettings(mode: faceMode, zoom: 1, centerX: x, centerY: y) }

    private enum CodingKeys: String, CodingKey {
        case mode
        case zoom
        case centerX
        case centerY
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.mode = try values.decode(String.self, forKey: .mode)
        self.zoom = try values.decode(Double.self, forKey: .zoom)
        self.centerX = try values.decodeIfPresent(Double.self, forKey: .centerX)
        self.centerY = try values.decodeIfPresent(Double.self, forKey: .centerY)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.mode, forKey: .mode)
        try values.encode(self.zoom, forKey: .zoom)
        try values.encodeIfPresent(self.centerX, forKey: .centerX)
        try values.encodeIfPresent(self.centerY, forKey: .centerY)
    }

}

/// Derived export configuration; architecture §4.1. Runtime only, not a ProjectExport field.
public struct ExportPreset: Codable, Sendable, Equatable {
    /// id; doc/architecture.md §3; shared/schemas/project.schema.json
    public var id: String
    /// name; doc/architecture.md §3; shared/schemas/project.schema.json
    public var name: String
    /// aspect; doc/architecture.md §3; shared/schemas/project.schema.json
    public var aspect: AspectRatio
    /// width; doc/architecture.md §3; shared/schemas/project.schema.json
    public var width: Int
    /// height; doc/architecture.md §3; shared/schemas/project.schema.json
    public var height: Int
    /// frameRate; doc/architecture.md §3; shared/schemas/project.schema.json
    public var frameRate: ExportFrameRate
    /// videoCodec; doc/architecture.md §3; shared/schemas/project.schema.json
    public var videoCodec: VideoCodec
    /// videoBitrate; doc/architecture.md §3; shared/schemas/project.schema.json
    public var videoBitrate: Int
    /// audioBitrate; doc/architecture.md §3; shared/schemas/project.schema.json
    public var audioBitrate: Int
    /// reframe; doc/architecture.md §3; shared/schemas/project.schema.json
    public var reframe: ReframeSettings
    /// burnCaptions; doc/architecture.md §3; shared/schemas/project.schema.json
    public var burnCaptions: Bool

    /// Creates an explicit value without I/O or generated identifiers.
    public init(id: String, name: String, aspect: AspectRatio, width: Int, height: Int, frameRate: ExportFrameRate = .source, videoCodec: VideoCodec = .h264, videoBitrate: Int = 8_000_000, audioBitrate: Int = 160_000, reframe: ReframeSettings = ReframeSettings(), burnCaptions: Bool = true) {
        self.id = id
        self.name = name
        self.aspect = aspect
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.videoCodec = videoCodec
        self.videoBitrate = videoBitrate
        self.audioBitrate = audioBitrate
        self.reframe = reframe
        self.burnCaptions = burnCaptions
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case aspect
        case width
        case height
        case frameRate
        case videoCodec
        case videoBitrate
        case audioBitrate
        case reframe
        case burnCaptions
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try values.decode(String.self, forKey: .id)
        self.name = try values.decode(String.self, forKey: .name)
        self.aspect = try values.decode(AspectRatio.self, forKey: .aspect)
        self.width = try values.decode(Int.self, forKey: .width)
        self.height = try values.decode(Int.self, forKey: .height)
        self.frameRate = try values.decode(ExportFrameRate.self, forKey: .frameRate)
        self.videoCodec = try values.decode(VideoCodec.self, forKey: .videoCodec)
        self.videoBitrate = try values.decode(Int.self, forKey: .videoBitrate)
        self.audioBitrate = try values.decode(Int.self, forKey: .audioBitrate)
        self.reframe = try values.decode(ReframeSettings.self, forKey: .reframe)
        self.burnCaptions = try values.decode(Bool.self, forKey: .burnCaptions)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.id, forKey: .id)
        try values.encode(self.name, forKey: .name)
        try values.encode(self.aspect, forKey: .aspect)
        try values.encode(self.width, forKey: .width)
        try values.encode(self.height, forKey: .height)
        try values.encode(self.frameRate, forKey: .frameRate)
        try values.encode(self.videoCodec, forKey: .videoCodec)
        try values.encode(self.videoBitrate, forKey: .videoBitrate)
        try values.encode(self.audioBitrate, forKey: .audioBitrate)
        try values.encode(self.reframe, forKey: .reframe)
        try values.encode(self.burnCaptions, forKey: .burnCaptions)
    }

}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct ProjectExport: Codable, Sendable, Equatable {
    /// Requested aspect; dimensions are derived from the source at export time.
    public var aspect: AspectRatio
    /// Bitrate quality; architecture §4.1.
    public var quality: ExportQuality
    /// Whether to write a subtitle sidecar next to each exported video.
    public var srt: Bool
    /// Last native export folder, or null to use Settings and platform defaults.
    public var folder: String?

    /// Creates an explicit value without I/O or generated identifiers.
    public init(aspect: AspectRatio = .source, quality: ExportQuality = .standard, srt: Bool = false, folder: String? = nil) {
        self.aspect = aspect
        self.quality = quality
        self.srt = srt
        self.folder = folder
    }

    private enum CodingKeys: String, CodingKey {
        case aspect
        case quality
        case srt
        case folder
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.aspect = try values.decode(AspectRatio.self, forKey: .aspect)
        self.quality = try values.decode(ExportQuality.self, forKey: .quality)
        self.srt = try values.decode(Bool.self, forKey: .srt)
        self.folder = try values.decode(Optional<String>.self, forKey: .folder)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.aspect, forKey: .aspect)
        try values.encode(self.quality, forKey: .quality)
        try values.encode(self.srt, forKey: .srt)
        try values.encode(self.folder, forKey: .folder)
    }

}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct ProjectAIClip: Codable, Sendable, Equatable {
    /// title; doc/architecture.md §3; shared/schemas/project.schema.json
    public var title: String
    /// reason; doc/architecture.md §3; shared/schemas/project.schema.json
    public var reason: String
    /// score; doc/architecture.md §3; shared/schemas/project.schema.json
    public var score: Int
    /// startWordId; doc/architecture.md §3; shared/schemas/project.schema.json
    public var startWordId: String
    /// endWordId; doc/architecture.md §3; shared/schemas/project.schema.json
    public var endWordId: String
    public var parts: [ClipWordRange]?
    public var notInTake: String?
    public var listenThrough: ClipListenThroughVerdict?

    /// Creates an explicit value without I/O or generated identifiers.
    public init(title: String, reason: String, score: Int, startWordId: String, endWordId: String, parts: [ClipWordRange]? = nil, notInTake: String? = nil, listenThrough: ClipListenThroughVerdict? = nil) {
        self.title = title
        self.reason = reason
        self.score = score
        self.startWordId = startWordId
        self.endWordId = endWordId
        self.parts = parts
        self.notInTake = notInTake
        self.listenThrough = listenThrough
    }

    private enum CodingKeys: String, CodingKey {
        case title
        case reason
        case score
        case startWordId
        case endWordId
        case parts
        case notInTake
        case listenThrough
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.title = try values.decode(String.self, forKey: .title)
        self.reason = try values.decode(String.self, forKey: .reason)
        self.score = try values.decode(Int.self, forKey: .score)
        self.startWordId = try values.decode(String.self, forKey: .startWordId)
        self.endWordId = try values.decode(String.self, forKey: .endWordId)
        self.parts = try values.decodeIfPresent([ClipWordRange].self, forKey: .parts)
        self.notInTake = try values.decodeIfPresent(String.self, forKey: .notInTake)
        self.listenThrough = try values.decodeIfPresent(ClipListenThroughVerdict.self, forKey: .listenThrough)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.title, forKey: .title)
        try values.encode(self.reason, forKey: .reason)
        try values.encodeIfPresent(self.listenThrough, forKey: .listenThrough)
        try values.encode(self.score, forKey: .score)
        try values.encode(self.startWordId, forKey: .startWordId)
        try values.encode(self.endWordId, forKey: .endWordId)
        try values.encodeIfPresent(self.parts, forKey: .parts)
        try values.encodeIfPresent(self.notInTake, forKey: .notInTake)
    }

}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct ProjectAIResult: Codable, Sendable, Equatable {
    /// id; doc/architecture.md §3; shared/schemas/project.schema.json
    public var id: String
    /// createdAt; doc/architecture.md §3; shared/schemas/project.schema.json
    public var createdAt: Date
    /// provider; doc/architecture.md §3; shared/schemas/project.schema.json
    public var provider: String
    /// model; doc/architecture.md §3; shared/schemas/project.schema.json
    public var model: String
    /// preset; doc/architecture.md §3; shared/schemas/project.schema.json
    public var preset: ClipPresetID
    /// instructions; doc/architecture.md §3; shared/schemas/project.schema.json
    public var instructions: String?
    /// language; doc/architecture.md §3; shared/schemas/project.schema.json
    public var language: String?
    /// inputSha256; doc/architecture.md §3; shared/schemas/project.schema.json
    public var inputSha256: String
    /// clips; doc/architecture.md §3; shared/schemas/project.schema.json
    public var clips: [ProjectAIClip]

    /// Creates an explicit value without I/O or generated identifiers.
    public init(id: String, createdAt: Date, provider: String, model: String, preset: ClipPresetID, instructions: String? = nil, language: String? = nil, inputSha256: String, clips: [ProjectAIClip] = []) {
        self.id = id
        self.createdAt = createdAt
        self.provider = provider
        self.model = model
        self.preset = preset
        self.instructions = instructions
        self.language = language
        self.inputSha256 = inputSha256
        self.clips = clips
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case createdAt
        case provider
        case model
        case preset
        case instructions
        case language
        case inputSha256
        case clips
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try values.decode(String.self, forKey: .id)
        self.createdAt = try values.decode(Date.self, forKey: .createdAt)
        self.provider = try values.decode(String.self, forKey: .provider)
        self.model = try values.decode(String.self, forKey: .model)
        self.preset = try values.decode(ClipPresetID.self, forKey: .preset)
        self.instructions = try values.decode(Optional<String>.self, forKey: .instructions)
        self.language = try values.decode(Optional<String>.self, forKey: .language)
        self.inputSha256 = try values.decode(String.self, forKey: .inputSha256)
        self.clips = try values.decode([ProjectAIClip].self, forKey: .clips)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.id, forKey: .id)
        try values.encode(self.createdAt, forKey: .createdAt)
        try values.encode(self.provider, forKey: .provider)
        try values.encode(self.model, forKey: .model)
        try values.encode(self.preset, forKey: .preset)
        try values.encode(self.instructions, forKey: .instructions)
        try values.encode(self.language, forKey: .language)
        try values.encode(self.inputSha256, forKey: .inputSha256)
        try values.encode(self.clips, forKey: .clips)
    }

}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct ProjectAI: Codable, Sendable, Equatable {
    /// results; doc/architecture.md §3; shared/schemas/project.schema.json
    public var results: [ProjectAIResult]

    /// Creates an explicit value without I/O or generated identifiers.
    public init(results: [ProjectAIResult] = []) {
        self.results = results
    }

    private enum CodingKeys: String, CodingKey {
        case results
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.results = try values.decode([ProjectAIResult].self, forKey: .results)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.results, forKey: .results)
    }

}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct ProjectVoiceLab: Codable, Sendable, Equatable {
    /// segments; doc/architecture.md §3; shared/schemas/project.schema.json
    public var segments: [VoiceLabSegment]
    /// Absent in v1; present in v2, even when empty.
    public var assets: [VoiceLabAsset]?
    public var cleanAudio: VoiceLabCleanAudio?
    public var voices: [VoiceLabVoiceReference]?
    public var videoAssets: [VoiceLabVideoAsset]?
    public var speakingRateSamples: [String: [VoiceLabRateSample]]?
    /// Whole-clip revoices in use (ADR-R46); schema v3 and later, omitted when there are none.
    public var wholeClipRevoices: [WholeClipRevoiceRecord]?

    /// Creates an explicit value without I/O or generated identifiers.
    public init(segments: [VoiceLabSegment] = [], assets: [VoiceLabAsset]? = nil, cleanAudio: VoiceLabCleanAudio? = nil, voices: [VoiceLabVoiceReference]? = nil, videoAssets: [VoiceLabVideoAsset]? = nil) {
        self.segments = segments
        self.assets = assets
        self.cleanAudio = cleanAudio
        self.voices = voices
        self.videoAssets = videoAssets
    }

    private enum CodingKeys: String, CodingKey {
        case segments
        case assets
        case cleanAudio, voices, videoAssets, speakingRateSamples, wholeClipRevoices
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.segments = try values.decode([VoiceLabSegment].self, forKey: .segments)
        self.assets = try values.decodeIfPresent([VoiceLabAsset].self, forKey: .assets)
        self.cleanAudio = try values.decodeIfPresent(VoiceLabCleanAudio.self, forKey: .cleanAudio)
        self.voices = try values.decodeIfPresent([VoiceLabVoiceReference].self, forKey: .voices)
        self.videoAssets = try values.decodeIfPresent([VoiceLabVideoAsset].self, forKey: .videoAssets)
        self.speakingRateSamples = try values.decodeIfPresent([String: [VoiceLabRateSample]].self, forKey: .speakingRateSamples)
        self.wholeClipRevoices = try values.decodeIfPresent([WholeClipRevoiceRecord].self, forKey: .wholeClipRevoices)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.segments, forKey: .segments)
        try values.encodeIfPresent(self.assets, forKey: .assets)
        try values.encodeIfPresent(self.speakingRateSamples, forKey: .speakingRateSamples)
        try values.encodeIfPresent(self.wholeClipRevoices, forKey: .wholeClipRevoices)
        if let voices { try values.encode(cleanAudio, forKey: .cleanAudio); try values.encode(voices, forKey: .voices); try values.encode(videoAssets, forKey: .videoAssets) }
    }

}

/// Share-helper captions by export target; publishing §2.1 and project schema `$defs.share`.
public struct ProjectShare: Codable, Sendable, Equatable {
    /// Edited share text keyed by "full" or a clip id. Loading prunes removed clip ids.
    public var captions: [String: String]

    /// Creates share state without publishing, network calls, or filesystem access.
    public init(captions: [String: String] = [:]) {
        self.captions = captions
    }
}

/// doc/architecture.md §3; shared/schemas/project.schema.json
public struct Project: Codable, Sendable, Equatable {
    /// format; doc/architecture.md §3; shared/schemas/project.schema.json
    public var format: String
    /// schemaVersion; doc/architecture.md §3; shared/schemas/project.schema.json
    public var schemaVersion: Int
    /// id; doc/architecture.md §3; shared/schemas/project.schema.json
    public var id: String
    /// title; doc/architecture.md §3; shared/schemas/project.schema.json
    public var title: String?
    /// createdAt; doc/architecture.md §3; shared/schemas/project.schema.json
    public var createdAt: Date
    /// modifiedAt; doc/architecture.md §3; shared/schemas/project.schema.json
    public var modifiedAt: Date
    /// savedBy; doc/architecture.md §3; shared/schemas/project.schema.json
    public var savedBy: ProjectWriter
    /// media; doc/architecture.md §3; shared/schemas/project.schema.json
    public var media: ProjectMedia
    /// transcript; doc/architecture.md §3; shared/schemas/project.schema.json
    public var transcript: Transcript?
    /// edits; doc/architecture.md §3; shared/schemas/project.schema.json
    public var edits: ProjectEdits
    /// captions; doc/architecture.md §3; shared/schemas/project.schema.json
    public var captions: CaptionSettings
    /// How clips should be made (design.md §6.6); nil until the user chooses on the clip style card.
    public var clipStyle: ClipStyle?
    public var styleKit: StyleKit?
    /// export; doc/architecture.md §3; shared/schemas/project.schema.json
    public var export: ProjectExport
    /// Share-helper state; publishing §2.1 and project schema.
    public var share: ProjectShare
    /// ai; doc/architecture.md §3; shared/schemas/project.schema.json
    public var ai: ProjectAI
    /// voiceLab; doc/architecture.md §3; shared/schemas/project.schema.json
    public var voiceLab: ProjectVoiceLab
    /// extensions; doc/architecture.md §3; shared/schemas/project.schema.json
    public var extensions: [String: JSONValue]?
    public var contextDemo: ContextDemoDocument?
    public var motionCues: [MotionCue]
    /// Background tracks under clips; schema v4 only, omitted when empty (doc/spec/music.md §2).
    public var music: [ProjectMusic]
    /// Effects on stretches of the recording (Ask Claude's toolbox); schema v4 only, omitted when empty (ai.md §18.2).
    public var clipEffects: [ClipEffect]

    /// Per-clip speed, frame, look, volume, fades, mute, flip and rotation; schema v4 only, omitted when empty (design.md §6.9).
    public var clipControls: [ProjectClipControls]

    /// Captions shown in another language over runs of words (Ask Claude's translate); schema v4 only, omitted when
    /// empty (ai.md §18.2).
    public var captionTranslations: [CaptionTranslation]
    public var agentThread: AgentThread?
    public var notes: [RecordingNote] = []
    /// Graphics clips own (scene pages, doc/spec/scenes.md); schema v11 only, omitted when empty (editing.md §10.12).
    public var scenes: [ProjectScene] = []
    public var pendingSpokenRetakes: SpokenEditCommands.Proposal? {
        get {
            guard case .object(let receipt) = extensions?["voxclip.spoken-retakes"],
                  case .number(let count) = receipt["commandCount"], let commandCount = Int(exactly: count), commandCount > 0,
                  case .array(let ids) = receipt["cutWordIds"] else { return nil }
            let cutWordIds = ids.compactMap { value -> String? in if case .string(let id) = value { id } else { nil } }
            guard cutWordIds.count == ids.count else { return nil }
            return .init(commandCount: commandCount, cutWordIds: Set(cutWordIds))
        }
        set {
            setExtension("voxclip.spoken-retakes", to: newValue.map {
                .object(["commandCount": .number(Double($0.commandCount)),
                         "cutWordIds": .array($0.cutWordIds.sorted().map(JSONValue.string))])
            })
        }
    }

    public var needsFirstTranscription: Bool {
        get { extensions?["voxclip.first-transcription"] == .bool(true) }
        set { setExtension("voxclip.first-transcription", to: newValue ? .bool(true) : nil) }
    }

    private mutating func setExtension(_ key: String, to value: JSONValue?) {
        if let value {
            if extensions == nil { extensions = [:] }
            extensions?[key] = value
        } else if extensions?.removeValue(forKey: key) != nil, extensions?.isEmpty == true { extensions = nil }
    }

    /// Creates an explicit value without I/O or generated identifiers.
    public init(format: String = "voxclip-project", schemaVersion: Int = 1, id: String, title: String? = nil, createdAt: Date, modifiedAt: Date, savedBy: ProjectWriter, media: ProjectMedia, transcript: Transcript? = nil, edits: ProjectEdits = ProjectEdits(), captions: CaptionSettings = CaptionSettings(), export: ProjectExport = ProjectExport(), share: ProjectShare = ProjectShare(), ai: ProjectAI = ProjectAI(), voiceLab: ProjectVoiceLab = ProjectVoiceLab(), extensions: [String: JSONValue]? = nil, contextDemo: ContextDemoDocument? = nil, motionCues: [MotionCue] = [], music: [ProjectMusic] = [], clipEffects: [ClipEffect] = [], clipControls: [ProjectClipControls] = [], captionTranslations: [CaptionTranslation] = []) {
        self.format = format
        self.schemaVersion = schemaVersion
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.modifiedAt = modifiedAt
        self.savedBy = savedBy
        self.media = media
        self.transcript = transcript
        self.edits = edits
        self.captions = captions
        self.export = export
        self.share = share
        self.ai = ai
        self.voiceLab = voiceLab
        self.extensions = extensions
        self.contextDemo = contextDemo
        self.motionCues = motionCues
        self.music = music
        self.clipEffects = clipEffects
        self.clipControls = clipControls
        self.captionTranslations = captionTranslations
        self.clipStyle = nil
        self.styleKit = nil
    }

    private enum CodingKeys: String, CodingKey {
        case format
        case schemaVersion
        case id
        case title
        case createdAt
        case modifiedAt
        case savedBy
        case media
        case transcript
        case edits
        case captions
        case clipStyle
        case styleKit
        case export
        case share
        case ai
        case voiceLab
        case extensions
        case contextDemo
        case motionCues
        case music
        case clipEffects
        case clipControls
        case captionTranslations
        case agentThread
        case notes
        case scenes
    }

    public init(from decoder: any Decoder) throws {
        ProjectJSONCounters.count(\.projectDecodes)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.format = try values.decode(String.self, forKey: .format)
        self.schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        self.id = try values.decode(String.self, forKey: .id)
        self.title = try values.decodeIfPresent(String.self, forKey: .title) ?? nil
        self.createdAt = try values.decode(Date.self, forKey: .createdAt)
        self.modifiedAt = try values.decode(Date.self, forKey: .modifiedAt)
        self.savedBy = try values.decode(ProjectWriter.self, forKey: .savedBy)
        self.media = try values.decode(ProjectMedia.self, forKey: .media)
        self.transcript = try values.decode(Optional<Transcript>.self, forKey: .transcript)
        self.edits = try values.decode(ProjectEdits.self, forKey: .edits)
        self.captions = try values.decode(CaptionSettings.self, forKey: .captions)
        self.clipStyle = try values.decodeIfPresent(ClipStyle.self, forKey: .clipStyle)
        self.styleKit = try values.decodeIfPresent(StyleKit.self, forKey: .styleKit)
        self.export = try values.decode(ProjectExport.self, forKey: .export)
        self.share = try values.decode(ProjectShare.self, forKey: .share)
        self.ai = try values.decode(ProjectAI.self, forKey: .ai)
        self.voiceLab = try values.decode(ProjectVoiceLab.self, forKey: .voiceLab)
        self.extensions = try values.decodeIfPresent([String: JSONValue].self, forKey: .extensions) ?? nil
        self.contextDemo = try values.decodeIfPresent(ContextDemoDocument.self, forKey: .contextDemo)
        self.motionCues = try values.decodeIfPresent([MotionCue].self, forKey: .motionCues) ?? []
        self.music = try values.decodeIfPresent([ProjectMusic].self, forKey: .music) ?? []
        self.clipEffects = try values.decodeIfPresent([ClipEffect].self, forKey: .clipEffects) ?? []
        self.clipControls = try values.decodeIfPresent([ProjectClipControls].self, forKey: .clipControls) ?? []
        self.captionTranslations = try values.decodeIfPresent([CaptionTranslation].self, forKey: .captionTranslations) ?? []
        self.agentThread = try values.decodeIfPresent(AgentThread.self, forKey: .agentThread)
        self.notes = try values.decodeIfPresent([RecordingNote].self, forKey: .notes) ?? []
        self.scenes = try values.decodeIfPresent([ProjectScene].self, forKey: .scenes) ?? []
        guard schemaVersion >= 4 || (!values.contains(.contextDemo) && !values.contains(.motionCues)) else {
            throw ContextDemoError.unsupportedVersion
        }
        guard schemaVersion >= 4 || !values.contains(.music) else { throw MusicProjectError.unsupportedVersion }
        guard schemaVersion >= 4 || !values.contains(.clipEffects) else { throw ClipEffectError.unsupportedVersion }
        guard schemaVersion >= 4 || !values.contains(.clipControls) else { throw ClipControlsProjectError.unsupportedVersion }
        guard schemaVersion >= 4 || !values.contains(.captionTranslations) else { throw CaptionTranslationError.unsupportedVersion }
        try ContextDemoProject.validate(self)
        try MusicProject.validate(self)
        try ClipEffects.validate(self)
        try ClipControlsProject.validate(self)
        try CaptionTranslations.validate(self)
        try ProjectScenes.validate(self)
    }

    public func encode(to encoder: any Encoder) throws {
        try ContextDemoProject.validate(self)
        try MusicProject.validate(self)
        try ClipEffects.validate(self)
        try ClipControlsProject.validate(self)
        try CaptionTranslations.validate(self)
        try ProjectScenes.validate(self)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(self.format, forKey: .format)
        try values.encode(self.schemaVersion, forKey: .schemaVersion)
        try values.encode(self.id, forKey: .id)
        try values.encodeIfPresent(self.title, forKey: .title)
        try values.encode(self.createdAt, forKey: .createdAt)
        try values.encode(self.modifiedAt, forKey: .modifiedAt)
        try values.encode(self.savedBy, forKey: .savedBy)
        try values.encode(self.media, forKey: .media)
        try values.encode(self.transcript, forKey: .transcript)
        try values.encode(self.edits, forKey: .edits)
        try values.encode(self.captions, forKey: .captions)
        try values.encodeIfPresent(self.clipStyle, forKey: .clipStyle)
        try values.encodeIfPresent(self.styleKit, forKey: .styleKit)
        try values.encode(self.export, forKey: .export)
        try values.encode(self.share, forKey: .share)
        try values.encode(self.ai, forKey: .ai)
        try values.encode(self.voiceLab, forKey: .voiceLab)
        try values.encodeIfPresent(self.extensions, forKey: .extensions)
        try values.encodeIfPresent(self.contextDemo, forKey: .contextDemo)
        if !self.motionCues.isEmpty { try values.encode(self.motionCues, forKey: .motionCues) }
        if !self.music.isEmpty { try values.encode(self.music, forKey: .music) }
        if !self.clipEffects.isEmpty { try values.encode(self.clipEffects, forKey: .clipEffects) }
        if !self.clipControls.isEmpty { try values.encode(self.clipControls, forKey: .clipControls) }
        if !self.captionTranslations.isEmpty { try values.encode(self.captionTranslations, forKey: .captionTranslations) }
        try values.encodeIfPresent(self.agentThread, forKey: .agentThread)
        if !notes.isEmpty { try values.encode(notes, forKey: .notes) }
        if !scenes.isEmpty { try values.encode(scenes, forKey: .scenes) }
    }

}
