// scene-test-parent: stands in for VoxClip in LimitTests.helperEndsWithItsParent. It opens one scene, prints the
// helper's pid, and waits until the test kills it by its own number; the helper must end with it.
// usage: scene-test-parent hold <helper> <page>
import Foundation
import VoxClipSceneClient

let args = CommandLine.arguments
guard args.count == 4, args[1] == "hold" else {
    FileHandle.standardError.write(Data("usage: scene-test-parent hold <helper> <page>\n".utf8))
    exit(64)
}
let s = try await SceneSession.open(SceneSpec(folder: URL(fileURLWithPath: args[3]), width: 1080, height: 1920, frameCount: 844,
                                              layers: [.front], views: 1),
                                    helper: URL(fileURLWithPath: args[2]), limits: .standard, check: false, extraArguments: [])
print("HELPER \(s.helperPID) \(s.watchedProcesses.map(String.init).joined(separator: ","))")
fflush(stdout)
while true { try await Task.sleep(for: .seconds(1)); _ = s.spec }
