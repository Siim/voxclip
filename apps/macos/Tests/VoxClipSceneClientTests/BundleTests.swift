import Foundation
import CoreVideo
import Testing
@testable import VoxClipSceneClient

/// The helper inside a built VoxClip.app, found and started the way the app does: `SceneHelper.locate` from the app's
/// own executable, then `SceneSession.open`. It draws the contract's example, so the bundle's signature, identifier and
/// App Sandbox work together. Opt-in: VOXCLIP_SCENE_APP names the app (bundle.sh's output). This uses the shipped
/// helper's own container, ~/Library/Containers/com.voxconvo.voxclip.scene.
@Suite(.serialized, .enabled(if: SceneTestHost.canDrawPages, SceneTestHost.noWindowServer), .timeLimit(.minutes(10)))
struct BundleTests {
    static let app = ProcessInfo.processInfo.environment["VOXCLIP_SCENE_APP"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }

    @Test(.enabled(if: app != nil, "checks a built app; set VOXCLIP_SCENE_APP to bundle.sh's VoxClip.app"))
    func theBundledHelperDrawsTheContractExample() async throws {
        let app = try #require(Self.app)
        let helper = try SceneHelper.locate(runningFrom: app.appendingPathComponent("Contents/MacOS/VoxClip"))
        #expect(helper.resolvingSymlinksInPath().path == app.appendingPathComponent("Contents/Helpers/voxclip-scene").resolvingSymlinksInPath().path)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        p.arguments = ["-d", "--verbose=4", helper.path]
        let pipe = Pipe(); p.standardError = pipe; p.standardOutput = FileHandle.nullDevice
        try p.run(); p.waitUntilExit()
        let signature = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(signature.contains("Identifier=com.voxconvo.voxclip.scene\n"), "\(signature)")

        let s = try await SceneSession.open(SceneSpec(folder: Fixture.page("minimal"), width: 1080, height: 1920, fps: 30, frameCount: 150),
                                            helper: helper)
        #expect(s.isSandboxed)
        let behind = makeBuffer(), front = makeBuffer()
        try await s.render(frame: 60, layers: [.behind, .front], into: [behind, front])     // 2 s: the "11 MONTHS" beat shows
        let drawn = bytes(behind).enumerated().filter { $0.offset % 4 == 3 && $0.element > 0 }.count
        #expect(drawn > 10_000, "\(drawn) pixels drawn in behind")
        #expect(!bytes(front).contains { $0 != 0 })
        try await s.render(frame: 140, layers: [.behind, .front], into: [behind, front])    // 4.7 s: after the beat
        #expect(!bytes(behind).contains { $0 != 0 })
        await s.close()
        #expect(!alive(s.helperPID))
    }
}
