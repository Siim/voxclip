import Foundation
import Testing
import VoxClipCore

/// Scene plan package 5 on the command line: the scene tools answer only with `--scenes`, the one way to turn the switch on
/// outside tests.
@Suite struct SceneCLITests {
    @Test func theGuideNeedsTheSwitch() throws {
        let directory = try cliDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let off = try runCLI(["scene-guide"], directory: directory)
        #expect(off.status != 0)
        #expect(off.stderr.contains("--scenes"))
        #expect(off.stdout.isEmpty)
        let on = try runCLI(["scene-guide", "--scenes"], directory: directory)
        try #require(on.status == 0, "\(on.stderr)")
        #expect(try on.json["guide"] as? String == SceneGuide.text(shared: SharedResources.locate()))
    }
}
