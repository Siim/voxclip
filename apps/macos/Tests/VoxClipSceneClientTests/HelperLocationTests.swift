import Foundation
import Testing
@testable import VoxClipSceneClient

/// Where the helper is found: in an app, only Contents/Helpers; outside one, the build folder. Never PATH, never a crash.
@Suite struct HelperLocationTests {
    /// An executable file at `rel` in the scratch folder.
    func tool(_ s: Scratch, _ rel: String) -> URL {
        s.write(rel, "#!/bin/sh\n")
        let u = s.url.appendingPathComponent(rel)
        chmod(u.path, 0o755)
        return u
    }
    /// The same file, whatever the temporary folder's symbolic links (/var is /private/var).
    func same(_ a: URL, _ b: URL) -> Bool { a.resolvingSymlinksInPath().path == b.resolvingSymlinksInPath().path }
    func message(_ body: () throws -> URL) -> String? {
        do { _ = try body(); return nil } catch let e as SceneError { return e.description } catch { return "other: \(error)" }
    }

    @Test func theAppAndItsCommandLineToolUseContentsHelpers() throws {
        let s = Scratch()
        let helper = tool(s, "VoxClip.app/Contents/Helpers/voxclip-scene")
        _ = tool(s, "VoxClip.app/Contents/MacOS/voxclip-scene")       // a stray copy beside the app is never used
        for exe in ["VoxClip", "voxclip-cli"] {
            let image = tool(s, "VoxClip.app/Contents/MacOS/\(exe)")
            #expect(same(try SceneHelper.locate(runningFrom: image), helper))
        }
        // A command-line tool linked from elsewhere (a PATH folder) still uses the helper of the app it belongs to.
        try FileManager.default.createDirectory(at: s.url.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: s.url.appendingPathComponent("bin/voxclip-cli"),
                                                   withDestinationURL: s.url.appendingPathComponent("VoxClip.app/Contents/MacOS/voxclip-cli"))
        _ = tool(s, "bin/voxclip-scene")
        let linked = try SceneHelper.locate(runningFrom: s.url.appendingPathComponent("bin/voxclip-cli"))
        #expect(same(linked, helper))
    }

    @Test func anAppWithoutItsHelperGetsOnePlainErrorAndNoFallback() {
        let s = Scratch()
        let image = tool(s, "VoxClip.app/Contents/MacOS/VoxClip")
        _ = tool(s, "VoxClip.app/Contents/MacOS/voxclip-scene")
        _ = tool(s, "voxclip-scene")
        let m = message { try SceneHelper.locate(runningFrom: image) }
        #expect(m == "The scene helper could not start: it is missing from this copy of VoxClip (Contents/Helpers/voxclip-scene). Reinstall VoxClip.")
    }

    @Test func aBuildFolderAndItsTestBundlesUseTheBuildFoldersCopy() throws {
        let s = Scratch()
        let helper = tool(s, "debug/voxclip-scene")
        #expect(same(try SceneHelper.locate(runningFrom: tool(s, "debug/VoxClip")), helper))
        #expect(same(try SceneHelper.locate(runningFrom: tool(s, "debug/VoxClipSceneClientTests.xctest/Contents/MacOS/VoxClipSceneClientTests")), helper))
        #expect(same(try SceneHelper.locate(runningFrom: tool(s, "debug/VoxClipPackageTests.xctest/Contents/MacOS/VoxClipPackageTests")), helper))
    }

    /// Missing, a folder of that name, or a file that can't run: the same kind of error, never a crash.
    @Test func whatIsNotARunnableHelperIsRefused() throws {
        let s = Scratch()
        let image = tool(s, "debug/VoxClip")
        let missing = message { try SceneHelper.locate(runningFrom: image) }
        #expect(missing?.hasPrefix("The scene helper could not start: there is no voxclip-scene in the build folder") == true, "\(missing ?? "found")")
        try FileManager.default.createDirectory(at: s.url.appendingPathComponent("debug/voxclip-scene"), withIntermediateDirectories: true)
        #expect(message { try SceneHelper.locate(runningFrom: image) } == missing)
        try FileManager.default.removeItem(at: s.url.appendingPathComponent("debug/voxclip-scene"))
        s.write("debug/voxclip-scene", "not executable")
        #expect(message { try SceneHelper.locate(runningFrom: image) } == missing)
    }

    /// In this test process: the build folder's helper, the one the integration tests sign and start.
    @Test func theTestsFindTheBuiltHelper() throws {
        let image = try #require(SceneHelper.runningImage())
        #expect(image.path.contains(".xctest/Contents/MacOS/"), "\(image.path)")
        let place = SceneHelper.expectedPlace(runningFrom: image)
        #expect(!place.inApp && place.url.lastPathComponent == "voxclip-scene")
        if ProcessInfo.processInfo.environment["VOXCLIP_SCENE_HELPER"] == nil {
            #expect(same(Fixture.plainHelper, place.url))
        }
    }
}
