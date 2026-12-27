import Compression
import CryptoKit
import CoreVideo
import Foundation
import Synchronization
import VoxClipCore
import VoxClipSceneClient

/// One layer of one drawn frame as the cache holds it: nothing, or the smallest rectangle holding every non-zero byte,
/// premultiplied BGRA sRGB code values, rows top down, `width * 4` bytes each.
public enum SceneStoredFrame: Sendable, Equatable {
    case empty
    case pixels(x: Int, y: Int, width: Int, height: Int, bytes: Data)
}

/// What reading one frame of the cache found.
public enum SceneFrameRead: Sendable, Equatable {
    case frame(SceneStoredFrame)
    /// Its chunk is not drawn.
    case notDrawn
    /// Its chunk was there but is not what was asked for, or damaged: it is removed, to be drawn again.
    case damaged

    /// The frame, or nil when there is none to show.
    public var stored: SceneStoredFrame? { if case .frame(let frame) = self { frame } else { nil } }
}

/// The drawn frames of scenes (scene plan package 4b, decision 1): lossless and premultiplied, one file per 30 frames and
/// layer, always written whole and never changed, like the person masks. Under `<cache>/scenes/<key>/`, where the key
/// holds everything that changes a pixel (`SceneFrameKey`). Preview, stills and export only read it.
///
/// Thread safety: reads may come from any thread (the compositor's queue among them) while chunks are written; a chunk
/// appears only by an atomic link of a finished file. Eviction never removes a key that is `retain`ed: the leases are the
/// folder's `CacheKeyRegistry`, shared by every store of `Cache/scenes` in the process, as the recordings' entries are.
public final class SceneFrameStore: Sendable {
    public static let framesPerFile = 30
    public static let folderName = "scenes"
    /// The default size limit of the drawn frames, apart from the recordings' cache.
    public static let defaultLimitBytes: Int64 = 4 << 30

    public enum Codec: UInt16, Sendable, CaseIterable {
        case lz4 = 1, lzfse = 2
        var algorithm: compression_algorithm { self == .lz4 ? COMPRESSION_LZ4 : COMPRESSION_LZFSE }
    }

    public let root: URL
    public let codec: Codec
    /// Writes a finished chunk's bytes to a new file (tests: a write that fails half way).
    let writeFile: @Sendable (Data, URL) throws -> Void
    private let state = Mutex(State())
    private struct State {
        /// The most recently read chunk files, mapped.
        var open: [String: Data] = [:]
        var order: [String] = []
        var touched: [String: Date] = [:]
    }
    static let openFiles = 8

    /// LZFSE by default: on the `graphics` test page it read a 1080x1920 layer faster than LZ4 (smaller files to map
    /// and fewer bytes to touch) and took 42 % of the room (doc/spec/scenes.md section 18).
    public convenience init(cache: URL, codec: Codec = .lzfse) { self.init(cache: cache, codec: codec, writeFile: { try $0.write(to: $1) }) }
    init(cache: URL, codec: Codec, writeFile: @escaping @Sendable (Data, URL) throws -> Void) {
        root = cache.appendingPathComponent(Self.folderName, isDirectory: true)
        self.codec = codec; self.writeFile = writeFile
    }
    public convenience init(locations: DataLocations, codec: Codec = .lzfse) { self.init(cache: locations.cache, codec: codec) }

    public func folder(_ key: String) -> URL { root.appendingPathComponent(key, isDirectory: true) }
    static func fileName(_ layer: SceneLayer, chunk: Int) -> String { "\(layer.rawValue)-\(chunk).vxsf" }
    public func file(_ key: String, _ layer: SceneLayer, chunk: Int) -> URL { folder(key).appendingPathComponent(Self.fileName(layer, chunk: chunk)) }

    // MARK: In use

    /// The keys in use in this folder, shared with every other store of it in the process.
    public var keysInUse: CacheKeyRegistry { CacheKeyRegistry.shared(cache: root) }

    /// Keeps `key` from eviction until the lease is released or dropped (a preview, a still or an export needs it). While
    /// eviction is removing the key this waits until that is done, so the holder finds it whole or gone (review 4b, 14).
    public func lease(_ key: String) async -> CacheKeyLease {
        let lease = await keysInUse.lease(key)
        touch(key)
        return lease
    }
    public func isRetained(_ key: String) -> Bool { keysInUse.isLeased(key) }

    /// Marks `key` as used now (its folder's modification time), at most once a minute.
    public func touch(_ key: String, now: Date = Date()) {
        let due = state.withLock { s -> Bool in
            if let last = s.touched[key], now.timeIntervalSince(last) < 60 { return false }
            s.touched[key] = now; return true
        }
        if due { try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: folder(key).path) }
    }

    // MARK: Reading

    public func hasChunk(_ key: String, _ layer: SceneLayer, chunk: Int) -> Bool {
        FileManager.default.fileExists(atPath: file(key, layer, chunk: chunk).path)
    }

    /// Frame `frame` (of the key's group, 0 first) of `layer`. A file that is not the chunk asked for (its frames, size and
    /// layer, review 4b, 13), or damaged, is removed, to be drawn again.
    public func frame(_ key: SceneFrameKey, _ layer: SceneLayer, _ frame: Int) -> SceneFrameRead {
        guard frame >= 0, frame < key.frameCount else { return .notDrawn }
        let chunk = frame / Self.framesPerFile, url = file(key.value, layer, chunk: chunk)
        guard let data = mapped(url) else { return .notDrawn }
        do { return .frame(try SceneFrameChunk.read(data, frame: frame, expected: Self.expected(key, layer, chunk: chunk))) }
        catch {
            remove(url)
            return .damaged
        }
    }

    /// The frame drawn into `buffer` (32BGRA of the chunk's size): zero outside its rectangle. False when not drawn.
    @discardableResult
    public func decode(_ key: SceneFrameKey, _ layer: SceneLayer, _ frame: Int, into buffer: CVPixelBuffer) -> Bool {
        guard let stored = self.frame(key, layer, frame).stored else { return false }
        return SceneFrameChunk.draw(stored, into: buffer)
    }

    /// The file, mapped (each frame is checked when it is read).
    private func mapped(_ url: URL) -> Data? {
        let path = url.path
        if let data = state.withLock({ $0.open[path] }) { return data }
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped) else { return nil }
        state.withLock { s in
            s.open[path] = data; s.order.removeAll { $0 == path }; s.order.append(path)
            while s.order.count > Self.openFiles { s.open.removeValue(forKey: s.order.removeFirst()) }
        }
        return data
    }

    private func remove(_ url: URL) {
        state.withLock { s in s.open.removeValue(forKey: url.path); s.order.removeAll { $0 == url.path } }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: Writing

    /// What chunk `chunk` of `key`'s `layer` must say it is.
    static func expected(_ key: SceneFrameKey, _ layer: SceneLayer, chunk: Int) -> SceneFrameChunk.Expected {
        let first = chunk * framesPerFile
        return .init(first: first, count: min(framesPerFile, key.frameCount - first), width: key.width, height: key.height, layer: layer)
    }

    /// Writes one chunk whole: `encoded` are the chunk's frames in order, every frame of it (30, fewer only at the group's
    /// end; frames not drawn are `.empty`). Replaces nothing: a chunk that exists already stays as it is. A write that
    /// fails leaves no file.
    public func write(_ key: SceneFrameKey, _ layer: SceneLayer, chunk: Int, encoded: [SceneFrameChunk.Encoded]) throws {
        let expected = Self.expected(key, layer, chunk: chunk)
        guard chunk >= 0, expected.count > 0, encoded.count == expected.count else {
            throw VoxClipError.exportFailed("A chunk of drawn graphics has \(encoded.count) frames, not \(max(0, expected.count)).")
        }
        let url = file(key.value, layer, chunk: chunk)
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path) { return }
        do {
            try manager.createDirectory(at: folder(key.value), withIntermediateDirectories: true)
            let data = SceneFrameChunk.file(expected, codec: codec, frames: encoded)
            let temporary = folder(key.value).appendingPathComponent(".\(UUID().uuidString).partial")
            defer { try? manager.removeItem(at: temporary) }
            try writeFile(data, temporary)
            // link(2) fails when the name exists, so a chunk is never changed once it is there.
            if link(temporary.path, url.path) != 0 && errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch let error where ExportSafety.isOutOfSpace(error) {
            // A full disk names the cache's folder, so the export says which disk to free, not the export's (package 6c).
            throw VoxClipError.diskFull(root.deletingLastPathComponent().path)
        }
    }

    /// Encodes one layer of one drawn frame.
    public func encode(_ buffer: CVPixelBuffer) throws -> SceneFrameChunk.Encoded { try SceneFrameChunk.encode(buffer, codec: codec) }

    // MARK: Eviction

    /// Bytes of every key's files.
    public func bytes() -> Int64 { keys().reduce(0) { $0 + Self.size(folder($1)) } }

    /// The keys with drawn frames, least recently used first.
    public func keys() -> [String] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey])) ?? []
        var dated: [(key: String, used: Date)] = []
        for url in urls where url.lastPathComponent.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil {
            let used: Date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            dated.append((url.lastPathComponent, used))
        }
        dated.sort { $0.used == $1.used ? $0.key < $1.key : $0.used < $1.used }
        return dated.map(\.key)
    }

    /// Removes whole keys, least recently used first, until the drawn frames fit `limitBytes`; never a retained key, and
    /// a lease asked for while its key is being removed waits until it is gone (`CacheKeyRegistry`). Passes take turns.
    /// Returns the keys removed. Leftover temporaries older than an hour go too.
    @discardableResult
    public func evict(limitBytes: Int64 = SceneFrameStore.defaultLimitBytes) async -> [String] {
        let registry = keysInUse
        await registry.beginEviction()
        defer { registry.endEviction() }
        let keys = keys()
        let sizes = Dictionary(uniqueKeysWithValues: keys.map { ($0, Self.size(folder($0))) })
        var total = sizes.values.reduce(0, +), removed: [String] = []
        for key in keys {
            removeStaleTemporaries(key)
            guard total > max(0, limitBytes), registry.claim(key, unless: []) else { continue }
            defer { registry.endClaim() }
            let prefix = folder(key).path + "/"
            if (try? FileManager.default.removeItem(at: folder(key))) != nil {
                total -= sizes[key] ?? 0; removed.append(key)
                state.withLock { s in
                    for path in s.open.keys where path.hasPrefix(prefix) { s.open.removeValue(forKey: path) }
                    s.order.removeAll { $0.hasPrefix(prefix) }
                }
            }
        }
        return removed
    }

    private func removeStaleTemporaries(_ key: String, now: Date = Date()) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder(key), includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files where file.lastPathComponent.hasSuffix(".partial") {
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if now.timeIntervalSince(date) > 3600 { try? FileManager.default.removeItem(at: file) }
        }
    }

    static func size(_ directory: URL) -> Int64 {
        guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in files {
            if let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true { total += Int64(values.fileSize ?? 0) }
        }
        return total
    }
}

/// The chunk file: a header, one entry per frame, then the payloads.
///
///     "VXSF", version u16 = 2, codec u16, width u32, height u32, first frame u32, count u32, layer u32, header tag 8 bytes
///     count × { x u16, y u16, width u16, height u16, offset u64, length u32, flags u32, tag 8 bytes }   (flags bit 0: stored raw)
///     payloads: the rectangle's rows, compressed
///
/// All little endian. The layer is its place in `SceneLayer.allCases`. An empty frame has width 0. The header's tag is
/// the first 8 bytes of the SHA-256 of the 28 bytes before it; a frame's tag the first 8 bytes of the SHA-256 of its
/// entry's first 24 bytes and its payload. Both are checked on every read, and the header must say the chunk asked for
/// (`Expected`): a damaged or misplaced frame is never shown, and a read costs only what it reads (a whole-file check
/// made the first read of a 46 MB `under` chunk take about 100 ms).
public enum SceneFrameChunk {
    static let magic: [UInt8] = Array("VXSF".utf8)
    static let version = 2
    static let headerBytes = 36, entryBytes = 32, tagBytes = 8

    /// What a chunk must say it is: its first frame and count in the group, the size it was drawn at, and its layer.
    public struct Expected: Sendable, Equatable {
        public let first: Int, count: Int, width: Int, height: Int
        public let layer: SceneLayer
    }
    static func code(_ layer: SceneLayer) -> Int { SceneLayer.allCases.firstIndex(of: layer)! }

    public struct Encoded: Sendable, Equatable {
        public let x: Int, y: Int, width: Int, height: Int
        public let payload: Data
        public let raw: Bool
        public static let empty = Encoded(x: 0, y: 0, width: 0, height: 0, payload: Data(), raw: true)
    }

    struct Damaged: Error {}

    /// The smallest rectangle holding every non-zero byte of a 32BGRA buffer, its rows packed: what the cache keeps,
    /// before packing.
    static func stored(_ buffer: CVPixelBuffer) throws -> SceneStoredFrame {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw Damaged() }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), rowStride = CVPixelBufferGetBytesPerRow(buffer)
        var top = height, bottom = -1, left = width, right = -1
        for row in 0..<height {
            let line = (base + row * rowStride).assumingMemoryBound(to: UInt32.self)
            guard let first = (0..<width).first(where: { line[$0] != 0 }) else { continue }
            let last = (first..<width).reversed().first { line[$0] != 0 } ?? first
            top = min(top, row); bottom = row; left = min(left, first); right = max(right, last)
        }
        guard bottom >= 0 else { return .empty }
        let w = right - left + 1, h = bottom - top + 1, rowBytes = w * 4
        var plain = Data(count: rowBytes * h)
        plain.withUnsafeMutableBytes { out in
            for row in 0..<h { memcpy(out.baseAddress! + row * rowBytes, base + (top + row) * rowStride + left * 4, rowBytes) }
        }
        return .pixels(x: left, y: top, width: w, height: h, bytes: plain)
    }

    /// The smallest rectangle holding every non-zero byte of a 32BGRA buffer, compressed.
    static func encode(_ buffer: CVPixelBuffer, codec: SceneFrameStore.Codec) throws -> Encoded {
        guard case .pixels(let left, let top, let w, let h, let plain) = try stored(buffer) else { return .empty }
        let capacity = plain.count + plain.count / 16 + 4096
        var packed = Data(count: capacity)
        let n = packed.withUnsafeMutableBytes { dst in
            plain.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, capacity, src.bindMemory(to: UInt8.self).baseAddress!,
                                          plain.count, nil, codec.algorithm)
            }
        }
        if n == 0 || n >= plain.count { return Encoded(x: left, y: top, width: w, height: h, payload: plain, raw: true) }
        packed.count = n
        return Encoded(x: left, y: top, width: w, height: h, payload: packed, raw: false)
    }

    static func file(_ chunk: Expected, codec: SceneFrameStore.Codec, frames: [Encoded]) -> Data {
        var data = Data(capacity: headerBytes + entryBytes * frames.count + frames.reduce(0) { $0 + $1.payload.count })
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: magic); put(UInt16(version)); put(codec.rawValue)
        put(UInt32(chunk.width)); put(UInt32(chunk.height)); put(UInt32(chunk.first)); put(UInt32(frames.count)); put(UInt32(code(chunk.layer)))
        data.append(contentsOf: data.withUnsafeBytes { tag(header: UnsafeRawBufferPointer(rebasing: $0[0..<(headerBytes - tagBytes)])) })
        var offset = UInt64(headerBytes + entryBytes * frames.count)
        for frame in frames {
            let start = data.count
            put(UInt16(frame.x)); put(UInt16(frame.y)); put(UInt16(frame.width)); put(UInt16(frame.height))
            put(offset); put(UInt32(frame.payload.count)); put(UInt32(frame.raw ? 1 : 0))
            let entry = Data(data[start...])
            data.append(contentsOf: frame.payload.withUnsafeBytes { payload in entry.withUnsafeBytes { tag(entry: $0, payload: payload) } })
            offset += UInt64(frame.payload.count)
        }
        for frame in frames { data.append(frame.payload) }
        return data
    }

    /// The first 8 bytes of the SHA-256 of a header's first 28 bytes.
    static func tag(header: UnsafeRawBufferPointer) -> [UInt8] { Array(SHA256.hash(data: header).prefix(tagBytes)) }

    /// The first 8 bytes of the SHA-256 of an entry's first 24 bytes and its payload.
    static func tag(entry: UnsafeRawBufferPointer, payload: UnsafeRawBufferPointer) -> [UInt8] {
        var hash = SHA256()
        hash.update(bufferPointer: entry)
        hash.update(bufferPointer: payload)
        return Array(hash.finalize().prefix(tagBytes))
    }

    /// Frame `frame` of a chunk file that must be `expected`.
    static func read(_ data: Data, frame: Int, expected: Expected) throws -> SceneStoredFrame {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> SceneStoredFrame in
            func u16(_ at: Int) throws -> Int { guard at + 2 <= bytes.count else { throw Damaged() }; return Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt16.self))) }
            func u32(_ at: Int) throws -> Int { guard at + 4 <= bytes.count else { throw Damaged() }; return Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt32.self))) }
            func u64(_ at: Int) throws -> Int {
                guard at + 8 <= bytes.count else { throw Damaged() }
                let value = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: at, as: UInt64.self))
                guard value <= UInt64(Int.max) else { throw Damaged() }
                return Int(value)
            }
            let end = bytes.count
            guard end >= headerBytes, Array(bytes[0..<4]) == magic, try u16(4) == version,
                  Array(bytes[(headerBytes - tagBytes)..<headerBytes]) == tag(header: UnsafeRawBufferPointer(rebasing: bytes[0..<(headerBytes - tagBytes)])),
                  let codec = SceneFrameStore.Codec(rawValue: UInt16(try u16(6))) else { throw Damaged() }
            let width = try u32(8), height = try u32(12), first = try u32(16), count = try u32(20)
            // The chunk asked for, or nothing: another moment, size or layer is never read as this one.
            guard width == expected.width, height == expected.height, first == expected.first, count == expected.count,
                  try u32(24) == code(expected.layer) else { throw Damaged() }
            let index = frame - first
            guard index >= 0, index < count, count <= SceneFrameStore.framesPerFile, headerBytes + count * entryBytes <= end else { throw Damaged() }
            let at = headerBytes + index * entryBytes
            let x = try u16(at), y = try u16(at + 2), w = try u16(at + 4), h = try u16(at + 6)
            let offset = try u64(at + 8), length = try u32(at + 16), flags = try u32(at + 20)
            guard offset >= headerBytes + count * entryBytes, offset <= end, length <= end - offset,
                  Array(bytes[(at + 24)..<(at + entryBytes)]) == tag(entry: UnsafeRawBufferPointer(rebasing: bytes[at..<(at + 24)]),
                                                                     payload: UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + length)])) else {
                throw Damaged()
            }
            if w == 0 { return .empty }
            guard h > 0, x + w <= width, y + h <= height else { throw Damaged() }
            let size = w * h * 4
            if flags & 1 != 0 {
                guard length == size else { throw Damaged() }
                return .pixels(x: x, y: y, width: w, height: h, bytes: Data(bytes[offset..<(offset + length)]))
            }
            var out = Data(count: size)
            let n = out.withUnsafeMutableBytes { dst in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, size,
                                          bytes.baseAddress!.assumingMemoryBound(to: UInt8.self) + offset, length, nil, codec.algorithm)
            }
            guard n == size else { throw Damaged() }
            return .pixels(x: x, y: y, width: w, height: h, bytes: out)
        }
    }

    /// Draws a stored frame into a 32BGRA buffer: zero outside its rectangle.
    static func draw(_ stored: SceneStoredFrame, into buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return false }
        let rowStride = CVPixelBufferGetBytesPerRow(buffer), width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        memset(base, 0, rowStride * height)
        guard case .pixels(let x, let y, let w, let h, let bytes) = stored else { return true }
        guard x + w <= width, y + h <= height else { return false }
        bytes.withUnsafeBytes { src in
            for row in 0..<h { memcpy(base + (y + row) * rowStride + x * 4, src.baseAddress! + row * w * 4, w * 4) }
        }
        return true
    }
}
