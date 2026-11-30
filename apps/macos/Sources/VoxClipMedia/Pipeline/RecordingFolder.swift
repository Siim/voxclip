import AVFoundation
import CryptoKit
import Foundation
import VoxClipCore

public struct FolderRecording: Identifiable, Sendable, Equatable {
    public var id: String { url.path }
    public let url: URL
    public var duration: Double { media.durationSeconds }
    public let bytes: Int64
    public fileprivate(set) var fingerprint: String?
    public fileprivate(set) var imported = false
    public let media: MediaProbeResult
    public let originalMedia: MediaProbeResult
    public let sidecar: URL?
}

public enum RecordingFolder {
    public static func previewAsset(for url: URL) -> AVURLAsset {
        AVURLAsset(url: url, options: url.pathExtension.lowercased() == "lrf" ? [AVURLAssetOverrideMIMETypeKey: "video/mp4"] : nil)
    }

    public static func scan(_ folder: URL, library: URL, probe: any MediaProbe = AVMediaProbe(allowsDJIPreviews: true),
                            onListing: @Sendable ([FolderRecording]) async -> Void = { _ in }) async throws -> [FolderRecording] {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = files.enumerator(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
            throw CocoaError(.fileReadNoPermission)
        }
        var urls: [URL] = []
        var sidecars: [String: [URL]] = [:]
        while let url = enumerator.nextObject() as? URL {
            try Task.checkCancellation()
            let facts = try url.resourceValues(forKeys: keys)
            if facts.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            guard facts.isRegularFile == true else { continue }
            let ext = url.pathExtension.lowercased()
            if ["mov", "mp4", "m4v"].contains(ext) { urls.append(url) }
            if ext == "lrf" { sidecars[sidecarKey(url), default: []].append(url) }
        }
        let originalsByStem = Dictionary(grouping: urls, by: sidecarKey)
        var listing: [FolderRecording] = []
        for url in urls.sorted(by: { $0.path.localizedStandardCompare($1.path) == .orderedAscending }) {
            try Task.checkCancellation()
            guard let original = try? await probe.probe(url), original.video != nil,
                  let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { continue }
            let key = sidecarKey(url)
            if originalsByStem[key]?.count == 1, let matches = sidecars[key], matches.count == 1, let sidecar = matches.first,
               let preview = try? await probe.probe(sidecar), preview.video != nil, preview.audio != nil, preview.isPlayable,
               await audioRangesMatch(url, sidecar) {
                listing.append(.init(url: url, bytes: Int64(bytes), media: preview, originalMedia: original, sidecar: sidecar))
            } else {
                listing.append(.init(url: url, bytes: Int64(bytes), media: original, originalMedia: original, sidecar: nil))
            }
        }
        if listing.contains(where: { $0.sidecar != nil }) { await onListing(listing) }
        let candidates = listing
        let worker = Task.detached(priority: .utility) { try identify(candidates, library: library) }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    private static func sidecarKey(_ url: URL) -> String {
        url.deletingLastPathComponent().appendingPathComponent(url.deletingPathExtension().lastPathComponent.lowercased()).path
    }

    private static func audioRangesMatch(_ original: URL, _ sidecar: URL) async -> Bool {
        guard let full = try? await firstAudioRange(in: original),
              let preview = try? await firstAudioRange(in: sidecar),
              full.start.isNumeric, preview.start.isNumeric,
              full.duration.isNumeric, preview.duration.isNumeric else { return false }
        let limit = CMTime(value: 50, timescale: 1_000)
        return CMTimeAbsoluteValue(CMTimeSubtract(full.start, preview.start)) <= limit
            && CMTimeAbsoluteValue(CMTimeSubtract(full.duration, preview.duration)) <= limit
    }

    private static func firstAudioRange(in url: URL) async throws -> CMTimeRange? {
        guard let audio = try await previewAsset(for: url).loadTracks(withMediaType: .audio).first else { return nil }
        let (range, edits) = try await audio.load(.timeRange, .segments)
        if edits.isEmpty { return range }
        guard let first = edits.first(where: { !$0.isEmpty }),
              let last = edits.last(where: { !$0.isEmpty }) else { return nil }
        return CMTimeRange(start: first.timeMapping.target.start, end: last.timeMapping.target.end)
    }

    private static func identify(_ listing: [FolderRecording], library: URL) throws -> [FolderRecording] {
        let known = try importedHashes(library)
        var seen = Set<String>()
        return try listing.compactMap { candidate in
            try Task.checkCancellation()
            let key = try hash(candidate.url)
            guard seen.insert(key).inserted else { return nil }
            var recording = candidate
            recording.fingerprint = key
            recording.imported = known.contains(key)
            return recording
        }
    }

    public static func copy(_ recording: FolderRecording, to directory: URL) async throws -> URL {
        let worker = Task.detached(priority: .utility) { try copyOriginal(recording, to: directory) }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    private static func copyOriginal(_ recording: FolderRecording, to directory: URL) throws -> URL {
        try Task.checkCancellation()
        guard let key = recording.fingerprint else { throw VoxClipError.decodeFailed("Recording fingerprint is unavailable") }
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = String(recording.url.deletingPathExtension().lastPathComponent.prefix(100))
        let destination = directory.appendingPathComponent("\(base)--\(key).\(recording.url.pathExtension.lowercased())")
        if files.fileExists(atPath: destination.path), try hash(destination) == key { return destination }
        let staged = directory.appendingPathComponent(".copy-\(UUID().uuidString)")
        defer { try? files.removeItem(at: staged) }
        try files.copyItem(at: recording.url, to: staged)
        guard try hash(staged) == key else { throw VoxClipError.decodeFailed("Recording changed after it was scanned") }
        try Task.checkCancellation()
        if files.fileExists(atPath: destination.path) { _ = try files.replaceItemAt(destination, withItemAt: staged) }
        else { try files.moveItem(at: staged, to: destination) }
        return destination
    }

    private static func importedHashes(_ root: URL) throws -> Set<String> {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var known = Set<String>()
        while let url = enumerator.nextObject() as? URL {
            try Task.checkCancellation()
            guard url.pathExtension == "voxclip" else { continue }
            let stem = url.deletingPathExtension()
            let name = stem.lastPathComponent
            let key = String(name.suffix(64))
            if key.count == 64, name.dropLast(64).hasSuffix("--"), key.allSatisfy({ $0.isASCII && $0.isHexDigit }),
               ["mov", "mp4", "m4v"].contains(where: { FileManager.default.fileExists(atPath: stem.appendingPathExtension($0).path) }) {
                known.insert(key)
            }
        }
        return known
    }

    private static func hash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var sha = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            sha.update(data: data)
        }
        return sha.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
