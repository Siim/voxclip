import Foundation

/// The limits of `shared/prompts/clip-autopilot.json` (ai.md §16.4). The same numbers fill the system prompts and bound the
/// validator, so the two cannot drift.
public struct ClipAutopilotLimits: Sendable, Equatable {
    public let maxTranscriptWords, maxClips, maxCuts, maxPauseCuts, maxRewrites, maxRewriteWords, maxRewriteTextWords: Int
    public let maxCorrections, maxCorrectionWords: Int
    public let maxZooms, minWordsPerCaption, maxWordsPerCaption, maxMusic, maxQuestions, maxOptions: Int
    public let maxTitleScalars, maxHookScalars, maxPostScalars, maxReasonScalars, maxMusicPromptScalars, maxNoteBytes: Int
    /// The plan's `toneSummary` ("Hook first, two lines tightened"), prompt version 6.
    public let maxToneSummaryScalars: Int
    /// A series moment's span before cuts must last `minClipSeconds...maxClipSeconds`.
    public let minClipSeconds, maxClipSeconds: Double
    /// A finished clip lands at `minTargetSeconds...maxTargetSeconds` after cuts; up to `maxReasonedSeconds` with a reason.
    public let minTargetSeconds, maxTargetSeconds, maxReasonedSeconds: Double
    public let minSpeed, maxSpeed: Double
    public let maxZoomSeconds, minZoomScale, maxZoomScale, minUnderVoiceDb, maxUnderVoiceDb: Double

    init(_ value: JSONValue) throws {
        func int(_ key: String) throws -> Int {
            guard let number = value[ai: key].aiDouble, number == number.rounded(), number >= 0, number <= 1_000_000 else {
                throw VoxClipError.sharedResourcesMissing
            }
            return Int(number)
        }
        func double(_ key: String) throws -> Double {
            guard let number = value[ai: key].aiDouble, number.isFinite, number >= 0 else { throw VoxClipError.sharedResourcesMissing }
            return number
        }
        maxTranscriptWords = try int("maxTranscriptWords"); maxClips = try int("maxClips"); maxCuts = try int("maxCuts")
        maxPauseCuts = try int("maxPauseCuts"); maxRewrites = try int("maxRewrites"); maxRewriteWords = try int("maxRewriteWords")
        maxRewriteTextWords = try int("maxRewriteTextWords"); maxCorrections = try int("maxCorrections")
        maxCorrectionWords = try int("maxCorrectionWords"); maxZooms = try int("maxZooms")
        minWordsPerCaption = try int("minWordsPerCaption"); maxWordsPerCaption = try int("maxWordsPerCaption")
        maxMusic = try int("maxMusic"); maxQuestions = try int("maxQuestions"); maxOptions = try int("maxOptions")
        maxTitleScalars = try int("maxTitleScalars"); maxHookScalars = try int("maxHookScalars"); maxPostScalars = try int("maxPostScalars")
        maxReasonScalars = try int("maxReasonScalars"); maxMusicPromptScalars = try int("maxMusicPromptScalars")
        maxNoteBytes = try int("maxNoteBytes"); maxToneSummaryScalars = try int("maxToneSummaryScalars")
        minClipSeconds = try double("minClipSeconds"); maxClipSeconds = try double("maxClipSeconds")
        minTargetSeconds = try double("minTargetSeconds"); maxTargetSeconds = try double("maxTargetSeconds")
        maxReasonedSeconds = try double("maxReasonedSeconds"); minSpeed = try double("minSpeed"); maxSpeed = try double("maxSpeed")
        maxZoomSeconds = try double("maxZoomSeconds"); minZoomScale = try double("minZoomScale"); maxZoomScale = try double("maxZoomScale")
        minUnderVoiceDb = try double("minUnderVoiceDb"); maxUnderVoiceDb = try double("maxUnderVoiceDb")
        guard maxClips >= 1, maxRewriteWords >= 2, maxCorrectionWords >= 1, minWordsPerCaption >= 1, maxWordsPerCaption >= minWordsPerCaption,
              minClipSeconds < maxClipSeconds, minTargetSeconds < maxTargetSeconds, maxTargetSeconds <= maxReasonedSeconds,
              maxReasonedSeconds <= maxClipSeconds, minSpeed > 0, minSpeed < 1, maxSpeed > 1,
              minZoomScale >= 1, maxZoomScale >= minZoomScale, maxZoomScale <= MotionCue.maximumScale,
              maxUnderVoiceDb >= minUnderVoiceDb, maxMusic >= 1 else { throw VoxClipError.sharedResourcesMissing }
    }

    /// The `{name}` values the system prompts name.
    var templateValues: [String: String] {
        func text(_ value: Double) -> String { value == value.rounded() ? String(Int(value)) : String(value) }
        return ["maxClips": String(maxClips), "maxRewrites": String(maxRewrites), "maxRewriteWords": String(maxRewriteWords),
                "maxCorrectionWords": String(maxCorrectionWords),
                "minTargetSeconds": text(minTargetSeconds), "maxTargetSeconds": text(maxTargetSeconds), "maxReasonedSeconds": text(maxReasonedSeconds),
                "minSpeed": text(minSpeed), "maxSpeed": text(maxSpeed),
                "minWordsPerCaption": String(minWordsPerCaption), "maxWordsPerCaption": String(maxWordsPerCaption),
                "minUnderVoiceDb": text(minUnderVoiceDb), "maxUnderVoiceDb": text(maxUnderVoiceDb), "maxZoomSeconds": text(maxZoomSeconds),
                "minZoomScale": text(minZoomScale), "maxZoomScale": text(maxZoomScale), "maxOptions": String(maxOptions)]
    }
}

/// The fallbacks the validator uses for a value the reply leaves unreadable (ai.md §16.5).
public struct ClipAutopilotDefaults: Sendable, Equatable {
    public let styleID: String
    public let font: ClipAutopilotPlan.Font
    public let textCase: ClipAutopilotPlan.CaptionCase
    public let wordsPerCaption: Int
    public let underVoiceDb: Double
    public let zoomScale: Double
    public let score: Int
}

/// `shared/prompts/clip-autopilot.json`, read whole: every string the planner sends comes from it (ai.md §16.4).
public struct ClipAutopilotPrompt: Sendable {
    public let promptVersion: Int
    /// SHA-256 of the file's bytes with CRLF read as LF, as the Voice Lab prompts are hashed.
    public let sha256: String
    /// The clip plan's system prompt (stage 2, and a single clip), its sections joined and its limits filled in.
    public let system: String
    /// The series' first stage: picking the moments.
    public let momentsSystem: String
    let outlineSeconds: Double
    let outlineWords: Int
    let takesSystem: String
    let takesReason: JSONValue
    let shapeInstructions: String
    public let limits: ClipAutopilotLimits
    public let defaults: ClipAutopilotDefaults
    /// The looks in the order the prompt lists them: the visible looks of shared/looks/clip-looks.json (looks spec §9.2).
    public let looks: [ClipAutopilotPlan.LookPresetID]
    /// shared/looks/clip-looks.json: the looks the reply may name, their strengths and planner amounts, and the light
    /// thresholds the validator's Fix and dim-face rules read.
    public let library: ClipLookLibrary
    public let schemaName: String
    public let schema: JSONValue
    public let momentsSchemaName: String
    public let momentsSchema: JSONValue
    public let stickers: Set<String>
    public let clipOutputTokens: Int
    public let momentsOutputTokens: Int
    public let minimumTimeout: Duration
    public let instrumentalSuffix: String
    let transcript: JSONValue
    let request: JSONValue

    public static let path = "prompts/clip-autopilot.json"

    public init(shared: SharedResources) throws {
        let read = try VoiceLabLLMChecks.readPrompt(shared, Self.path)
        try self.init(document: read.document, sha256: read.sha256, stickers: AskClaudePrompt.load(shared: shared).stickers,
                      looks: ClipLookLibrary.load(shared: shared))
    }

    init(document: JSONValue, sha256: String, stickers: Set<String> = [], looks library: ClipLookLibrary) throws {
        guard document[ai: "schemaVersion"].aiInt == 3, let version = document[ai: "promptVersion"].aiInt, version >= 1,
              let name = document[ai: "schemaName"].aiString, let momentsName = document[ai: "momentsSchemaName"].aiString,
              CanonicalResponseParser.validateSchemaSubset(document[ai: "schema"]),
              CanonicalResponseParser.validateSchemaSubset(document[ai: "momentsSchema"]),
              document[ai: "momentsSchema"][ai: "properties"][ai: "clips"][ai: "items"][ai: "type"].aiString == "object",
              let clipTokens = document[ai: "maxOutputTokens"][ai: "clip"].aiInt, clipTokens > 0,
              let momentsTokens = document[ai: "maxOutputTokens"][ai: "moments"].aiInt, momentsTokens > 0,
              let timeout = document[ai: "minimumTimeoutSeconds"].aiInt, timeout > 0,
              let suffix = document[ai: "music"][ai: "instrumentalSuffix"].aiString else { throw VoxClipError.sharedResourcesMissing }
        let limits = try ClipAutopilotLimits(document[ai: "limits"])
        let values = document[ai: "defaults"]
        guard let style = values[ai: "styleId"].aiString, let family = values[ai: "fontFamily"].aiString,
              let weight = values[ai: "fontWeight"].aiInt, let textCase = values[ai: "case"].aiString.flatMap(ClipAutopilotPlan.CaptionCase.init),
              let words = values[ai: "wordsPerCaption"].aiInt, (limits.minWordsPerCaption...limits.maxWordsPerCaption).contains(words),
              let under = values[ai: "underVoiceDb"].aiDouble, (limits.minUnderVoiceDb...limits.maxUnderVoiceDb).contains(under),
              let scale = values[ai: "zoomScale"].aiDouble, (limits.minZoomScale...limits.maxZoomScale).contains(scale),
              let score = values[ai: "score"].aiInt, (1...10).contains(score) else { throw VoxClipError.sharedResourcesMissing }
        // The looks the prompt offers are exactly the visible looks of the library, each with the line
        // tools/looks/generate_prompt_looks.py wrote from it.
        var looks: [ClipAutopilotPlan.LookPresetID] = []
        var lookLines: [String] = []
        let visible = library.visible.map(\.id)
        for item in document[ai: "looks"].aiArray {
            guard let id = item[ai: "id"].aiString, visible.contains(id), !looks.contains(.init(rawValue: id)),
                  let line = item[ai: "line"].aiString, line.hasPrefix(id + ": ") else { throw VoxClipError.sharedResourcesMissing }
            looks.append(.init(rawValue: id))
            lookLines.append("- " + line)
        }
        guard looks.count == visible.count else { throw VoxClipError.sharedResourcesMissing }
        var templateValues = limits.templateValues
        templateValues["looks"] = lookLines.joined(separator: "\n")
        templateValues["effectStickers"] = stickers.sorted().joined(separator: " ")
        self.stickers = stickers
        let directional = document[ai: "directionalZooms"]
        var schema = document[ai: "schema"]
        var zoomSection: String?
        var clipVersion = version
        if directional != .null {
            let direction = directional[ai: "directionSchema"]
            guard let newVersion = directional[ai: "promptVersion"].aiInt, newVersion > 0,
                  let section = directional[ai: "section"].aiString, !section.isEmpty,
                  direction[ai: "type"].aiString == "string",
                  Set(direction[ai: "enum"].aiArray.compactMap(\.aiString)) == Set(ClipAutopilotPlan.Zoom.Direction.allCases.map(\.rawValue)),
                  var root = schema.aiObject, var properties = schema[ai: "properties"].aiObject,
                  var zooms = properties["zooms"]?.aiObject, var item = zooms["items"]?.aiObject,
                  var fields = item["properties"]?.aiObject, fields["direction"] == nil else { throw VoxClipError.sharedResourcesMissing }
            fields["direction"] = direction
            item["properties"] = .object(fields)
            zooms["items"] = .object(item)
            properties["zooms"] = .object(zooms)
            root["properties"] = .object(properties)
            schema = .object(root)
            guard CanonicalResponseParser.validateSchemaSubset(schema) else { throw VoxClipError.sharedResourcesMissing }
            clipVersion = max(version, newVersion)
            zoomSection = section
            templateValues["minDirectionalZoomSeconds"] = String(ClipAutopilotPlan.Zoom.minimumDirectionalSeconds)
            templateValues["maxDirectionalZoomSeconds"] = String(Int(ClipAutopilotPlan.Zoom.maximumDirectionalSeconds))
            templateValues["minZoomScale"] = String(ClipAutopilotPlan.Zoom.minimumDirectionalScale)
            templateValues["maxDirectionalZoomScale"] = String(ClipAutopilotPlan.Zoom.maximumDirectionalScale)
            templateValues["minDirectionalZoomSpacing"] = String(Int(ClipAutopilotPlan.Zoom.minimumStartSpacing))
        }
        self.promptVersion = clipVersion
        self.sha256 = sha256
        self.system = try Self.system(document, "plan", templateValues, zoomSection: zoomSection)
        self.momentsSystem = try Self.system(document, "moments", templateValues)
        self.outlineSeconds = document[ai: "outlineThreshold"][ai: "seconds"].aiDouble ?? .infinity
        self.outlineWords = document[ai: "outlineThreshold"][ai: "words"].aiInt ?? .max
        self.takesSystem = document[ai: "sections"][ai: "takes"].aiString ?? ""
        self.takesReason = document[ai: "takeReason"]
        self.shapeInstructions = document[ai: "sections"][ai: "shapes"].aiString ?? ""
        self.limits = limits
        self.defaults = ClipAutopilotDefaults(styleID: style, font: .init(family: family, weight: weight), textCase: textCase,
                                              wordsPerCaption: words, underVoiceDb: under, zoomScale: scale, score: score)
        self.looks = looks
        self.library = library
        self.schemaName = name
        self.schema = schema
        self.momentsSchemaName = momentsName
        self.momentsSchema = document[ai: "momentsSchema"]
        self.clipOutputTokens = clipTokens
        self.momentsOutputTokens = momentsTokens
        self.minimumTimeout = .seconds(timeout)
        self.instrumentalSuffix = suffix
        self.transcript = document[ai: "transcriptBlock"]
        self.request = document[ai: "request"]
    }

    /// One system prompt: the `sections` its list names, joined by blank lines, with every `{name}` filled.
    static func system(_ document: JSONValue, _ key: String, _ values: [String: String], zoomSection: String? = nil) throws -> String {
        let names = document[ai: "system"][ai: key].aiArray.compactMap(\.aiString)
        guard !names.isEmpty else { throw VoxClipError.sharedResourcesMissing }
        let parts = try names.map { name in
            let override = name == "zooms" ? zoomSection : nil
            guard let text = override ?? document[ai: "sections"][ai: name].aiString, !text.isEmpty else { throw VoxClipError.sharedResourcesMissing }
            return text
        }
        return try fill(parts.joined(separator: "\n\n"), values)
    }

    /// One `request` template with its `{name}` values filled in one pass, so a value is never read as a template.
    func request(_ key: String, _ values: [String: String]) throws -> String {
        guard let template = request[ai: key].aiString else { throw VoxClipError.sharedResourcesMissing }
        return try Self.fill(template, values)
    }

    func transcriptTemplate(_ key: String) throws -> String {
        guard let template = transcript[ai: key].aiString else { throw VoxClipError.sharedResourcesMissing }
        return template
    }

    var lineWords: Int { max(1, transcript[ai: "lineWords"].aiInt ?? 16) }

    /// Fills `{name}` placeholders; a placeholder without a value is a defect of the shared file.
    static func fill(_ template: String, _ values: [String: String]) throws -> String {
        var missing = false
        let result = template.replacing(#/\{([A-Za-z][A-Za-z0-9]*)\}/#) { match in
            guard let value = values[String(match.1)] else { missing = true; return String(match.0) }
            return value
        }
        guard !missing else { throw VoxClipError.sharedResourcesMissing }
        return result
    }
}
