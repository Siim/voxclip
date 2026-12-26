import Foundation
import Darwin

// The helper protocol: length-prefixed JSON over two pipes. Pixels and the scene's files never go through the pipes;
// they live in two shared-memory regions handed to the helper at start (see SharedRegion).
//
// File descriptors in the helper (fixed, everything else is closed at spawn):
//   3: requests from the client (read). End of file means the client is gone: the helper exits at once.
//   4: replies to the client (write).
//   5: frame slots, shared memory, read-write.
//   6: the scene's files (asset pack), shared memory, mapped read-only.
package enum HelperFD {
    package static let requests: Int32 = 3
    package static let replies: Int32 = 4
    package static let frames: Int32 = 5
    package static let assets: Int32 = 6
}

/// How a frame request captures the page.
package enum Capture: Codable, Sendable, Equatable {
    /// One slot per layer, premultiplied BGRA with alpha (each layer painted over black and over white).
    case layers([SceneLayer])
    /// All layers at once over an opaque background colour, one slot; with `againAfterMs` a second capture after a pause
    /// goes into a second slot (the checker uses it to find pages that keep drawing after `seek` resolved).
    case flat(background: String, againAfterMs: Int?)
    /// Every layer root hidden, over black and over white, one slot: whatever has alpha is paint outside the layers.
    case strays

    package var slotCount: Int {
        switch self {
        case .layers(let l): return l.count
        case .flat(_, let again): return again == nil ? 1 : 2
        case .strays: return 1
        }
    }

    /// Snapshots taken for one frame (each matted layer needs two).
    package var pictures: Int {
        switch self {
        case .layers(let l): return 2 * l.count
        case .flat(_, let again): return again == nil ? 1 : 2
        case .strays: return 2
        }
    }

    /// Layers non-empty and without repeats; a background is #rgb, #rrggbb or transparent.
    package var isWellFormed: Bool {
        switch self {
        case .layers(let l): return !l.isEmpty && Set(l).count == l.count
        case .strays: return true
        case .flat(let bg, let again):
            let hex = bg.hasPrefix("#") && (bg.count == 4 || bg.count == 7) && bg.dropFirst().allSatisfy(\.isHexDigit)
            return (hex || bg == "transparent") && (again ?? 0) >= 0 && (again ?? 0) <= 2000
        }
    }
}

package struct OpenRequest: Codable, Sendable {
    package var width: Int
    package var height: Int
    package var fps: Double
    package var frameCount: Int
    package var views: Int
    package var slotBytes: Int
    package var slotCount: Int
    package var sceneJSON: String
    package var host: String
    package var check: Bool
    package var readyMs: Int
    /// Wall-clock backstops for a page that hangs without working (10x the processor-time limits the client enforces).
    package var seekMs: Int
    package var snapshotMs: Int
}

package struct FrameRequest: Codable, Sendable {
    package var id: UInt64
    package var frame: Int
    package var capture: Capture
    package var slots: [Int]
    /// Nil: the first free view. The checker pins a view to compare two of them.
    package var view: Int?
    /// Part of an export: the helper holds off idle system sleep while one runs.
    package var export: Bool = false
}

package struct ProbeRequest: Codable, Sendable {
    package var id: UInt64
    package var view: Int
    package var frame: Int
}

package struct ReloadRequest: Codable, Sendable {
    package var id: UInt64
    package var view: Int
    package var sceneJSON: String
}

package struct BurnRequest: Codable, Sendable {
    package var id: UInt64
    package var view: Int
    package var ms: Int
}

package enum ClientMessage: Codable, Sendable {
    case open(OpenRequest)
    case frame(FrameRequest)
    case cancel(UInt64)
    case probe(ProbeRequest)
    case reload(ReloadRequest)
    case burn(BurnRequest)
    case quit
    /// Test builds only: the helper aborts, as if it crashed.
    case testCrash
}

package enum FailureKind: String, Codable, Sendable {
    case readyTimeout, seekTimeout, snapshotTimeout, stalled, pageError, contract, pageCrashed, badRequest, internalError
}

package struct Failure: Codable, Sendable {
    package var id: UInt64?
    package var kind: FailureKind
    package var message: String
    package var frame: Int?
    package var seconds: Double?
    /// ready, seek, paint or measure.
    package var phase: String?

    package init(id: UInt64? = nil, kind: FailureKind, message: String, frame: Int? = nil, seconds: Double? = nil, phase: String? = nil) {
        self.id = id; self.kind = kind; self.message = message; self.frame = frame; self.seconds = seconds; self.phase = phase
    }

    /// "At frame 64, in seek: " where known.
    package var place: String {
        let p = phase.map { "in \($0 == "ready" ? "ready and init" : $0)" }
        switch (frame, p) {
        case let (f?, p?) where f >= 0: return "At frame \(f), \(p): "
        case let (f?, nil) where f >= 0: return "At frame \(f): "
        case let (_, p?): return "I" + p.dropFirst() + ": "
        default: return ""
        }
    }

    package var sceneError: SceneError {
        switch kind {
        case .readyTimeout: return .readyTimeout(seconds: seconds ?? 0)
        case .seekTimeout: return .seekTimeout(frame: frame ?? -1, seconds: seconds ?? 0)
        case .snapshotTimeout: return .snapshotTimeout(frame: frame ?? -1, seconds: seconds ?? 0)
        case .stalled: return .stalled(phase: phase ?? "?", frame: frame, seconds: seconds ?? 0)
        case .pageError: return .pageError(place + message)
        case .contract: return .contract(place + message)
        case .pageCrashed: return .pageCrashed
        case .badRequest: return .invalidRequest(message)
        case .internalError: return .helperCrashed(message)
        }
    }

    /// A failure after which the page can't be trusted to go on: the client ends the helper.
    package var isFatal: Bool { kind != .badRequest }
}

package struct Opened: Codable, Sendable {
    package var views: Int
    package var readyMs: Double
    package var scale: Double
    package var sandboxed: Bool
    package var locks: [String]
    package init(views: Int, readyMs: Double, scale: Double, sandboxed: Bool, locks: [String]) {
        self.views = views; self.readyMs = readyMs; self.scale = scale; self.sandboxed = sandboxed; self.locks = locks
    }
}

package struct FrameDone: Codable, Sendable {
    package var id: UInt64
    package var view: Int
    package var seekMs: Double
    package var snapshotMs: Double
    package var matteMs: Double
    /// Where the pictures' time went, in ms per frame: show, check (the style check inside show), raw (WebKit's
    /// snapshot), bitmap (turning it into bytes).
    package var parts: [String: Double]?
    package init(id: UInt64, view: Int, seekMs: Double, snapshotMs: Double, matteMs: Double, parts: [String: Double]? = nil) {
        self.id = id; self.view = view; self.seekMs = seekMs; self.snapshotMs = snapshotMs; self.matteMs = matteMs; self.parts = parts
    }
}

package struct ProbeResult: Codable, Sendable {
    package var id: UInt64
    package var json: String
    package init(id: UInt64, json: String) { self.id = id; self.json = json }
}

/// A view starts the `seek` or the `paint` of a request. The client charges the view's web process for the processor
/// time it uses from here on; that, not the wall clock, is what the seek and paint limits count.
package struct Began: Codable, Sendable {
    package var id: UInt64
    package var view: Int
    package var phase: String
    package var frame: Int
    package init(id: UInt64, view: Int, phase: String, frame: Int) { self.id = id; self.view = view; self.phase = phase; self.frame = frame }
}

package struct Done: Codable, Sendable {
    package var id: UInt64
    package var ms: Double
    package init(id: UInt64, ms: Double) { self.id = id; self.ms = ms }
}

package enum HelperMessage: Codable, Sendable {
    /// Every view has loaded the page (its WebKit processes exist); `ready` and `init` still run.
    case loaded
    case opened(Opened)
    case began(Began)
    case frameDone(FrameDone)
    case cancelled(UInt64)
    case failed(Failure)
    case probeResult(ProbeResult)
    case reloaded(Done)
    case burned(Done)
}

/// Writes and reads one message: 4-byte little-endian length, then JSON.
package enum WireIO {
    package static let maxMessage = 64 << 20

    package static func encode<T: Encodable>(_ value: T) throws -> [UInt8] {
        let body = try JSONEncoder().encode(value)
        var n = UInt32(body.count).littleEndian
        var out = [UInt8](repeating: 0, count: 4)
        withUnsafeBytes(of: &n) { out.replaceSubrange(0..<4, with: $0) }
        out.append(contentsOf: body)
        return out
    }

    /// Blocking write of the whole buffer. False when the other end is gone.
    package static func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var off = 0
        while off < bytes.count {
            let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + off, bytes.count - off) }
            if n < 0 { if errno == EINTR { continue }; return false }
            if n == 0 { return false }
            off += n
        }
        return true
    }

    private static func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: count)
        var off = 0
        while off < count {
            let n = buf.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + off, count - off) }
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { return nil }
            off += n
        }
        return buf
    }

    /// Blocking read of one message body. Nil at end of file or on a malformed length.
    package static func readMessage(_ fd: Int32) -> [UInt8]? {
        guard let head = readExactly(fd, 4) else { return nil }
        let n = Int(UInt32(head[0]) | UInt32(head[1]) << 8 | UInt32(head[2]) << 16 | UInt32(head[3]) << 24)
        guard n > 0, n <= maxMessage else { return nil }
        return readExactly(fd, n)
    }

    package static func decode<T: Decodable>(_ type: T.Type, _ bytes: [UInt8]) throws -> T {
        try JSONDecoder().decode(type, from: Data(bytes))
    }
}
