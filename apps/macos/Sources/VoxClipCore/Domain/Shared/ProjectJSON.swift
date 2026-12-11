import Foundation

/// Portable document encoding; editing §10.1. Dates use `UTCTimestamp`, never a default Date strategy.
public enum ProjectJSON {
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .utcTimestamp
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .utcTimestamp
        return decoder
    }

    public static func decode(_ data: Data) throws -> Project {
        let document = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let raw = try decoder().decode(JSONValue.self, from: data)
        try ProjectMigrations.checkVersion(raw)
        if let version = document?["schemaVersion"] as? Int, version >= 3 { try validateV3Wire(document) }
        try ProjectValidation.validate(raw)
        let project = try decoder().decode(Project.self, from: data)
        for (index, source) in (project.media.spokenSources ?? []).enumerated() {
            try ProjectValidation.validateTranscript(source.transcript, normalizeWordText: true, at: "media/spokenSources/\(index)/transcript")
        }
        try validate(project)
        return project
    }

    private static func validateV3Wire(_ document: [String: Any]?) throws {
        func contains(_ object: [String: Any], _ keys: [String]) -> Bool { keys.allSatisfy { object.keys.contains($0) } }
        guard let voice = document?["voiceLab"] as? [String: Any],
              let clean = voice["cleanAudio"] as? [String: Any],
              contains(clean, ["mode", "assetId", "mix"]),
              let segments = voice["segments"] as? [[String: Any]] else { throw VoxClipError.projectUnreadable("Incomplete Voice Lab render policy") }
        let recipeKeys = ["audio", "words", "outDuration", "seed", "chunks", "roomTone", "seams", "video", "qa", "provenance", "cost", "voiceSource", "voiceRefId", "consentVerifiedAt"]
        let qaKeys = ["transcriptTokens", "transcriptExact", "transcriptMatch", "lufsJumpLu", "peakDbfs", "speakerScore", "speakerThreshold", "speakerModel", "speakerPassed"]
        let videoKeys = ["mode", "sourceStartSample", "sourceEndSample", "outputSamples", "retimeFactor", "zoom", "faceX", "faceY",
                         "assetId", "provider", "model", "requestId", "windowStartSample", "windowEndSample", "syncMode"]
        for segment in segments {
            guard let candidates = segment["candidates"] as? [[String: Any]] else { throw VoxClipError.projectUnreadable("Incomplete Voice Lab candidates") }
            for candidate in candidates {
                if let rejected = candidate["rejected"], !(rejected is NSNull), candidate["recipe"] == nil { continue }
                guard let recipe = candidate["recipe"] as? [String: Any], contains(recipe, recipeKeys),
                      let qa = recipe["qa"] as? [String: Any], contains(qa, qaKeys),
                      let video = recipe["video"] as? [String: Any], contains(video, videoKeys) else { throw VoxClipError.projectUnreadable("Incomplete Voice Lab render recipe") }
            }
        }
    }

    public static func encode(_ project: Project) throws -> Data {
        let project = try ProjectMigrations.forWriting(project)
        for (index, source) in (project.media.spokenSources ?? []).enumerated() {
            try ProjectValidation.validateTranscript(source.transcript, at: "media/spokenSources/\(index)/transcript")
        }
        try validate(project)
        let data = try encoder().encode(project)
        try ProjectValidation.validate(decoder().decode(JSONValue.self, from: data))
        return data
    }

    public static func validate(_ project: Project) throws {
        if project.schemaVersion > ProjectMigrations.currentVersion { throw VoxClipError.projectTooNew }
        guard project.format == "voxclip-project", (1...ProjectMigrations.currentVersion).contains(project.schemaVersion) else {
            throw VoxClipError.projectUnreadable("Unsupported document format or Voice Lab schema")
        }
        if let transcript = project.transcript {
            var identifiers = Set<String>()
            var previousStart = -Double.infinity
            for word in transcript.words {
                guard word.start.isFinite, word.end.isFinite, word.start >= 0, word.end > word.start,
                      word.start >= previousStart, identifiers.insert(word.id).inserted else {
                    throw VoxClipError.projectUnreadable("Invalid transcript item or timing")
                }
                previousStart = word.start
            }
        }
        try ProjectClock.validate(project)
        try ProjectValidation.require(project.agentThread == nil || project.schemaVersion >= ProjectMigrations.frameVersion, "Agent threads require project version 8")
        try ProjectValidation.require(project.agentThread?.turns.contains(where: { $0.state == .queued }) != true || project.schemaVersion >= ProjectMigrations.queuedTurnsVersion, "Queued chat turns require project version 10")
        try ProjectValidation.require(project.agentThread?.evictedSpend == nil || project.schemaVersion >= ProjectMigrations.queuedTurnsVersion, "Evicted chat spend requires project version 10")
        try CutEdges.validate(project)
        if let thread = project.agentThread { try AgentThreadWire.validate(thread) }
        try VoiceLabProject.validate(project)
        try ContextDemoProject.validate(project)
        try MusicProject.validate(project)
        try ClipControlsProject.validate(project)
        try StoryClips.validate(project)
    }
}
