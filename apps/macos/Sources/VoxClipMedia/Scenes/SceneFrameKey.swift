import CryptoKit
import Foundation
import Synchronization
import VoxClipCore
import VoxClipSceneClient

/// Everything that changes a pixel of a drawn scene (scene plan 4b, decision 1). A wrong key shows old graphics, the worst
/// fault here, so the key takes the page's folder digest, the data after the times were put in, size, frames per
/// second, frame count, the layers, the helper (its version and its executable's own digest, so two builds of one
/// version never share frames) and this Mac's system build.
public struct SceneFrameKey: Sendable, Hashable, CustomStringConvertible {
    public let asset: String
    public let data: Data
    public let width: Int
    public let height: Int
    public let fps: Double
    public let frameCount: Int
    public let layers: [SceneLayer]
    public let helper: SceneHelperIdentity
    public let systemBuild: String

    public init(asset: String, data: Data, width: Int, height: Int, fps: Double, frameCount: Int, layers: [SceneLayer],
                helper: SceneHelperIdentity, systemBuild: String = SceneFrameKey.currentSystemBuild) {
        self.asset = asset; self.data = data; self.width = width; self.height = height; self.fps = fps
        self.frameCount = frameCount; self.layers = layers; self.helper = helper; self.systemBuild = systemBuild
    }

    /// The key's name: lowercase SHA-256 of every part, each on its own line, the data as its own digest.
    public var value: String {
        let fields = ["voxclip-scene-frames/1", asset, Self.hex(SHA256.hash(data: data)), "\(width)x\(height)",
                      String(format: "%.6f", fps), "\(frameCount)", layers.map(\.rawValue).joined(separator: ","),
                      helper.version, helper.digest, systemBuild]
        return Self.hex(SHA256.hash(data: Data(fields.joined(separator: "\n").utf8)))
    }
    public var description: String { value }

    /// `kern.osversion`: the build of the running macOS (27A123 and so on); WebKit changes with it.
    public static let currentSystemBuild: String = {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 else { return "unknown" }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }()

    static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
}

/// Which helper draws: the version linked into it (the app's, `tools/release/version.py`) and the SHA-256 of its executable.
public struct SceneHelperIdentity: Sendable, Hashable {
    public let version: String
    public let digest: String
    public init(version: String, digest: String) { self.version = version; self.digest = digest }

    private static let known = Mutex<[String: (stamp: String, identity: SceneHelperIdentity)]>([:])

    /// The identity of the helper at `url`, read once per file (kept by path, size, modification time and inode).
    public static func of(_ url: URL) throws -> SceneHelperIdentity {
        let path = url.resolvingSymlinksInPath().path
        var st = stat()
        guard stat(path, &st) == 0 else { throw SceneError.helperUnavailable("there is no voxclip-scene at \(path).") }
        let stamp = "\(st.st_size):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec):\(st.st_ino)"
        if let cached = known.withLock({ $0[path] }), cached.stamp == stamp { return cached.identity }
        let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped)
        let info = CFBundleCopyInfoDictionaryForURL(URL(fileURLWithPath: path) as CFURL) as? [String: Any] ?? [:]
        let version = "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
        let identity = SceneHelperIdentity(version: version, digest: SceneFrameKey.hex(SHA256.hash(data: data)))
        known.withLock { $0[path] = (stamp, identity) }
        return identity
    }
}
