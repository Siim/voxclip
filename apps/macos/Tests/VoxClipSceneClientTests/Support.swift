import Foundation
import CoreGraphics
import CoreVideo
import Testing
import Synchronization
@testable import VoxClipSceneClient

enum Fixture {
    /// apps/macos.
    static let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    /// `shared/`: VOXCLIP_SHARED_DIR, or this checkout's.
    static let shared: URL = {
        if let p = ProcessInfo.processInfo.environment["VOXCLIP_SHARED_DIR"], !p.isEmpty { return URL(fileURLWithPath: p, isDirectory: true) }
        return packageRoot.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("shared", isDirectory: true)
    }()
    /// The signing identifier of the tests' copies of the helper, so they never use the shipped helper's container.
    static let testIdentifier = "com.voxconvo.voxclip.scene-test"
    /// The tool that signs those copies the way bundle.sh signs the shipped helper.
    static let signTool = packageRoot.appendingPathComponent("scripts/sign-scene-helper.sh")

    /// Fonts the pages use. They live once, in shared/fonts (AGENTS.md rule 1), and go into a copy of the page.
    static let pageFonts: [String: [String: String]] = [
        "good": ["Anton-Regular.ttf": "anton/Anton-Regular.ttf"],
        "stamp": ["Anton-Regular.ttf": "anton/Anton-Regular.ttf"],
    ]
    /// The proof's busy page (`graphics`) is not in the repository: it is built from the owner's own recording (its words,
    /// face tracks and pictures). The tests that draw it run when VOXCLIP_SCENE_GRAPHICS_PAGE names a copy of it.
    static let graphicsPage = ProcessInfo.processInfo.environment["VOXCLIP_SCENE_GRAPHICS_PAGE"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
    static let hasGraphicsPage = graphicsPage.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("index.html").path) } ?? false
    static let noGraphicsPage: Comment = "draws the graphics page, which stays outside the repository; set VOXCLIP_SCENE_GRAPHICS_PAGE to a copy of it"
    private static let pageCopies = Mutex<[String: URL]>([:])
    private static let pageCopyRoot: URL = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vxs-pages-\(getpid())", isDirectory: true)
        atexit { try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("vxs-pages-\(getpid())")) }
        return root
    }()

    /// A page from shared/fixtures/scenes/pages. A page with fonts is copied once per test process, with its fonts.
    static func page(_ name: String) -> URL {
        if name == "graphics", let graphicsPage { return graphicsPage }
        let source = shared.appendingPathComponent("fixtures/scenes/pages/\(name)", isDirectory: true)
        guard let fonts = pageFonts[name] else { return source }
        return pageCopies.withLock { copies in
            if let made = copies[name] { return made }
            let fm = FileManager.default, copy = pageCopyRoot.appendingPathComponent(name, isDirectory: true)
            try? fm.removeItem(at: copy)
            try! fm.createDirectory(at: pageCopyRoot, withIntermediateDirectories: true)
            try! fm.copyItem(at: source, to: copy)
            for (inPage, inShared) in fonts {
                try! fm.copyItem(at: shared.appendingPathComponent("fonts/\(inShared)"), to: copy.appendingPathComponent(inPage))
            }
            copies[name] = copy
            return copy
        }
    }

    /// The helper built by `swift build`, found the way VoxClip finds it (`SceneHelper.locate`): the build folder's copy.
    /// Debug builds have the test-only switches. VOXCLIP_SCENE_HELPER names another helper.
    static var plainHelper: URL {
        if let p = ProcessInfo.processInfo.environment["VOXCLIP_SCENE_HELPER"] { return URL(fileURLWithPath: p) }
        return (try? SceneHelper.locate()) ?? buildFolder.appendingPathComponent(SceneHelper.fileName)
    }
    /// The build folder these tests were built into (beside their test bundle).
    static var buildFolder: URL {
        SceneHelper.expectedPlace(runningFrom: SceneHelper.runningImage() ?? packageRoot.appendingPathComponent(".build/debug/x")).url
            .deletingLastPathComponent()
    }

    /// The same helper, ad-hoc signed with the App Sandbox entitlement and network.client (scripts/sign-scene-helper.sh),
    /// the way bundle.sh signs it. Built on first use. Integration tests use this one unless VOXCLIP_SCENE_UNSANDBOXED=1.
    static let sandboxedHelper: URL = {
        let src = plainHelper
        let dir = buildFolder.appendingPathComponent("scene-test-sandboxed")
        let dst = dir.appendingPathComponent("voxclip-scene")
        let fm = FileManager.default
        let srcDate = (try? fm.attributesOfItem(atPath: src.path)[.modificationDate] as? Date) ?? .distantPast
        let dstDate = (try? fm.attributesOfItem(atPath: dst.path)[.modificationDate] as? Date) ?? .distantPast
        if dstDate < srcDate {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = [signTool.path, src.path, dst.path, testIdentifier]
            p.standardOutput = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
        }
        return dst
    }()

    static var helper: URL {
        ProcessInfo.processInfo.environment["VOXCLIP_SCENE_UNSANDBOXED"] == "1" ? plainHelper : sandboxedHelper
    }

    static func json(_ obj: Any) -> Data { try! JSONSerialization.data(withJSONObject: obj) }
}

/// What the page tests need from this Mac.
enum SceneTestHost {
    /// The helper's NSApplication and WebKit's views need a login session with a window server.
    static let hasWindowServer = CGSessionCopyCurrentDictionary() != nil
    /// CI sets VOXCLIP_REQUIRE_SCENE_PAGES=1: without a window server the page tests then run and fail instead of skipping.
    static let canDrawPages = hasWindowServer || ProcessInfo.processInfo.environment["VOXCLIP_REQUIRE_SCENE_PAGES"] == "1"
    static let noWindowServer: Comment = "draws pages: needs a login session with a window server (not a plain ssh session)"
    /// The long runs (5,000 frames, a 40 s nap) run only on request.
    static let longTests = ProcessInfo.processInfo.environment["VOXCLIP_SCENE_LONG_TESTS"] == "1"
}

func makeBuffer(_ w: Int = 1080, _ h: Int = 1920) -> CVPixelBuffer { SceneSession.makeBuffer(width: w, height: h)! }

/// B, G, R, A at (x, y).
func pixel(_ b: CVPixelBuffer, _ x: Int, _ y: Int) -> [Int] {
    CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let p = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
    let i = y * CVPixelBufferGetBytesPerRow(b) + x * 4
    return [Int(p[i]), Int(p[i + 1]), Int(p[i + 2]), Int(p[i + 3])]
}

/// Tightly packed copy of a buffer's bytes.
func bytes(_ b: CVPixelBuffer) -> [UInt8] {
    CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), bpr = CVPixelBufferGetBytesPerRow(b)
    let p = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
    var out = [UInt8](repeating: 0, count: w * h * 4)
    for y in 0..<h { for i in 0..<(w * 4) { out[y * w * 4 + i] = p[y * bpr + i] } }
    return out
}

/// The 12-bit number the stamp and slow pages draw as white squares in row `y` (bit i at x = 80 + 80 i).
func stampValue(_ b: CVPixelBuffer, row y: Int) -> Int {
    var v = 0
    for i in 0..<12 where pixel(b, 80 + i * 80, y)[1] > 128 { v |= 1 << i }
    return v
}

/// Whether a process number we started has ended. Signal 0 only checks; it never signals.
func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

func waitUntil(_ seconds: Double, _ cond: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if cond() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
    return cond()
}
