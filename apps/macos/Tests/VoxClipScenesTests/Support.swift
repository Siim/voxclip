import CoreGraphics
import CoreVideo
import Foundation
import Synchronization
import Testing
import VoxClipSceneClient

/// The drawn-frame cache's tests (scene plan package 4b, step 2). The page fixtures are in shared/fixtures/scenes; no
/// SwiftPM resources (architecture.md section 2.2).
enum ScenesFixture {
    /// apps/macos.
    static let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    /// The repository.
    static let repository = packageRoot.deletingLastPathComponent().deletingLastPathComponent()
    /// `shared/`: VOXCLIP_SHARED_DIR, or this checkout's.
    static let shared: URL = {
        if let p = ProcessInfo.processInfo.environment["VOXCLIP_SHARED_DIR"], !p.isEmpty { return URL(fileURLWithPath: p, isDirectory: true) }
        return repository.appendingPathComponent("shared", isDirectory: true)
    }()

    /// Fonts the pages use: they live once, in shared/fonts (AGENTS.md rule 1), and go into a copy of the page.
    static let pageFonts: [String: [String: String]] = [
        "good": ["Anton-Regular.ttf": "anton/Anton-Regular.ttf"],
        "graphics": ["Anton-Regular.ttf": "anton/Anton-Regular.ttf"],
        "story": ["Anton-Regular.ttf": "anton/Anton-Regular.ttf"],
    ]
    private static let copies = Mutex<[String: URL]>([:])
    private static let copyRoot: URL = {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vxs-cache-pages-\(getpid())", isDirectory: true)
        atexit { try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("vxs-cache-pages-\(getpid())")) }
        return root
    }()

    /// A page from shared/fixtures/scenes/pages; a page with fonts is copied once per test process, with its fonts.
    static func page(_ name: String) -> URL {
        let source = shared.appendingPathComponent("fixtures/scenes/pages/\(name)", isDirectory: true)
        guard let fonts = pageFonts[name] else { return source }
        return copies.withLock { made in
            if let copy = made[name] { return copy }
            let fm = FileManager.default, copy = copyRoot.appendingPathComponent(name, isDirectory: true)
            try? fm.removeItem(at: copy)
            try! fm.createDirectory(at: copyRoot, withIntermediateDirectories: true)
            try! fm.copyItem(at: source, to: copy)
            for (inPage, inShared) in fonts {
                try! fm.copyItem(at: shared.appendingPathComponent("fonts/\(inShared)"), to: copy.appendingPathComponent(inPage))
            }
            made[name] = copy
            return copy
        }
    }

    /// The page's own scene.json.
    static func data(_ name: String) throws -> Data { try Data(contentsOf: page(name).appendingPathComponent("scene.json")) }

    /// The helper VoxClip finds (`SceneHelper.locate`): the build folder's copy beside these tests. The pages here
    /// load nothing from the network; the sandboxed copy is VoxClipSceneClientTests' business.
    static func helper() throws -> URL { try SceneHelper.locate() }

    /// A new empty folder, removed when the test process ends.
    static func temporary(_ label: String = "t") -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vxs-cache-\(getpid())", isDirectory: true)
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        _ = cleanup
        return url
    }
    private static let cleanup: Void = {
        atexit { try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("vxs-cache-\(getpid())")) }
    }()

    static func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }
}

/// What the page tests need from this Mac (the same rule as VoxClipSceneClientTests).
enum ScenesHost {
    static let canDrawPages = CGSessionCopyCurrentDictionary() != nil || ProcessInfo.processInfo.environment["VOXCLIP_REQUIRE_SCENE_PAGES"] == "1"
    static let noWindowServer: Comment = "draws pages: needs a login session with a window server (not a plain ssh session)"
}

func buffer(_ width: Int = 1080, _ height: Int = 1920) -> CVPixelBuffer { SceneSession.makeBuffer(width: width, height: height)! }

/// Tightly packed copy of a buffer's bytes.
func packed(_ b: CVPixelBuffer) -> [UInt8] {
    CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b), bpr = CVPixelBufferGetBytesPerRow(b)
    let p = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
    var out = [UInt8](repeating: 0, count: w * h * 4)
    out.withUnsafeMutableBufferPointer { o in for y in 0..<h { memcpy(o.baseAddress! + y * w * 4, p + y * bpr, w * 4) } }
    return out
}

/// Fills `rect` of a buffer with `pixel(x, y)` (B, G, R, A), zero elsewhere.
func fill(_ b: CVPixelBuffer, _ rect: (x: Range<Int>, y: Range<Int>), _ pixel: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)) {
    CVPixelBufferLockBaseAddress(b, []); defer { CVPixelBufferUnlockBaseAddress(b, []) }
    let bpr = CVPixelBufferGetBytesPerRow(b), p = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
    memset(p, 0, bpr * CVPixelBufferGetHeight(b))
    for y in rect.y { for x in rect.x { let v = pixel(x, y), i = y * bpr + x * 4; p[i] = v.0; p[i + 1] = v.1; p[i + 2] = v.2; p[i + 3] = v.3 } }
}

func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

func median(_ values: [Double]) -> Double { let s = values.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
