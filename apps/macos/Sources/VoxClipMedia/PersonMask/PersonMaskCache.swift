import Foundation
import VoxClipCore

/// Where a recording's masks live in the app: `Cache/<contentKey>/masks/`, beside its frame analysis
/// (`FrameAnalysisCache`, architecture §8.2). The cache's first eviction pass removes it with the rest of what an entry
/// can rebuild, and clearing the cache drops it.
extension PersonMasks {
    public static let cacheFolderName = "masks"

    /// `Cache/<contentKey>/masks/`, only for a well-formed key (the cache's lowercase SHA-256) and only through real
    /// folders, made one level at a time like the frame analysis's. Nil when that is not possible.
    public static func cacheFolder(contentKey: String, locations: DataLocations, create: Bool) -> URL? {
        cacheFolder(contentKey: contentKey, cache: locations.cache, create: create)
    }

    /// `cacheFolder` in the cache folder `cache` (`DataLocations.cache`).
    public static func cacheFolder(contentKey: String, cache: URL, create: Bool) -> URL? {
        guard let entry = try? CacheStore(cache: cache).entryDirectory(contentKey: contentKey) else { return nil }
        let root = entry.deletingLastPathComponent()
        if !CacheStore.isRealDirectory(root) {
            guard create, (try? FileManager.default.attributesOfItem(atPath: root.path)) == nil,
                  (try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)) != nil else { return nil }
        }
        let masks = entry.appendingPathComponent(cacheFolderName, isDirectory: true)
        for folder in [entry, masks] where !CacheStore.isRealDirectory(folder) {
            guard create, (try? FileManager.default.attributesOfItem(atPath: folder.path)) == nil,
                  (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)) != nil,
                  CacheStore.isRealDirectory(folder) else { return nil }
        }
        return masks
    }

    /// Opens a recording's masks in the app's cache (`cacheFolder`). `contentKey` is the recording's cache key.
    public static func open(recording url: URL, contentKey: String, locations: DataLocations,
                            method: PersonMaskMethod = .standard) async throws -> PersonMasks {
        guard let folder = cacheFolder(contentKey: contentKey, locations: locations, create: true) else {
            throw PersonMaskError.storage("the cache folder for this recording can't be used")
        }
        return try await open(recording: url, contentKey: contentKey, folder: folder, method: method)
    }
}
