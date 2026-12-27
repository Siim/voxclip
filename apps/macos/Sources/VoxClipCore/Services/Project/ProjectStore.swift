import Foundation

/// Atomic document I/O and source relinking; editing §10 and architecture §2.5, §7.1.
public protocol ProjectStore: Sendable {
    func load(from url: URL) async throws -> Project
    func save(_ project: Project, to url: URL) async throws
    func resolveSource(for project: Project, projectURL: URL) async throws -> URL
}

public enum RecordingMediaResolution: Equatable, Sendable {
    case found(URL), changed, missing

    public var url: URL? {
        if case .found(let url) = self { return url }
        return nil
    }
}

public actor JSONProjectStore: ProjectStore {
    public private(set) var loadWarnings: [String] = []
    private let logger: any Logger
    private let appVersion: String
    public init(appVersion: String? = AppVersion.current) {
        logger = RedactingLogger(homeDirectory: NSHomeDirectory())
        self.appVersion = AppVersion.resolveProjectWriter(appVersion)
    }
    public init(logger: any Logger, appVersion: String? = AppVersion.current) {
        self.logger = logger
        self.appVersion = AppVersion.resolveProjectWriter(appVersion)
    }
    public func load(from url: URL) async throws -> Project {
        try await loadReportingWarnings(from: url).0
    }

    public func loadReportingWarnings(from url: URL) async throws -> (Project, [String]) {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw VoxClipError.projectUnreadable("/: the project file could not be opened") }
        return try await loadReportingWarnings(data)
    }

    /// `load(from:)` for bytes already read: the command line keeps them, to save only over the same bytes
    /// (`saveSnapshot(_:to:overwrite:replacing:)`).
    package func loadReportingWarnings(_ data: Data) async throws -> (Project, [String]) {
        do {
            let (project, warnings) = try Self.decodeReportingWarnings(data)
            loadWarnings = warnings
            for warning in warnings { await logger.write(LogEntry(level: .warn, category: "import", message: warning)) }
            return (AgentTurns.recoveringAfterRelaunch(project), warnings)
        } catch let error as VoxClipError { throw error }
        catch let error as VoiceLabProjectError { throw error }
        catch { throw VoxClipError.projectUnreadable("/: the project file could not be opened") }
    }

    public func save(_ project: Project, to url: URL) async throws {
        _ = try await saveSnapshot(project, to: url)
    }

    public func saveSnapshot(_ project: Project, to url: URL) async throws -> Data {
        try await saveSnapshot(project, to: url, overwrite: true)
    }

    /// What `saveSnapshot(_:to:overwrite:replacing:)` throws when the file no longer holds the bytes it was loaded from.
    package struct ChangedMeanwhile: Error {}

    /// `replacing`: the bytes the project was loaded from. The file is replaced only while it still holds them, compared
    /// after the encoding and directly before the write, so a project saved elsewhere meanwhile, or removed, is never
    /// overwritten. Two writers within those same few milliseconds are not told apart: there is no lock between
    /// processes, and that is left.
    package func saveSnapshot(_ project: Project, to url: URL, overwrite: Bool, replacing loaded: Data? = nil) async throws -> Data {
        var snapshot = Self.cleanReferences(project).project
        if let resolved = try? await resolveSource(for: snapshot, projectURL: url) { snapshot.media.source.absolutePath = resolved.path }
        snapshot.modifiedAt = Date()
        snapshot.savedBy = ProjectWriter(version: appVersion)
        snapshot.media.source.relativePath = Self.relativePath(source: URL(fileURLWithPath: snapshot.media.source.absolutePath, isDirectory: false), projectURL: url)
        let data = try Self.encodeForSave(snapshot)
        if let loaded, (try? Data(contentsOf: url)) != loaded { throw ChangedMeanwhile() }
        do { try AtomicJSON.write(data, to: url, overwrite: overwrite) }
        catch let error as CocoaError where !overwrite && error.code == .fileWriteFileExists { throw error }
        catch { throw VoxClipError.projectUnreadable("Could not save project; existing edits are safe") }
        return data
    }

    public static func decode(_ data: Data) throws -> Project {
        try decodeReportingWarnings(data).0
    }

    public static func decodeReportingWarnings(_ data: Data) throws -> (Project, [String]) {
        do {
            let raw = try JSONDecoder().decode(JSONValue.self, from: data)
            ProjectJSONCounters.count(\.parses)
            try ProjectMigrations.checkVersion(raw)
            try ProjectValidation.validate(raw)
            // The same bytes, already checked: no second parse (JSONDecoder's date setting never reaches a JSONValue).
            var project = try ProjectJSON.decode(data, checked: raw)
            if project.transcript != nil {
                for index in project.transcript!.words.indices {
                    project.transcript!.words[index].text = EditingPrimitives.nfc(project.transcript!.words[index].text)
                }
            }
            if var spoken = project.media.spokenSources {
                for index in spoken.indices {
                    for word in spoken[index].transcript.words.indices {
                        spoken[index].transcript.words[word].text = EditingPrimitives.nfc(spoken[index].transcript.words[word].text)
                    }
                }
                project.media.spokenSources = spoken
            }
            project.edits.corrections = project.edits.corrections.mapValues(EditingPrimitives.nfc)
            try ProjectValidation.validateModel(project)
            let cleaned = cleanReferences(project)
            return (cleaned.project, cleaned.warnings)
        } catch let error as VoxClipError { throw error }
        catch let error as VoiceLabProjectError { throw error }
        catch let error as DecodingError { throw decodingFailure(error) }
        catch { throw VoxClipError.projectUnreadable("/: invalid project document") }
    }

    static func decodingFailure(_ error: DecodingError, under prefix: String? = nil) -> VoxClipError {
        let keys: [any CodingKey]
        let reason: String
        switch error {
        case .keyNotFound(let key, let context):
            keys = context.codingPath + [key]
            reason = "missing required field"
        case .typeMismatch(_, let context), .valueNotFound(_, let context), .dataCorrupted(let context):
            keys = context.codingPath
            reason = "invalid value"
        @unknown default:
            return .projectUnreadable("/: invalid project document")
        }
        // The path stops before the first key that is not a plain identifier, so a rejected key is never printed.
        let names = keys.map { key in key.intValue.map(String.init) ?? key.stringValue }
        let segments = (prefix.map { [$0] } ?? []) + names.prefix { ProjectValidation.isPathKey($0) }
        guard !segments.isEmpty else { return .projectUnreadable("/: invalid project document") }
        let path = segments.joined(separator: "/")
        return .projectUnreadable("\(path): \(reason)")
    }

    public static func encode(_ project: Project) throws -> Data {
        try encode(project, minimumVersion: 1)
    }

    package static func encodeForSave(_ project: Project) throws -> Data {
        try encode(project, minimumVersion: ProjectMigrations.frameVersion)
    }

    private static func encode(_ project: Project, minimumVersion: Int) throws -> Data {
        var snapshot = try ProjectMigrations.forWriting(pruneAIResults(cleanReferences(project).project), minimumVersion: minimumVersion)
        let clock = ProjectClock.build(snapshot)
        let words = clock.words
        let pauses = try clock.pauses(thresholdSeconds: snapshot.edits.pauseThresholdSeconds)
        let cutWords = Set(snapshot.edits.cutWordIds), cutPauses = Set(snapshot.edits.cutPauseIds)
        snapshot.edits.cutWordIds = words.map(\.id).filter { cutWords.contains($0) }
        snapshot.edits.cutPauseIds = pauses.map(\.id).filter { cutPauses.contains($0) }
        // `encodePrepared` (also behind `encode`) has validated these very bytes as a document.
        var encoded = try minimumVersion == 1 ? ProjectJSON.encode(snapshot) : ProjectJSON.encodePrepared(snapshot)
        try ProjectValidation.validateModel(snapshot)
        encoded.append(10)
        return try orderCorrections(encoded, ids: words.map(\.id))
    }

    public static func pruneAIResults(_ project: Project) -> Project {
        var snapshot = project
        let referenced = Set(snapshot.edits.clips.compactMap(\.aiResultId))
        let newest = snapshot.ai.results.enumerated().sorted {
            $0.element.createdAt == $1.element.createdAt ? $0.offset > $1.offset : $0.element.createdAt > $1.element.createdAt
        }
        let retained = Set(newest.prefix(10).map { $0.element.id }).union(referenced)
        snapshot.ai.results.removeAll { !retained.contains($0.id) }
        return snapshot
    }

    /// `data` with its `edits.corrections` in transcript order, the rest sorted after them. The corrections are read back
    /// from `data` as a whole project: on every save (the encoder always writes the key), that typed decode of the very
    /// bytes refuses a project the app could not open again before anything is written.
    static func orderCorrections(_ data: Data, ids: [String]) throws -> Data {
        guard let text = String(data: data, encoding: .utf8), let edits = text.range(of: "\n  \"edits\" : {"),
              let key = text[edits.upperBound...].range(of: "\n    \"corrections\" : {") else { return data }
        let corrections = try ProjectJSON.decoder().decode(Project.self, from: data).edits.corrections
        if corrections.isEmpty { return data }
        let end = text[key.upperBound...].range(of: "\n    }")
        guard let end else { return data }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let ordered = ids.filter { corrections[$0] != nil } + corrections.keys.filter { !ids.contains($0) }.sorted()
        let lines = try ordered.map { id in
            "      " + String(decoding: try encoder.encode(id), as: UTF8.self) + " : " + String(decoding: try encoder.encode(corrections[id]!), as: UTF8.self)
        }
        var result = text
        result.replaceSubrange(key.upperBound..<end.lowerBound, with: "\n" + lines.joined(separator: ",\n"))
        return Data(result.utf8)
    }

    /// Off the actor: a file on a share that stopped answering holds up only its own check.
    nonisolated public func resolveSource(for project: Project, projectURL: URL) async throws -> URL {
        let source = project.media.source
        var candidates = [URL(fileURLWithPath: source.absolutePath, isDirectory: false)]
        if let relative = source.relativePath { candidates.append(projectURL.deletingLastPathComponent().appendingPathComponent(relative).standardizedFileURL) }
        for candidate in candidates {
            try Task.checkCancellation()
            if let attributes = try? FileManager.default.attributesOfItem(atPath: candidate.path),
               (attributes[.size] as? NSNumber)?.int64Value == source.sizeBytes,
               (try? Self.contentKey(for: candidate)) == source.contentKey { return candidate }
        }
        throw VoxClipError.mediaMissing(URL(fileURLWithPath: source.absolutePath, isDirectory: false).lastPathComponent)
    }

    public static func footageURL(_ original: URL, beside primary: URL) -> URL {
        if FileManager.default.fileExists(atPath: original.path) { return original }
        return primary.deletingLastPathComponent().appendingPathComponent(original.lastPathComponent)
    }

    public static func recordingURL(_ reference: MediaReference, beside primary: URL, projectURL: URL? = nil) -> URL? {
        resolveRecording(reference, beside: primary, projectURL: projectURL).url
    }

    public static func resolveRecording(_ reference: MediaReference, beside primary: URL, projectURL: URL? = nil,
                                        checking: (URL, MediaReference) -> RecordingMediaResolution = recordingIdentity) -> RecordingMediaResolution {
        let original = URL(fileURLWithPath: reference.absolutePath, isDirectory: false)
        var candidates = [original]
        if let relative = reference.relativePath, let projectURL {
            candidates.append(projectURL.deletingLastPathComponent().appendingPathComponent(relative))
        }
        candidates.append(primary.deletingLastPathComponent().appendingPathComponent(original.lastPathComponent))
        var seen: Set<String> = []
        var unresolved: RecordingMediaResolution = .missing
        for candidate in candidates where seen.insert(candidate.standardizedFileURL.path).inserted {
            switch checking(candidate, reference) {
            case .found: return .found(candidate)
            case .changed: unresolved = .changed
            case .missing: break
            }
        }
        return unresolved
    }

    public static func recordingIdentity(at url: URL, matching reference: MediaReference) -> RecordingMediaResolution {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return .missing }
        guard Int64(size) == reference.sizeBytes else { return .changed }
        guard let key = try? contentKey(for: url) else { return .missing }
        return key == reference.contentKey ? .found(url) : .changed
    }

    public func relink(_ project: Project, to sourceURL: URL, probe: MediaProbeResult, confirmedDifferent: Bool = false) async throws -> Project {
        let key = try Self.contentKey(for: sourceURL)
        let attributes = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        guard let size = (attributes[.size] as? NSNumber)?.int64Value else { throw VoxClipError.mediaMissing(sourceURL.lastPathComponent) }
        let source = project.media.source
        let decision = RelinkDecision.decide(storedSize: source.sizeBytes, storedKey: source.contentKey,
            storedDuration: source.durationSeconds, size: size, key: key, duration: probe.durationSeconds,
            confirmedDifferent: confirmedDifferent)
        guard decision == .match || decision == .different else {
            throw VoxClipError.mediaMissing(sourceURL.lastPathComponent)
        }
        var result = project
        result.media.source.absolutePath = sourceURL.path
        if decision == .different {
            for index in result.notes.indices where result.notes[index].recordingKey == source.contentKey {
                result.notes[index].recordingKey = key
            }
            result.media.source.sizeBytes = size
            result.media.source.contentKey = key
            result.media.source.video = probe.video
            result.media.source.audio = probe.audio
            result.contextDemo = nil
            result.motionCues = []
        }
        return result
    }

    public static func contentKey(for url: URL) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attributes[.size] as? NSNumber)?.int64Value, size >= 0 else { throw VoxClipError.mediaMissing(url.lastPathComponent) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let length = size < 2_097_152 ? Int(size) : 1_048_576
        let head = try handle.read(upToCount: length) ?? Data()
        var tail = Data()
        if size >= 2_097_152 {
            try handle.seek(toOffset: UInt64(size - 1_048_576))
            tail = try handle.read(upToCount: 1_048_576) ?? Data()
        }
        guard head.count == length, size < 2_097_152 || tail.count == 1_048_576 else { throw VoxClipError.mediaMissing(url.lastPathComponent) }
        return SourceContentKey.hash(sizeBytes: size, head: head, tail: tail)
    }

    public static func relativePath(source: URL, projectURL: URL) -> String? {
        let source = source.standardizedFileURL, folder = projectURL.deletingLastPathComponent().standardizedFileURL
        if source.path.contains("\\") || source.pathComponents.contains(where: { ProjectValidation.matches($0, "[A-Za-z]:") }) { return nil }
        if let sourceVolume = try? source.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
           let folderVolume = try? folder.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
           !sourceVolume.isEqual(folderVolume) { return nil }
        let sourceParts = source.pathComponents, folderParts = folder.pathComponents
        let sharedCount = zip(sourceParts, folderParts).prefix { $0 == $1 }.count
        let parts = Array(repeating: "..", count: folderParts.count - sharedCount) + sourceParts.dropFirst(sharedCount)
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }

    public static func cleanReferences(_ project: Project) -> (project: Project, warnings: [String]) {
        var result = project
        var warnings: [String] = []
        let clock = ProjectClock.build(project)
        let words = clock.words
        let wordIDs = Set(words.map(\.id))
        let pauses = (try? clock.pauses(thresholdSeconds: project.edits.pauseThresholdSeconds)) ?? []
        let pauseIDs = Set(pauses.map(\.id))
        func warn(_ category: String, _ count: Int) { if count > 0 { warnings.append("Dropped \(count) invalid \(category) reference(s)") } }
        result.edits.cutWordIds = project.edits.cutWordIds.filter(wordIDs.contains)
        result.edits.cutPauseIds = project.edits.cutPauseIds.filter(pauseIDs.contains)
        warn("cut word", project.edits.cutWordIds.count - result.edits.cutWordIds.count)
        warn("cut pause", project.edits.cutPauseIds.count - result.edits.cutPauseIds.count)
        result.edits.corrections = project.edits.corrections.filter { id, text in words.contains { $0.id == id && $0.kind == .word && $0.text != text } }
        warn("correction", project.edits.corrections.count - result.edits.corrections.count)
        result.edits.clips = project.edits.clips.filter { $0.parts != nil || clipIndices($0, words: words) != nil }
        warn("clip", project.edits.clips.count - result.edits.clips.count)
        let clipIDs = Set(result.edits.clips.map(\.id)), aiIDs = Set(project.ai.results.map(\.id))
        result.media.footage.removeAll { !clipIDs.contains($0.clipID) }
        warn("companion footage", project.media.footage.count - result.media.footage.count)
        if let active = result.edits.activeClipId, !clipIDs.contains(active) { result.edits.activeClipId = nil; warn("active clip", 1) }
        for index in result.edits.clips.indices {
            if let id = result.edits.clips[index].aiResultId, !aiIDs.contains(id) {
                result.edits.clips[index].aiResultId = nil; result.edits.clips[index].aiClipIndex = nil; warn("AI result", 1)
            }
        }
        result.share.captions = project.share.captions.filter { $0.key == "full" || clipIDs.contains($0.key) }
        warn("share caption", project.share.captions.count - result.share.captions.count)
        // A scene whose clip is gone goes with it: such a file would not open again (doc/spec/scenes.md section 18).
        result.scenes.removeAll { !clipIDs.contains($0.clipId) }
        warn("scene", project.scenes.count - result.scenes.count)
        // A whole-clip revoice whose clip was just dropped goes with it (ADR-R46).
        let revoices = result.voiceLab.wholeClipRevoices?.count ?? 0
        WholeClipRevoice.pruneDangling(&result)
        warn("whole-clip revoice", revoices - (result.voiceLab.wholeClipRevoices?.count ?? 0))
        return (result, warnings)
    }
}
