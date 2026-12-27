import CryptoKit
import Darwin
import Foundation
import Synchronization
import VoxClipCore

/// One mask file: the masks of 30 pictures in a row by number (fewer in the last file), made whole, written once
/// under a temporary name and renamed. Never merged, never extended. It holds no times: the header has a digest of
/// the pictures' times, so a file made for other pictures (another recording, an edited recording) never matches.
///
/// Layout, little-endian: `VXPM`, format u16, method length u16, method, key digest (32), width u32, height u32,
/// first picture u64, count u16, times digest (32), per picture (has a person u8, coverage f32, length u32), the packed
/// masks one after another, and a SHA-256 of everything before it.
enum MaskFile {
    static let pictures = 30
    static let magic = Array("VXPM".utf8)

    struct Entry: Sendable, Equatable {
        let hasPerson: Bool
        let coverage: Float
        let offset: Int
        let length: Int
    }

    /// What a file must be to be used.
    struct Expected: Sendable {
        let method: String
        let keyDigest: [UInt8]
        let width: Int
        let height: Int
        let first: Int
        let count: Int
        let timesDigest: [UInt8]

        var pixels: Int { width * height }
        var headerSize: Int { 4 + 2 + 2 + method.utf8.count + 32 + 4 + 4 + 8 + 2 + 32 + count * 9 }
        /// The most bytes a file of `count` masks can have.
        var maxSize: Int { headerSize + count * MaskCodec.maxSize(pixels: pixels) + 32 }
    }

    /// A made mask, ready to go into a file.
    struct Made: Sendable {
        let hasPerson: Bool
        let coverage: Float
        let payload: Data
    }

    static func bytes(_ masks: [Made], expected e: Expected) -> Data {
        precondition(masks.count == e.count)
        var w = ByteWriter()
        w.bytes(magic); w.u16(PersonMaskMethod.formatGeneration)
        let method = Array(e.method.utf8)
        w.u16(UInt16(method.count)); w.bytes(method)
        w.bytes(e.keyDigest); w.u32(UInt32(e.width)); w.u32(UInt32(e.height))
        w.u64(UInt64(e.first)); w.u16(UInt16(e.count)); w.bytes(e.timesDigest)
        for m in masks { w.u8(m.hasPerson ? 1 : 0); w.f32(m.coverage); w.u32(UInt32(m.payload.count)) }
        var data = w.data
        for m in masks { data.append(m.payload) }
        data.append(contentsOf: SHA256.hash(data: data))
        return data
    }

    /// The entries of a whole file's bytes, or nil when any check fails. Lengths are checked by subtraction against
    /// what is left, each against the most one mask can take, before anything is sliced.
    static func check(_ data: Data, expected e: Expected) -> [Entry]? {
        guard e.count > 0, e.count <= pictures, data.count >= e.headerSize + 32, data.count <= e.maxSize else { return nil }
        let body = data.count - 32
        let digest = data.withUnsafeBytes { SHA256.hash(data: UnsafeRawBufferPointer(rebasing: $0[0..<body])) }
        guard Array(digest) == Array(data[data.startIndex + body..<data.endIndex]) else { return nil }
        var r = ByteReader(data)
        guard r.bytes(4) == magic, r.u16() == PersonMaskMethod.formatGeneration,
              let methodLength = r.u16(), Int(methodLength) == e.method.utf8.count,
              r.bytes(Int(methodLength)) == Array(e.method.utf8), r.bytes(32) == e.keyDigest,
              r.u32() == UInt32(e.width), r.u32() == UInt32(e.height),
              r.u64() == UInt64(e.first), r.u16() == UInt16(e.count), r.bytes(32) == e.timesDigest else { return nil }
        var entries: [Entry] = []
        var offset = e.headerSize
        let most = MaskCodec.maxSize(pixels: e.pixels)
        for _ in 0..<e.count {
            guard let flag = r.u8(), flag <= 1, let coverage = r.f32(), coverage.isFinite, coverage >= 0, coverage <= 1,
                  let raw = r.u32() else { return nil }
            let length = Int(raw)
            guard length >= 2, length <= most, length <= body - offset, flag == 1 || coverage == 0 else { return nil }
            entries.append(Entry(hasPerson: flag == 1, coverage: coverage, offset: offset, length: length))
            offset += length
        }
        // The masks fill the file exactly.
        guard r.offset == e.headerSize, offset == body else { return nil }
        return entries
    }
}

/// A file as it is on disk: device, inode, size and modification time. A file checked once is not read again for
/// a summary until any of these change (a rename puts a new inode in place).
struct FileGeneration: Hashable, Sendable {
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let seconds: Int
    let nanoseconds: Int

    init(_ s: stat) {
        device = UInt64(bitPattern: Int64(s.st_dev)); inode = UInt64(s.st_ino); size = Int64(s.st_size)
        seconds = s.st_mtimespec.tv_sec; nanoseconds = s.st_mtimespec.tv_nsec
    }
}

/// A checked file in memory.
final class LoadedFile: @unchecked Sendable {
    let number: Int
    let first: Int
    let bytes: Data
    let entries: [MaskFile.Entry]
    init(number: Int, first: Int, bytes: Data, entries: [MaskFile.Entry]) {
        self.number = number; self.first = first; self.bytes = bytes; self.entries = entries
    }
    func payload(_ picture: Int) -> Data? {
        let i = picture - first
        guard entries.indices.contains(i) else { return nil }
        let e = entries[i]
        return bytes.subdata(in: bytes.startIndex + e.offset..<bytes.startIndex + e.offset + e.length)
    }
}

/// One recording's masks for one method: `<folder>/<SHA-256 of the content key>/<method version>/<file>.vxpm`.
/// Shared by every `PersonMasks` of the same recording and method in this process: one queue for making and
/// removing (so they never overlap), a few checked files in memory, and what was checked.
final class MaskStore: @unchecked Sendable {
    let directory: URL
    let method: String
    let keyDigest: [UInt8]
    let width: Int
    let height: Int
    let list: PictureList
    /// Making and removing, one at a time.
    let queue: DispatchQueue
    /// Decoding for this recording's runs.
    let decodeQueue: DispatchQueue
    /// Reading ahead and prefetching, off the render queue.
    private let readQueue = DispatchQueue(label: "voxclip.person-mask.read", qos: .utility, autoreleaseFrequency: .workItem)

    private struct State {
        /// Recently used whole files, newest last.
        var files: [LoadedFile] = []
        /// Files checked before, by generation (bounded).
        var checked: [Int: (generation: FileGeneration, entries: [MaskFile.Entry]?)] = [:]
        /// Files wanted by the last prefetch (reading ahead adds to them).
        var wanted: Set<Int> = []
        var loading: Set<Int> = []
        /// Every running or queued make, so removing can stop them first.
        var stops: [ObjectIdentifier: StopFlag] = [:]
    }
    private let state = Mutex(State())
    static let cachedFiles = 8
    static let checkedFiles = 4096

    private init(directory: URL, method: String, keyDigest: [UInt8], width: Int, height: Int, list: PictureList) {
        self.directory = directory; self.method = method; self.keyDigest = keyDigest
        self.width = width; self.height = height; self.list = list
        queue = MaskQueue.make("voxclip.person-mask.make")
        decodeQueue = MaskQueue.make("voxclip.person-mask.decode")
    }

    // MARK: Shared per directory

    private struct Weak { weak var store: MaskStore? }
    private static let registry = Mutex<[String: Weak]>([:])

    static func keyDigest(_ key: String) -> [UInt8] { Array(SHA256.hash(data: Data(key.utf8))) }
    static func folderName(_ key: String) -> String { keyDigest(key).map { String(format: "%02x", $0) }.joined() }

    static func shared(folder: URL, contentKey: String, method: String, width: Int, height: Int, list: PictureList,
                       register: Bool = true) throws -> MaskStore {
        let directory = folder.appendingPathComponent(folderName(contentKey), isDirectory: true)
            .appendingPathComponent(method, isDirectory: true)
        let store: MaskStore = !register
            ? MaskStore(directory: directory, method: method, keyDigest: keyDigest(contentKey), width: width, height: height, list: list)
            : registry.withLock { stores in
            if let existing = stores[directory.path]?.store { return existing }
            let made = MaskStore(directory: directory, method: method, keyDigest: keyDigest(contentKey), width: width, height: height, list: list)
            stores = stores.filter { $0.value.store != nil }
            stores[directory.path] = Weak(store: made)
            return made
        }
        // A store opened again for other pictures (the content behind a key changed) would hand out wrong masks.
        guard store.list.starts == list.starts, store.list.ends == list.ends, store.width == width, store.height == height else {
            throw PersonMaskError.storage("the content key \(contentKey) is open for a recording with other pictures")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store.removeOldTemporaryFiles()
        return store
    }

    // MARK: Numbers

    var fileCount: Int { (list.count + MaskFile.pictures - 1) / MaskFile.pictures }
    func file(of picture: Int) -> Int { picture / MaskFile.pictures }
    func pictures(inFile k: Int) -> Range<Int> { k * MaskFile.pictures..<min(list.count, (k + 1) * MaskFile.pictures) }
    func url(_ k: Int) -> URL { directory.appendingPathComponent("\(k).vxpm") }

    func expected(_ k: Int) -> MaskFile.Expected {
        let numbers = pictures(inFile: k)
        return MaskFile.Expected(method: method, keyDigest: keyDigest, width: width, height: height, first: numbers.lowerBound,
                                 count: numbers.count, timesDigest: list.digest(numbers))
    }

    // MARK: Reading (never deletes)

    /// Reads and checks file `k` from one descriptor: the bytes and the generation they came from.
    private func read(_ k: Int) -> (LoadedFile?, FileGeneration)? {
        let fd = Darwin.open(url(k).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)   // never waits, whatever has this name
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var s = stat()
        guard fstat(fd, &s) == 0, (s.st_mode & S_IFMT) == S_IFREG else { return nil }
        let generation = FileGeneration(s)
        let e = expected(k)
        guard s.st_size > 0, Int(s.st_size) <= e.maxSize else { return (nil, generation) }
        var data = Data(count: Int(s.st_size))
        let got = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        // A short read or an I/O error is not a verdict on the file: nothing is remembered.
        guard got == Int(s.st_size) else { return nil }
        guard let entries = MaskFile.check(data, expected: e) else { return (nil, generation) }
        return (LoadedFile(number: k, first: e.first, bytes: data, entries: entries), generation)
    }

    private func remember(_ k: Int, _ generation: FileGeneration, _ entries: [MaskFile.Entry]?) {
        state.withLock { s in
            if s.checked.count >= Self.checkedFiles, s.checked[k] == nil { s.checked.removeAll(keepingCapacity: true) }
            s.checked[k] = (generation, entries)
        }
    }

    private func cache(_ file: LoadedFile) {
        state.withLock { s in
            s.files.removeAll { $0.number == file.number }
            s.files.append(file)
            if s.files.count > Self.cachedFiles { s.files.removeFirst(s.files.count - Self.cachedFiles) }
        }
    }

    /// The entries of file `k` if it is on disk and whole: from what was checked when the file is the same
    /// generation, else read and checked now. Used by `prepare` before it skips a file, and by summaries.
    func checked(_ k: Int) -> [MaskFile.Entry]? {
        var s = stat()
        guard lstat(url(k).path, &s) == 0, (s.st_mode & S_IFMT) == S_IFREG else { return nil }
        let generation = FileGeneration(s)
        if let known = state.withLock({ $0.checked[k] }), known.generation == generation { return known.entries }
        // Read from its own descriptor: what was checked is the generation that was read, even if it was just replaced.
        guard let (file, readGeneration) = read(k) else { return nil }
        remember(k, readGeneration, file?.entries)
        return file?.entries
    }

    /// File `k` in memory: from the cache, else one read. Never more than one file is read here.
    func loaded(_ k: Int) -> LoadedFile? {
        if let file = state.withLock({ s in s.files.first { $0.number == k } }) { return file }
        guard let (file, generation) = read(k) else { return nil }
        remember(k, generation, file?.entries)
        if let file { cache(file) }
        return file
    }

    /// A mask in a cached file that does not unpack: the file counts as missing until `prepare` replaces it.
    func unreadable(_ k: Int) {
        state.withLock { s in
            s.files.removeAll { $0.number == k }
            if let known = s.checked[k] { s.checked[k] = (known.generation, nil) }
        }
    }

    /// Loads `files` in the background, dropping earlier wishes unless `adding`.
    func prefetch(_ files: [Int], adding: Bool = false) {
        let valid = files.filter { $0 >= 0 && $0 < fileCount }
        let start: [Int] = state.withLock { s in
            if adding { s.wanted.formUnion(valid) } else { s.wanted = Set(valid) }
            let cached = Set(s.files.map(\.number))
            let todo = valid.filter { !cached.contains($0) && !s.loading.contains($0) }
            s.loading.formUnion(todo)
            return todo
        }
        for k in start {
            readQueue.async { [self] in
                // A stale wish (the playhead moved on) is skipped.
                let still = state.withLock { s -> Bool in
                    s.loading.remove(k)
                    return s.wanted.contains(k) && !s.files.contains { $0.number == k }
                }
                if still { _ = loaded(k) }
            }
        }
    }

    var cachedFileNumbers: [Int] { state.withLock { $0.files.map(\.number) } }

    // MARK: Writing (on `queue`)

    /// Writes file `k` whole: a temporary file, then a rename over whatever is there. Then reads it back and checks
    /// it, so a file only counts once it is on disk and readable.
    func write(_ k: Int, _ masks: [MaskFile.Made]) throws {
        MaskQueue.assertOnQueue()
        let e = expected(k)
        let data = MaskFile.bytes(masks, expected: e)
        let temporary = directory.appendingPathComponent(".\(k).\(UUID().uuidString).tmp")
        do {
            // The folder may have been removed (by `removeAll` or by hand) since the store was opened.
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: temporary)
            guard rename(temporary.path, url(k).path) == 0 else { throw PersonMaskError.storage("rename failed (\(errno))") }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            if let error = error as? PersonMaskError { throw error }
            // A full disk says so and names this folder (package 6c), never a storage fault in other words.
            if ExportSafety.isOutOfSpace(error) { throw VoxClipError.diskFull(directory.path) }
            throw PersonMaskError.storage("cannot write \(url(k).lastPathComponent): \(error.localizedDescription)")
        }
        guard let (file, generation) = read(k), let file else {
            throw PersonMaskError.storage("\(url(k).lastPathComponent) does not read back")
        }
        remember(k, generation, file.entries)
        cache(file)
    }

    /// Deletes every file of this recording and method, and forgets them. Runs on `queue`.
    func removeAll() throws {
        MaskQueue.assertOnQueue()
        state.withLock { s in s.files.removeAll(); s.checked.removeAll(); s.wanted.removeAll() }
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return }
        var failures: [String] = []
        for name in try manager.contentsOfDirectory(atPath: directory.path) {
            do { try manager.removeItem(at: directory.appendingPathComponent(name)) } catch { failures.append(name) }
        }
        do { try manager.removeItem(at: directory) } catch { failures.append(directory.lastPathComponent) }
        state.withLock { s in s.files.removeAll(); s.checked.removeAll() }
        if !failures.isEmpty { throw PersonMaskError.storage("could not remove \(failures.joined(separator: ", "))") }
    }

    /// Temporary files of writers that never finished (older than an hour, so another writer's live file stays).
    func removeOldTemporaryFiles() {
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasPrefix(".") && name.hasSuffix(".tmp") {
            let url = directory.appendingPathComponent(name)
            if let date = (try? manager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
               date.timeIntervalSinceNow < -3600 { try? manager.removeItem(at: url) }
        }
    }

    // MARK: Stopping

    func register(_ stop: StopFlag) { state.withLock { $0.stops[ObjectIdentifier(stop)] = stop } }
    func unregister(_ stop: StopFlag) { state.withLock { _ = $0.stops.removeValue(forKey: ObjectIdentifier(stop)) } }
    func stopAll() { for stop in state.withLock({ Array($0.stops.values) }) { stop.set() } }
}

struct ByteWriter {
    var data = Data()
    mutating func bytes(_ b: [UInt8]) { data.append(contentsOf: b) }
    mutating func u8(_ v: UInt8) { data.append(v) }
    mutating func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
    mutating func f32(_ v: Float) { u32(v.bitPattern) }
}

struct ByteReader {
    let data: Data
    private(set) var offset = 0
    init(_ data: Data) { self.data = data }
    mutating func bytes(_ n: Int) -> [UInt8]? {
        guard n >= 0, n <= data.count - offset else { return nil }
        defer { offset += n }
        return Array(data[data.startIndex + offset..<data.startIndex + offset + n])
    }
    mutating func u8() -> UInt8? { bytes(1)?.first }
    mutating func u16() -> UInt16? { bytes(2).map { UInt16($0[0]) | UInt16($0[1]) << 8 } }
    mutating func u32() -> UInt32? { bytes(4).map { $0.reversed().reduce(0) { $0 << 8 | UInt32($1) } } }
    mutating func u64() -> UInt64? { bytes(8).map { $0.reversed().reduce(0) { $0 << 8 | UInt64($1) } } }
    mutating func f32() -> Float? { u32().map { Float(bitPattern: $0) } }
}
