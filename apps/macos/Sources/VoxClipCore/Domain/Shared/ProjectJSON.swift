import Foundation
import Synchronization

/// The JSON parses, document validations and whole-`Project` decodes behind one open or save, counted for tests
/// (`measure`, DEBUG only); a no-op otherwise.
enum ProjectJSONCounters {
    struct Counts: Equatable, Sendable {
        var parses = 0
        var rawValidations = 0
        var projectDecodes = 0
        /// `AgentThreadWire.size` calls by `AgentTurns.retainCheckpoints`, each a whole-thread encode.
        var threadSizes = 0
        /// Patch documents (`AgentTurns.document`) built, and the transcript and spoken-recording words they encoded.
        var patchDocuments = 0
        var patchDocumentWords = 0
    }
    #if DEBUG
    final class Recorder: Sendable { let counts = Mutex(Counts()) }
    @TaskLocal static var recorder: Recorder?
    static func measure<T>(_ body: () throws -> T) rethrows -> (T, Counts) {
        let recorder = Recorder()
        let value = try $recorder.withValue(recorder) { try body() }
        return (value, recorder.counts.withLock { $0 })
    }
    #endif
    @inline(__always) static func count(_ key: WritableKeyPath<Counts, Int>, by amount: @autoclosure () -> Int = 1) {
        #if DEBUG
        if let recorder { let amount = amount(); recorder.counts.withLock { $0[keyPath: key] += amount } }
        #endif
    }
}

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
        let raw = try decoder().decode(JSONValue.self, from: data)
        ProjectJSONCounters.count(\.parses)
        try ProjectMigrations.checkVersion(raw)
        try validateV3Wire(raw)
        try ProjectValidation.validate(raw)
        ProjectJSONCounters.count(\.rawValidations)
        return try decodeProject(data)
    }

    /// `data`'s project for `JSONProjectStore`, which has already decoded `data` as `raw` and passed it through
    /// `ProjectMigrations.checkVersion` and `ProjectValidation.validate`, in that order: the rest of `decode`, with no
    /// second parse.
    package static func decode(_ data: Data, checked raw: JSONValue) throws -> Project {
        try validateV3Wire(raw)
        return try decodeProject(data)
    }

    private static func decodeProject(_ data: Data) throws -> Project {
        let project = try decoder().decode(Project.self, from: data)
        ProjectJSONCounters.count(\.projectDecodes)
        for (index, source) in (project.media.spokenSources ?? []).enumerated() {
            try ProjectValidation.validateTranscript(source.transcript, normalizeWordText: true, at: "media/spokenSources/\(index)/transcript")
        }
        try validate(project)
        return project
    }

    /// A version 3 or later document has a complete Voice Lab render policy and recipe on the wire. Keys are checked
    /// for presence: one holding null counts. Read from the decoded `JSONValue`, which keeps the first of duplicate keys
    /// and null values as `JSONSerialization`, which this used to parse a third time, does.
    private static func validateV3Wire(_ raw: JSONValue) throws {
        // `checkVersion` has passed: the version is a whole number from 1 to the current one.
        guard case .object(let document) = raw, case .number(let version)? = document["schemaVersion"], version >= 3 else { return }
        func object(_ value: JSONValue?) -> [String: JSONValue]? { if case .object(let object)? = value { object } else { nil } }
        func objects(_ value: JSONValue?) -> [[String: JSONValue]]? {
            guard case .array(let items)? = value else { return nil }
            let objects = items.compactMap(object)
            return objects.count == items.count ? objects : nil
        }
        func contains(_ object: [String: JSONValue], _ keys: [String]) -> Bool { keys.allSatisfy { object[$0] != nil } }
        guard let voice = object(document["voiceLab"]),
              let clean = object(voice["cleanAudio"]),
              contains(clean, ["mode", "assetId", "mix"]),
              let segments = objects(voice["segments"]) else { throw VoxClipError.projectUnreadable("Incomplete Voice Lab render policy") }
        let recipeKeys = ["audio", "words", "outDuration", "seed", "chunks", "roomTone", "seams", "video", "qa", "provenance", "cost", "voiceSource", "voiceRefId", "consentVerifiedAt"]
        let qaKeys = ["transcriptTokens", "transcriptExact", "transcriptMatch", "lufsJumpLu", "peakDbfs", "speakerScore", "speakerThreshold", "speakerModel", "speakerPassed"]
        let videoKeys = ["mode", "sourceStartSample", "sourceEndSample", "outputSamples", "retimeFactor", "zoom", "faceX", "faceY",
                         "assetId", "provider", "model", "requestId", "windowStartSample", "windowEndSample", "syncMode"]
        for segment in segments {
            guard let candidates = objects(segment["candidates"]) else { throw VoxClipError.projectUnreadable("Incomplete Voice Lab candidates") }
            for candidate in candidates {
                if let rejected = candidate["rejected"], rejected != .null, candidate["recipe"] == nil { continue }
                guard let recipe = object(candidate["recipe"]), contains(recipe, recipeKeys),
                      let qa = object(recipe["qa"]), contains(qa, qaKeys),
                      let video = object(recipe["video"]), contains(video, videoKeys) else { throw VoxClipError.projectUnreadable("Incomplete Voice Lab render recipe") }
            }
        }
    }

    public static func encode(_ project: Project) throws -> Data {
        try encodePrepared(ProjectMigrations.forWriting(project))
    }

    static func encodePrepared(_ project: Project) throws -> Data {
        for (index, source) in (project.media.spokenSources ?? []).enumerated() {
            try ProjectValidation.validateTranscript(source.transcript, at: "media/spokenSources/\(index)/transcript")
        }
        try validate(project)
        let data = try encoder().encode(project)
        try ProjectValidation.validate(decoder().decode(JSONValue.self, from: data))
        ProjectJSONCounters.count(\.parses)
        ProjectJSONCounters.count(\.rawValidations)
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
        try CutEdges.validate(project)
        if let thread = project.agentThread { try AgentThreadWire.validate(thread) }
        try VoiceLabProject.validate(project)
        try ContextDemoProject.validate(project)
        try MusicProject.validate(project)
        try ClipControlsProject.validate(project)
        try StoryClips.validate(project)
    }
}
