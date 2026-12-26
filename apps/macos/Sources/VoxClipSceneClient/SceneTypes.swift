import Foundation

/// The three places a scene can draw, bottom to top over VoxClip's own picture (decision 5):
/// the video, then `under` (on top of the video, below `behind`), `behind` (between the video and the cut-out person),
/// then the person, then `front` (over the person).
public enum SceneLayer: String, Sendable, Codable, CaseIterable, Hashable {
    case under, behind, front
}

/// One scene: a folder with `index.html` and its files, and the data the page draws from.
public struct SceneSpec: Sendable {
    /// Folder holding `index.html` and every file the page uses. Symlinks, hidden files and unknown types are refused.
    public var folder: URL
    public var width: Int
    public var height: Int
    public var fps: Double
    public var frameCount: Int
    /// The scene's data (`scene.json`), passed to the page's `init(data)`. Nil: read `scene.json` from the folder.
    /// The file itself is never served to the page, so the page can only get its data through `init`.
    public var sceneJSON: Data?
    /// The layers this session will ask for. Sizes the shared memory (each layer of each frame in flight needs a slot).
    public var layers: [SceneLayer]
    /// Offscreen web views drawing in parallel: 1 for preview, 2 to 4 for export.
    public var views: Int
    /// The folder's digest this drawing may use (`ProjectScene.asset`), or nil for a folder nobody checked yet (the
    /// checker's). The session reads the folder once and refuses, before a helper starts, when those bytes have another.
    public var digest: String?

    public init(folder: URL, width: Int, height: Int, fps: Double = 30, frameCount: Int,
                sceneJSON: Data? = nil, layers: [SceneLayer] = [.behind, .front], views: Int = 1, digest: String? = nil) {
        self.folder = folder; self.width = width; self.height = height; self.fps = fps; self.frameCount = frameCount
        self.sceneJSON = sceneJSON; self.layers = layers; self.views = views; self.digest = digest
    }

    /// The four output sizes VoxClip exports.
    public static let sizes: [(Int, Int)] = [(1080, 1920), (1920, 1080), (1080, 1350), (1080, 1080)]
}

/// Limits for one session. VoxClip may tighten them, never loosen them: every value is clamped to `standard`.
public struct SceneLimits: Sendable, Equatable {
    /// Processor time each view's web process may use until `ready` has resolved and `init(data)` has finished.
    public var ready: Duration
    /// Processor time the page's web process may use for one `seek(frame)`.
    public var seek: Duration
    /// Processor time for one snapshot (WebKit paints the page in software; a pathological page can make that slow).
    public var snapshot: Duration
    /// Processor time the page may use while VoxClip asks it for nothing (between frames, after a preview).
    public var betweenFrames: Duration
    // Every limit counts the page's own processor time, so a busy or swapping Mac doesn't stop a healthy page (at load
    // 30 to 350 on 2026-12-25 wall-clock limits of 1 s and 3 s stopped healthy pages). The snapshot limit is pooled over
    // one frame: 3 s times the number of pictures the frame needs (two per layer). A page that hangs without working, or
    // a view whose web process could not be told apart, is stopped by a clock backstop: 6x ready, 60x seek, 20x snapshot
    // (60 s each at the standard limits).
    package var readyBackstop: Duration { ready * 6 }
    package var seekBackstop: Duration { seek * 60 }
    package var snapshotBackstop: Duration { snapshot * 20 }
    /// A helper that gives no sign of progress on a request for this long is stopped (its own backstops come first).
    package var answerBackstop: Duration = .seconds(300)
    /// Physical footprint of the whole scene: the helper and every WebKit process that draws for it, together.
    public var sceneMemoryBytes: UInt64
    /// Everything in the scene folder together (scene.json included), and the number of files in it.
    public var folderBytes: Int
    public var folderFiles: Int
    /// scene.json on its own, on disk or given in memory.
    public static let dataBytes = 1 << 20

    public static let standard = SceneLimits(ready: .seconds(10), seek: .seconds(1), snapshot: .seconds(3), betweenFrames: .seconds(5),
                                             sceneMemoryBytes: 1536 << 20, folderBytes: 128 << 20, folderFiles: 1000)

    public init(ready: Duration, seek: Duration, snapshot: Duration, betweenFrames: Duration, sceneMemoryBytes: UInt64,
                folderBytes: Int, folderFiles: Int) {
        self.ready = ready; self.seek = seek; self.snapshot = snapshot; self.betweenFrames = betweenFrames
        self.sceneMemoryBytes = sceneMemoryBytes; self.folderBytes = folderBytes; self.folderFiles = folderFiles
    }

    /// The limits actually used: never above `standard`, never zero.
    public var clamped: SceneLimits {
        let s = SceneLimits.standard
        func d(_ v: Duration, _ m: Duration) -> Duration { max(.milliseconds(50), min(v, m)) }
        var c = SceneLimits(ready: d(ready, s.ready), seek: d(seek, s.seek), snapshot: d(snapshot, s.snapshot),
                            betweenFrames: d(betweenFrames, s.betweenFrames),
                            sceneMemoryBytes: max(64 << 20, min(sceneMemoryBytes, s.sceneMemoryBytes)),
                            folderBytes: max(1, min(folderBytes, s.folderBytes)), folderFiles: max(1, min(folderFiles, s.folderFiles)))
        c.answerBackstop = max(.seconds(1), min(answerBackstop, s.answerBackstop))
        return c
    }
}

/// Time spent on one frame request inside the helper.
public struct SceneFrameTiming: Sendable, Equatable {
    public var seekMs: Double
    public var snapshotMs: Double
    public var matteMs: Double
    public var view: Int
    /// Where the pictures' time went (show, check, raw, bitmap), in ms per frame: for measurements.
    package var parts: [String: Double] = [:]
}

/// Everything that can go wrong, in words a person (or Claude) can act on.
public enum SceneError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidFolder(String)
    case invalidData(String)
    case invalidRequest(String)
    case readyTimeout(seconds: Double)
    case seekTimeout(frame: Int, seconds: Double)
    case snapshotTimeout(frame: Int, seconds: Double)
    /// A clock backstop: the page waited without working (or its process could not be watched).
    case stalled(phase: String, frame: Int?, seconds: Double)
    case busyBetweenFrames(seconds: Double)
    case sceneMemory(megabytes: Int, limit: Int)
    case pageError(String)
    case contract(String)
    case pageCrashed
    case helperCrashed(String)
    case helperUnavailable(String)
    case closed

    public var description: String {
        switch self {
        case .invalidFolder(let m): return "The scene folder can't be used: \(m)"
        case .invalidData(let m): return "scene.json can't be used: \(m)"
        case .invalidRequest(let m): return "Invalid request: \(m)"
        case .readyTimeout(let s): return "ready and init(data) used more than \(Self.secs(s)) of processor time. VoxClip stopped the page."
        case .seekTimeout(let f, let s): return "At frame \(f), seek used more than \(Self.secs(s)) of processor time. VoxClip stopped the page."
        case .snapshotTimeout(let f, let s): return "At frame \(f), painting used more than \(Self.secs(s)) of processor time (3 s per picture). VoxClip stopped the page."
        case .stalled(let p, let f, let s):
            let at = f.map { $0 >= 0 ? "At frame \($0), " : "" } ?? ""
            let what = p == "ready" ? "ready and init(data)" : p
            return at + "\(what) did not finish within \(Self.secs(s)) of clock time. The page waits for something that never comes (a promise nothing resolves, a picture that never loads), or the Mac is far too busy. VoxClip stopped it."
        case .busyBetweenFrames(let s): return "The page used more than \(Self.secs(s)) of processor time while VoxClip asked it for nothing (timers, loops or message channels between frames). A scene works only in ready, init and seek. VoxClip stopped it."
        case .sceneMemory(let mb, let lim): return "The scene used \(mb) MB of memory (the helper and its web processes together); the limit is \(lim) MB. VoxClip stopped it."
        case .pageError(let m): return m.hasPrefix("At frame") || m.hasPrefix("In ") ? m : "The page failed: \(m)"
        case .contract(let m): return "The page does not follow the scene contract: \(m)"
        case .pageCrashed: return "The page's web process ended unexpectedly."
        case .helperCrashed(let m): return "The scene helper ended unexpectedly (\(m))."
        case .helperUnavailable(let m): return "The scene helper could not start: \(m)"
        case .closed: return "The scene was closed."
        }
    }

    /// True when the helper was stopped because the page broke a limit (time or memory), as opposed to a crash or a bad request.
    public var isLimit: Bool {
        switch self {
        case .readyTimeout, .seekTimeout, .snapshotTimeout, .stalled, .busyBetweenFrames, .sceneMemory: return true
        default: return false
        }
    }

    private static func secs(_ s: Double) -> String { s >= 10 || s == s.rounded() ? "\(Int(s.rounded())) s" : "\((s * 10).rounded() / 10) s" }
}
