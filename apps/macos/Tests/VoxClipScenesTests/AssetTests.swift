import CryptoKit
import Foundation
import Testing
@testable import VoxClipMedia
import VoxClipSceneClient

/// A scene's folder lives in app data under its digest, checked on every open; this Mac's permission is a list of
/// digests there, never in the project (scene plan 4b, decisions 5 and 8).
@Suite struct SceneAssetsTests {
    static let page = Data("<!doctype html><html><body><div data-layer=\"front\"></div><script>window.scene={ready:Promise.resolve(),init(){},seek(n){return n}}</script></body></html>".utf8)

    static func folder(_ files: [String: Data]) throws -> URL {
        let url = ScenesFixture.temporary("folder")
        for (path, data) in files {
            let file = url.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        return url
    }

    /// The format, spelled out: sorted paths, each with a zero byte, its length as 8 bytes little endian and its bytes.
    static func expected(_ files: [String: Data]) -> String {
        var hash = SHA256()
        for (path, data) in files.sorted(by: { Array($0.key.utf8).lexicographicallyPrecedes(Array($1.key.utf8)) }) {
            hash.update(data: Data(path.utf8) + [0])
            var n = UInt64(data.count).littleEndian
            hash.update(data: Data(bytes: &n, count: 8))
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @Test func theDigestCoversNamesAndBytesAndNothingElse() throws {
        let files = ["index.html": Self.page, "scene.json": Data(#"{"a":1}"#.utf8), "css/look.css": Data("b{}".utf8)]
        let digest = try SceneAssets.digest(of: Self.folder(files))
        #expect(digest == Self.expected(files))
        #expect(try SceneAssets.digest(of: Self.folder(files)) == digest, "another folder with the same files")
        var hidden = files
        hidden[".DS_Store"] = Data([1, 2])
        #expect(try SceneAssets.digest(of: Self.folder(hidden)) == digest, "names starting with a dot are not the page's")
        var byte = files
        byte["css/look.css"] = Data("b{ }".utf8)
        var renamed = files
        renamed["css/feel.css"] = renamed.removeValue(forKey: "css/look.css")
        var data = files
        data["scene.json"] = Data(#"{"a":2}"#.utf8)
        for changed in [byte, renamed, data] { #expect(try SceneAssets.digest(of: Self.folder(changed)) != digest) }
    }

    @Test func aStoredFolderIsCheckedOnEveryOpen() throws {
        let assets = SceneAssets(root: ScenesFixture.temporary("data").appendingPathComponent(SceneAssets.folderName))
        let source = try Self.folder(["index.html": Self.page, "scene.json": Data("{}".utf8)])
        let digest = try assets.store(source)
        #expect(try assets.check(digest) == assets.folder(digest))
        #expect(try SceneAssets.digest(of: assets.folder(digest)) == digest)
        #expect(try assets.store(source) == digest, "stored once")
        // A changed byte, then a missing folder, each said in words.
        try Data("{\"b\":1}".utf8).write(to: assets.folder(digest).appendingPathComponent("scene.json"))
        #expect(throws: SceneAssetProblem.changed) { try assets.check(digest) }
        #expect(SceneAssetProblem.changed.description == "The scene's files changed since it was made.")
        try FileManager.default.removeItem(at: assets.folder(digest))
        #expect(throws: SceneAssetProblem.missing) { try assets.check(digest) }
        #expect(SceneAssetProblem.missing.description == "The scene's files are not on this Mac.")
        // Storing it again puts it back; a changed copy is replaced by the right one.
        #expect(try assets.store(source) == digest)
        try Data("x".utf8).write(to: assets.folder(digest).appendingPathComponent("extra.txt"))
        #expect(throws: SceneAssetProblem.changed) { try assets.check(digest) }
        #expect(try assets.store(source) == digest)
        #expect(try assets.check(digest) == assets.folder(digest))
        let left = try FileManager.default.contentsOfDirectory(atPath: assets.root.path)
        #expect(left == [digest], "no staging folder is left: \(left)")
    }

    @Test func aFolderThatBreaksTheRulesIsRefused() throws {
        let assets = SceneAssets(root: ScenesFixture.temporary("data"))
        for files in [["scene.json": Data("{}".utf8)], ["index.html": Self.page, "clip.mp4": Data([0])]] {
            #expect { try assets.store(Self.folder(files)) } throws: { error in
                guard case SceneAssetProblem.invalid(let reason) = error else { return false }
                return !reason.isEmpty
            }
        }
    }

    @Test func permissionBelongsToThisMac() throws {
        let root = ScenesFixture.temporary("data")
        let assets = SceneAssets(root: root)
        let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64)
        #expect(!assets.isAllowed(a))
        try assets.allow(a)
        try assets.allow(a)
        #expect(assets.isAllowed(a) && !assets.isAllowed(b))
        #expect(SceneAssets(root: root).isAllowed(a), "kept in app data")
        let list = try JSONSerialization.jsonObject(with: Data(contentsOf: assets.allowList)) as! [String: Any]
        #expect(list["schema"] as? String == "voxclip-scene-allow/1" && list["digests"] as? [String] == [a])
        // A list this VoxClip can't read allows nothing, and a name that is no digest is never allowed.
        try Data(#"{"schema":"voxclip-scene-allow/9","digests":["\#(a)"]}"#.utf8).write(to: assets.allowList)
        #expect(!assets.isAllowed(a))
        try Data(#"{"schema":"voxclip-scene-allow/1","digests":["\#(a)","../x"]}"#.utf8).write(to: assets.allowList)
        #expect(assets.isAllowed(a) && !assets.isAllowed("../x"))
        try Data("not json".utf8).write(to: assets.allowList)
        #expect(!assets.isAllowed(a))
        try assets.allow(b)
        #expect(assets.isAllowed(b) && !assets.isAllowed(a))
    }

    /// What was checked is what is drawn (review 4b, 1): a session reads the folder once, takes the digest of exactly those
    /// bytes and refuses, before any helper starts, when it is not the digest it may draw. Every drawing's session (each
    /// group, a retry, a still, the preview) asks for its key's digest.
    @Test func aSessionDrawsOnlyTheFolderThatWasChecked() async throws {
        let folder = try Self.folder(["index.html": Self.page])
        let checked = try SceneAssets.digest(of: folder)
        try Data(Self.page + Data(" ".utf8)).write(to: folder.appendingPathComponent("index.html"))
        let nowhere = URL(fileURLWithPath: "/nonexistent/voxclip-scene")
        var spec = SceneSpec(folder: folder, width: 1080, height: 1920, frameCount: 30, sceneJSON: Data("{}".utf8), layers: [.front],
                             digest: checked)
        await #expect(throws: SceneError.invalidFolder("it changed since VoxClip checked it.")) {
            _ = try await SceneSession.open(spec, helper: nowhere)
        }
        // Its own digest passes, and only then does the missing helper fail.
        spec.digest = try SceneAssets.digest(of: folder)
        do { _ = try await SceneSession.open(spec, helper: nowhere); Issue.record("a session without a helper") } catch {
            #expect((error as? SceneError) != .invalidFolder("it changed since VoxClip checked it."), "\(error)")
        }
        let key = SceneFrameKey(asset: checked, data: Data("{}".utf8), width: 1080, height: 1920, fps: 30, frameCount: 30, layers: [.front],
                                helper: SceneHelperIdentity(version: "1 (1)", digest: "d"), systemBuild: "x")
        #expect(SceneDrawJob(key: key, folder: folder, frames: [0..<30]).spec.digest == checked)
    }
}
