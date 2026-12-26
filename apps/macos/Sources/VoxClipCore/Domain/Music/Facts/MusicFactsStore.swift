import Foundation

/// Measured facts kept beside their track (doc/spec/music.md §9.3): next to the asset's file in the app's data folder
/// (`DataLocations.root`/Music/<project>/), named by the asset's digest and the method, so another file or another way
/// of measuring never reads them. Kept facts that do not decode, are of another file or method, or hold numbers that make
/// no sense are not used: the track is measured again.
package enum MusicFactsStore {
    /// At most this many bytes are read back.
    static let largestFile = 8 << 20

    package static func url(for asset: MusicAsset, in locations: DataLocations) -> URL {
        let file = MusicRenderInput.url(for: asset, dataRoot: locations.root)
        return file.deletingLastPathComponent()
            .appendingPathComponent("\(file.lastPathComponent).\(asset.sha256).\(MusicFactsMethod.identifier).json", isDirectory: false)
    }

    /// The kept facts of `asset`, when they can be used as they are.
    package static func kept(for asset: MusicAsset, in locations: DataLocations) -> MusicFacts? {
        let url = url(for: asset, in: locations)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true,
              let size = values.fileSize, size <= largestFile,
              let data = try? Data(contentsOf: url), let facts = try? JSONDecoder().decode(MusicFacts.self, from: data),
              facts.isCurrent(for: asset.sha256), facts.problem == nil else { return nil }
        return facts
    }

    /// Keeps `facts` of `asset` beside it, replacing what was kept.
    package static func keep(_ facts: MusicFacts, for asset: MusicAsset, in locations: DataLocations) throws {
        guard facts.isCurrent(for: asset.sha256) else { throw MusicFactsError.notTheGivenFile }
        let url = url(for: asset, in: locations)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try facts.json(pretty: false).write(to: url, options: .atomic)
    }
}
