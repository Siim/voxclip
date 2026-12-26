import CryptoKit
import Foundation
import Synchronization
import VoxClipCore
import VoxClipSceneClient

/// Why a scene's folder can't be used now.
public enum SceneAssetProblem: Error, Sendable, Equatable, CustomStringConvertible {
    /// No folder under the digest on this Mac.
    case missing
    /// The folder's names or bytes no longer match its digest.
    case changed
    /// The folder breaks the page contract's file rules.
    case invalid(String)

    public var description: String {
        switch self {
        case .missing: "The scene's files are not on this Mac."
        case .changed: "The scene's files changed since it was made."
        case .invalid(let reason): "The scene's folder can't be used: \(reason)"
        }
    }
}

/// The scenes' folders (page, fonts, pictures) in the app's own data under their digest, written once and checked on every
/// open, like demo recordings and own pictures (scene plan 4b, decision 5), and the digests this Mac allows to run
/// (decision 8). Never in the project file: a file could claim its own permission. Nothing is deleted by itself for now.
public struct SceneAssets: Sendable {
    public static let folderName = "Scenes"
    public let root: URL

    public init(root: URL) { self.root = root }
    public init(locations: DataLocations) { root = locations.root.appendingPathComponent(Self.folderName, isDirectory: true) }

    /// SHA-256 over the folder's names and bytes, as the page sees it: every file the contract lets in (names starting
    /// with "." are skipped), sorted by path, each as its UTF-8 path, a zero byte, its length as 8 bytes little endian
    /// and its bytes. `scene.json` counts too.
    public static func digest(of folder: URL) throws -> String {
        let read: SceneFolder
        do { read = try SceneFolder.read(folder, limits: .standard) } catch let error as SceneError { throw SceneAssetProblem.invalid("\(error)") }
        var files = read.files.map { ($0.path, $0.data) }
        if let data = read.sceneJSON { files.append(("scene.json", data)) }
        var hash = SHA256()
        for (path, data) in files.sorted(by: { Array($0.0.utf8).lexicographicallyPrecedes(Array($1.0.utf8)) }) {
            hash.update(data: Data(path.utf8)); hash.update(data: Data([0]))
            withUnsafeBytes(of: UInt64(data.count).littleEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: data)
        }
        return SceneFrameKey.hex(hash.finalize())
    }

    public func folder(_ digest: String) -> URL { root.appendingPathComponent(digest, isDirectory: true) }

    /// Copies a checked folder in under its digest, once. Returns the digest. A folder already stored stays as it is.
    @discardableResult
    public func store(_ source: URL) throws -> String {
        let digest = try Self.digest(of: source)
        let manager = FileManager.default, target = folder(digest)
        if manager.fileExists(atPath: target.path), (try? check(digest)) != nil { return digest }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".\(UUID().uuidString).partial", isDirectory: true)
        defer { try? manager.removeItem(at: staging) }
        let read = try SceneFolder.read(source, limits: .standard)
        for (path, data) in read.files.map({ ($0.path, $0.data) }) + (read.sceneJSON.map { [("scene.json", $0)] } ?? []) {
            let url = staging.appendingPathComponent(path)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .withoutOverwriting)
        }
        guard try Self.digest(of: staging) == digest else { throw SceneAssetProblem.changed }
        if manager.fileExists(atPath: target.path) { try manager.removeItem(at: target) }
        try manager.moveItem(at: staging, to: target)
        return digest
    }

    /// `check`, remembered while every file of the folder keeps its name, size and modification time, for the preview's
    /// builds after each edit. An export checks the bytes again (`check`).
    public func checkRemembered(_ digest: String) throws -> URL {
        let url = folder(digest)
        guard let signature = Self.signature(url) else { throw SceneAssetProblem.missing }
        if let known = Self.remembered.withLock({ $0[url.path] }), known.signature == signature {
            if let problem = known.problem { throw problem }
            return url
        }
        do {
            let checked = try check(digest)
            Self.remembered.withLock { $0[url.path] = (signature, nil) }
            return checked
        } catch let problem as SceneAssetProblem {
            Self.remembered.withLock { $0[url.path] = (signature, problem) }
            throw problem
        }
    }

    private static let remembered = Mutex<[String: (signature: String, problem: SceneAssetProblem?)]>([:])

    /// Every file under `folder` with its size and modification time, in order; nil when the folder isn't there.
    static func signature(_ folder: URL) -> String? {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue,
              let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else {
            return nil
        }
        var lines: [String] = []
        for case let file as URL in files {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            lines.append("\(file.path)|\(values?.fileSize ?? -1)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)")
        }
        return lines.sorted().joined(separator: "\n")
    }

    /// The folder of `digest`, checked against it now.
    public func check(_ digest: String) throws -> URL {
        let url = folder(digest)
        guard FileManager.default.fileExists(atPath: url.appendingPathComponent("index.html").path) else { throw SceneAssetProblem.missing }
        guard try Self.digest(of: url) == digest else { throw SceneAssetProblem.changed }
        return url
    }

    // MARK: This Mac's permission

    var allowList: URL { root.appendingPathComponent("allowed.json") }

    /// Whether this Mac lets the page with `digest` run. Scenes made here are allowed when they are made.
    public func isAllowed(_ digest: String) -> Bool { allowed().contains(digest) }

    public func allow(_ digest: String) throws {
        var set = allowed()
        guard set.insert(digest).inserted else { return }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(AllowList(digests: set.sorted())).write(to: allowList, options: .atomic)
    }

    func allowed() -> Set<String> {
        guard let data = try? Data(contentsOf: allowList), let list = try? JSONDecoder().decode(AllowList.self, from: data),
              list.schema == AllowList.currentSchema else { return [] }
        return Set(list.digests.filter { $0.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil })
    }

    struct AllowList: Codable {
        static let currentSchema = "voxclip-scene-allow/1"
        var schema = currentSchema
        var digests: [String]
    }
}
