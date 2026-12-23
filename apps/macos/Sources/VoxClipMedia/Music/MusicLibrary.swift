import CryptoKit
import Darwin
import Foundation
import Synchronization
import VoxClipCore

/// Stores a used track in `<data folder>/Music/<projectId>/music-<slug>-<hash>.<ext>`; doc/spec/music.md §2.
/// The name carries the content hash, so the same track is stored once and an existing file is never overwritten.
public enum MusicAssetStore {
    public static let maximumBytes = 200 * 1_024 * 1_024

    public struct StoredTrack: Codable, Sendable {
        public let track: ProjectMusic
        public let mood: String
    }

    public static func reusableTracks(projectId: String, dataRoot: URL) async -> [StoredTrack] {
        guard UUID(uuidString: projectId) != nil else { return [] }
        let folder = MusicRenderInput.root(dataRoot: dataRoot).appendingPathComponent(projectId, isDirectory: true)
        guard (try? folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return [] }
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys),
                                                                  options: .skipsHiddenFiles)) ?? []
        let names = Set(files.map(\.lastPathComponent))
        var tracks: [StoredTrack] = []
        for audio in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            if Task.isCancelled { break }
            let name = audio.lastPathComponent
            guard name.hasPrefix("music-"), MusicAsset.extensions.contains(audio.pathExtension),
                  let values = try? audio.resourceValues(forKeys: keys), values.isRegularFile == true,
                  values.isSymbolicLink == false, let size = values.fileSize, (1...maximumBytes).contains(size) else { continue }
            let file = projectId + "/" + name
            let sidecar = audio.appendingPathExtension("generated.json")
            guard names.contains(sidecar.lastPathComponent),
                  let metadata = try? sidecar.resourceValues(forKeys: keys), metadata.isRegularFile == true,
                  metadata.isSymbolicLink == false, let size = metadata.fileSize, size <= 16_384,
                  let data = try? Data(contentsOf: sidecar), let item = try? JSONDecoder().decode(StoredTrack.self, from: data),
                  item.track.source == .generated, item.track.asset.file == file,
                  (try? MusicProject.validate(item.track, projectId: projectId)) != nil else { continue }
            tracks.append(item)
        }
        return tracks
    }

    public static func store(_ data: Data, title: String, fileExtension: String, projectId: String, dataRoot: URL) throws -> MusicAsset.Stored {
        guard !data.isEmpty, data.count <= maximumBytes, MusicAsset.extensions.contains(fileExtension) else {
            throw VoxClipError.decodeFailed("The music file is empty, too large or of an unknown type")
        }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let name = "music-" + slug(title) + "-" + hash.prefix(8) + "." + fileExtension
        let file = projectId + "/" + name
        let folder = MusicRenderInput.root(dataRoot: dataRoot).appendingPathComponent(projectId, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = folder.appendingPathComponent(name)
        if let existing = try? Data(contentsOf: url) {
            guard SHA256.hash(data: existing).map({ String(format: "%02x", $0) }).joined() == hash else {
                throw VoxClipError.exportFailed("A different music file already has this name; it was kept")
            }
            return MusicAsset.Stored(file: file, sha256: hash, url: url)
        }
        let partial = folder.appendingPathComponent("." + name + "." + UUID().uuidString.lowercased() + ".partial")
        guard FileManager.default.createFile(atPath: partial.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw VoxClipError.diskFull(folder.path)
        }
        defer { try? FileManager.default.removeItem(at: partial) }
        guard partial.path.withCString({ source in url.path.withCString { renamex_np(source, $0, UInt32(RENAME_EXCL)) } }) == 0 else {
            if errno == EEXIST { return try store(data, title: title, fileExtension: fileExtension, projectId: projectId, dataRoot: dataRoot) }
            throw VoxClipError.exportFailed("The music file could not be saved")
        }
        return MusicAsset.Stored(file: file, sha256: hash, url: url)
    }

    /// The canonical part of a stored name: lower-case letters, digits and dashes, at most 40 characters.
    static func slug(_ title: String) -> String {
        let folded = title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX")).lowercased()
        var result = ""
        for scalar in folded.unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) { result.unicodeScalars.append(scalar) }
            else if !result.isEmpty, !result.hasSuffix("-") { result += "-" }
            if result.count >= 40 { break }
        }
        while result.hasSuffix("-") { result.removeLast() }
        return result.isEmpty ? "track" : result
    }

    /// The ID of a stored track, from its content hash.
    public static func identifier(_ stored: MusicAsset.Stored) -> String { "music-" + stored.sha256.prefix(12) }

    /// The stored bytes of track `id` when its details file was never written, by the hash both names carry.
    public static func undescribedFile(id: String, projectId: String, dataRoot: URL) -> URL? {
        guard id.hasPrefix("music-"), id.count == 18, UUID(uuidString: projectId) != nil else { return nil }
        let folder = MusicRenderInput.root(dataRoot: dataRoot).appendingPathComponent(projectId, isDirectory: true)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
        return files.first { file in
            guard MusicAsset.extensions.contains(file.pathExtension),
                  file.deletingPathExtension().lastPathComponent.hasSuffix("-" + id.dropFirst(6).prefix(8)),
                  let values = try? file.resourceValues(forKeys: keys) else { return false }
            return values.isRegularFile == true && values.isSymbolicLink == false
        }
    }

    /// Describes a generated track that has no details file again, from its own bytes, and writes that file.
    public static func describing(id: String, title: String, prompt: String, projectId: String, dataRoot: URL) async throws -> ProjectMusic? {
        guard let url = undescribedFile(id: id, projectId: projectId, dataRoot: dataRoot) else { return nil }
        let data = try Data(contentsOf: url)
        let candidate = MusicCandidate(id: id, source: .generated, title: title, license: .generated, fileExtension: url.pathExtension, prompt: prompt)
        let track = try await importing(data, candidate: candidate, projectId: projectId, clipId: nil, dataRoot: dataRoot)
        return track.id == id ? track : nil
    }

    /// The project entry for a stored candidate, with the default level, ducking and fades.
    public static func entry(for candidate: MusicCandidate, stored: MusicAsset.Stored, durationSeconds: Double, clipId: String?) throws -> ProjectMusic {
        guard durationSeconds.isFinite, durationSeconds > 0, durationSeconds <= ProjectMusic.maximumDuration else {
            throw VoxClipError.decodeFailed("The music file is longer than 30 minutes or has no length")
        }
        return ProjectMusic(id: identifier(stored), clipId: clipId, asset: MusicAsset(file: stored.file, sha256: stored.sha256, durationSeconds: durationSeconds),
                            source: candidate.source, title: candidate.title, creator: candidate.creator, license: candidate.license,
                            attribution: candidate.attribution, sourceUrl: candidate.sourceUrl,
                            prompt: candidate.source == .generated ? candidate.prompt : nil)
    }

    /// Stores the bytes, measures their length and builds the entry; the file must decode.
    public static func importing(_ data: Data, candidate: MusicCandidate, projectId: String, clipId: String?, dataRoot: URL,
                                 mood: String? = nil) async throws -> ProjectMusic {
        let stored = try store(data, title: candidate.title, fileExtension: candidate.fileExtension, projectId: projectId, dataRoot: dataRoot)
        let seconds = try await MusicBedRenderer.durationSeconds(stored.url)
        let track = try entry(for: candidate, stored: stored, durationSeconds: seconds, clipId: nil)
        if track.source == .generated, let data = try? JSONEncoder().encode(StoredTrack(track: track, mood: mood ?? track.title)) {
            try? data.write(to: stored.url.appendingPathExtension("generated.json"), options: .atomic)
        }
        var placed = track
        placed.clipId = clipId
        return placed
    }
}

extension MusicAsset {
    /// A stored file before its length is known.
    public struct Stored: Sendable, Equatable {
        public let file: String
        public let sha256: String
        public let url: URL
    }
}

/// Claude's best three across sources for one brief (doc/spec/music.md §3.4): one free library match, one Eleven Music
/// track priced but not yet made, and the user's own file when one fits by name. A source that cannot answer adds a
/// note and never hides the others. The autopilot planner calls it through `MusicSuggesting`.
public final class MusicSuggestionService: MusicSuggesting {
    private let library: OpenverseMusicClient?
    private let eleven: ElevenMusicClient?
    private let hasElevenKey: @Sendable () async -> Bool
    private let folder: @Sendable () -> URL?
    private let quotes = Mutex<[String: MusicQuote]>([:])

    public init(library: OpenverseMusicClient?, eleven: ElevenMusicClient?, hasElevenKey: @escaping @Sendable () async -> Bool,
                folder: @escaping @Sendable () -> URL?) {
        self.library = library; self.eleven = eleven; self.hasElevenKey = hasElevenKey; self.folder = folder
    }

    public func candidates(for brief: MusicBrief, clipSeconds: Double) async -> MusicSuggestionResult {
        var result = MusicSuggestionResult()
        if library != nil {
            do {
                if var match = try await browse(brief, clipSeconds: clipSeconds).candidates.first {
                    match.reason = brief.reason ?? match.reason
                    result.candidates.append(match)
                } else {
                    result.notes[.library] = "No free track matched \u{201C}\(brief.searchText)\u{201D}. Search other words."
                }
            } catch {
                result.notes[.library] = Self.note(error)
            }
        }
        if eleven != nil {
            let offered = await generation(for: brief, clipSeconds: clipSeconds)
            result.candidates += offered.candidates
            result.notes[.generated] = offered.notes[.generated]
        }
        if let own = MusicLibraryFolder.best(MusicLibraryFolder.files(in: folder()), keywords: brief.keywords) {
            var match = own
            match.reason = "From your Music folder"
            result.candidates.append(match)
        }
        return result
    }

    public func browse(_ brief: MusicBrief, clipSeconds: Double, page: Int = 1) async throws -> MusicCatalogPage {
        guard let library else { throw VoxClipError.providerError("The free music library is unavailable.", provider: "openverse") }
        let result = try await library.searchPage(brief.searchText, keywords: brief.keywords, clipSeconds: clipSeconds, page: page)
        let matches = result.candidates.map { candidate in
            var match = candidate
            if !match.tags.isEmpty { match.reason = match.tags.prefix(3).joined(separator: ", ") }
            return match
        }
        return MusicCatalogPage(candidates: matches, nextPage: result.nextPage)
    }

    public func generation(for brief: MusicBrief, clipSeconds: Double) async -> MusicSuggestionResult {
        guard let eleven else { return .init(notes: [.generated: "Eleven Music pricing is unavailable."]) }
        guard await hasElevenKey() else {
            return .init(notes: [.generated: "Add an ElevenLabs key in Settings to make music for this clip."])
        }
        do {
            let quote = try eleven.quote(prompt: brief.compositionPrompt, clipSeconds: clipSeconds)
            let title = brief.mood.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = MusicCandidate(id: "eleven-" + quote.id.uuidString.lowercased(), source: .generated,
                                           title: String((title.isEmpty ? "Made for this clip" : title.prefix(1).uppercased() + title.dropFirst()).prefix(200)),
                                           license: .generated, fileExtension: "mp3", prompt: quote.prompt,
                                           durationSeconds: Double(quote.lengthSeconds), estimate: quote.estimate,
                                           reason: brief.reason ?? "Made to the clip's length")
            quotes.withLock { $0[candidate.id] = quote }
            return .init(candidates: [candidate])
        } catch {
            return .init(notes: [.generated: Self.note(error)])
        }
    }

    /// The approved quote behind a generated candidate, used once.
    public func quote(for candidate: MusicCandidate) -> MusicQuote? {
        quotes.withLock { $0.removeValue(forKey: candidate.id) }
    }

    static func note(_ error: any Error) -> String {
        switch error as? VoxClipError {
        case .offline: "You're offline. The free music library is unavailable."
        case .rateLimited: "The free library asked VoxClip to wait. Try again in a minute."
        default: (error as? LocalizedError)?.errorDescription ?? "This source is not available right now."
        }
    }
}
