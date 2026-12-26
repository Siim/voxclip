import CryptoKit
import Foundation
import Darwin

/// A scene folder, checked and read by the client, packed into shared memory for the helper.
/// The helper never opens a file: it serves `scene://` requests from this pack by exact path, so `../`, symlinks and
/// absolute paths have nothing to resolve against, and the helper can run in a sandbox with no file access at all.
package struct SceneFolder: Sendable {
    package struct File: Sendable { package var path: String; package var mime: String; package var data: Data }
    package var files: [File]
    package var sceneJSON: Data?
    /// Hidden names left out (starting with "."): how many, and the first ten.
    package var skipped: [String]
    package var skippedCount = 0
    package var totalBytes: Int { files.reduce(0) { $0 + $1.data.count } }

    /// The folder's digest (`ProjectScene.asset`): the SHA-256 over its files and `scene.json`, sorted by UTF-8 path, each
    /// as its path, a zero byte, its length as 8 bytes little endian, and its bytes. Of exactly the bytes read here.
    package var digest: String {
        var entries = files.map { ($0.path, $0.data) }
        if let sceneJSON { entries.append(("scene.json", sceneJSON)) }
        var hash = SHA256()
        for (path, data) in entries.sorted(by: { Array($0.0.utf8).lexicographicallyPrecedes(Array($1.0.utf8)) }) {
            hash.update(data: Data(path.utf8)); hash.update(data: Data([0]))
            withUnsafeBytes(of: UInt64(data.count).littleEndian) { hash.update(bufferPointer: $0) }
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Types a scene may contain. Video and audio are refused: VoxClip draws the video, and a scene makes no sound.
    package static let types: [String: String] = [
        "html": "text/html", "htm": "text/html", "js": "text/javascript", "mjs": "text/javascript", "css": "text/css",
        "json": "application/json", "txt": "text/plain", "svg": "image/svg+xml", "png": "image/png", "jpg": "image/jpeg",
        "jpeg": "image/jpeg", "webp": "image/webp", "gif": "image/gif", "avif": "image/avif", "ttf": "font/ttf",
        "otf": "font/otf", "woff": "font/woff", "woff2": "font/woff2",
    ]
    static let mediaTypes: Set<String> = ["mp4", "mov", "m4v", "webm", "mkv", "avi", "mp3", "wav", "m4a", "aac", "ogg", "oga", "flac", "aiff", "caf"]
    static let maxDepth = 8
    /// Names of any kind (files, folders, hidden ones) the listing reads before it gives up.
    static let maxEntries = 2_000

    /// Reads and checks a folder. Throws `SceneError.invalidFolder` with the first problem, in plain words; every name
    /// from the folder is quoted (`PageText`). Sizes and counts are checked before anything is read. `scene.json` counts
    /// toward the folder's totals, may be at most 1 MB, and is read only if `readData` (no data given in memory).
    package static func read(_ url: URL, limits: SceneLimits, readData: Bool = true) throws -> SceneFolder {
        guard let real = realpath(url.path, nil) else { throw SceneError.invalidFolder("\(PageText.quote(url.path, limit: 200)) does not exist.") }
        let root = String(cString: real); free(real)
        var st = stat()
        guard lstat(root, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { throw SceneError.invalidFolder("\(PageText.quote(url.path, limit: 200)) is not a folder.") }
        var out = SceneFolder(files: [], sceneJSON: nil, skipped: [])
        var total = 0, count = 0, entries = 0
        try walk(root: root, rel: "", depth: 0, limits: limits, readData: readData, total: &total, count: &count, entries: &entries, into: &out)
        guard out.files.contains(where: { $0.path == "index.html" }) else {
            throw SceneError.invalidFolder("index.html is missing at the top of the folder.")
        }
        out.files.sort { $0.path < $1.path }
        return out
    }

    private static func walk(root: String, rel: String, depth: Int, limits: SceneLimits, readData: Bool,
                             total: inout Int, count: inout Int, entries: inout Int, into out: inout SceneFolder) throws {
        let q = { (p: String) in PageText.quote(p, limit: 120) }
        guard depth <= maxDepth else { throw SceneError.invalidFolder("folders are nested deeper than \(maxDepth) levels at \(q(rel)).") }
        let dir = rel.isEmpty ? root : root + "/" + rel
        // Names one at a time, never a whole listing in memory; every kind counts toward the limit.
        guard let stream = opendir(dir) else { throw SceneError.invalidFolder("can't list \(rel.isEmpty ? "the folder" : q(rel)).") }
        defer { closedir(stream) }
        while let e = readdir(stream) {
            // Read in place: a record is only as long as its name, so copying the whole 1,024-byte field reads past it.
            let length = Int(e.pointee.d_namlen)
            let name = withUnsafePointer(to: &e.pointee.d_name) { String(decoding: UnsafeRawBufferPointer(start: $0, count: length), as: UTF8.self) }
            if name == "." || name == ".." { continue }
            entries += 1
            guard entries <= maxEntries else {
                throw SceneError.invalidFolder("it has more than \(maxEntries) names in it (files, folders and hidden names together).")
            }
            let path = rel.isEmpty ? name : rel + "/" + name
            if name.hasPrefix(".") { out.skippedCount += 1; if out.skipped.count < 10 { out.skipped.append(path) }; continue }
            guard isSafeName(name) else { throw SceneError.invalidFolder("the name \(q(path)) contains characters a scene can't use (control characters, \\, ?, # or %).") }
            var st = stat()
            guard lstat(root + "/" + path, &st) == 0 else { throw SceneError.invalidFolder("can't read \(q(path)).") }
            switch st.st_mode & S_IFMT {
            case S_IFLNK:
                throw SceneError.invalidFolder("\(q(path)) is a symbolic link. Copy the file into the scene folder instead.")
            case S_IFDIR:
                try walk(root: root, rel: path, depth: depth + 1, limits: limits, readData: readData, total: &total, count: &count, entries: &entries, into: &out)
            case S_IFREG:
                // A second name may point at a file outside the folder: copy it in instead.
                guard st.st_nlink == 1 else { throw SceneError.invalidFolder("\(q(path)) has more than one name (a hard link). Copy the file into the scene folder instead.") }
                let ext = (name as NSString).pathExtension.lowercased()
                let isData = path == "scene.json"
                if !isData, types[ext] == nil {
                    if mediaTypes.contains(ext) {
                        throw SceneError.invalidFolder("\(q(path)) is video or audio. A scene draws graphics only; VoxClip draws the video and plays the sound.")
                    }
                    throw SceneError.invalidFolder("\(q(path)) has a type a scene can't use. Allowed: \(types.keys.sorted().joined(separator: ", ")).")
                }
                // Every limit before a byte is read.
                if isData, Int(st.st_size) > SceneLimits.dataBytes { throw SceneError.invalidData("it is larger than 1 MB.") }
                count += 1
                guard count <= limits.folderFiles else { throw SceneError.invalidFolder("more than \(limits.folderFiles) files.") }
                total += Int(st.st_size)
                guard total <= limits.folderBytes else {
                    throw SceneError.invalidFolder("the files add up to more than \(limits.folderBytes >> 20) MB.")
                }
                if isData {
                    if readData { out.sceneJSON = try readFile(root + "/" + path, path, expected: Int(st.st_size)) }
                    continue
                }
                out.files.append(File(path: path, mime: types[ext]!, data: try readFile(root + "/" + path, path, expected: Int(st.st_size))))
            default:
                throw SceneError.invalidFolder("\(q(path)) is not a regular file.")
            }
        }
    }

    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f || "\\?#%".unicodeScalars.contains($0) }
    }

    /// Opens without following links and checks that the file is still the one that was listed.
    private static func readFile(_ full: String, _ rel: String, expected: Int) throws -> Data {
        let fd = open(full, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SceneError.invalidFolder("can't open \(PageText.quote(rel, limit: 120)).") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1, Int(st.st_size) == expected else {
            throw SceneError.invalidFolder("\(PageText.quote(rel, limit: 120)) changed while it was being read.")
        }
        var data = Data(count: expected)
        var off = 0
        while off < expected {
            let n = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + off, expected - off) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw SceneError.invalidFolder("can't read \(PageText.quote(rel, limit: 120)).") }
            off += n
        }
        return data
    }

    // MARK: pack

    static let magic: [UInt8] = Array("VXSP".utf8)

    /// Bytes needed for the pack.
    package var packSize: Int {
        var n = 16
        for f in files { n += 24 + f.path.utf8.count + f.mime.utf8.count }
        n = (n + 15) & ~15
        for f in files { n += (f.data.count + 15) & ~15 }
        return n
    }

    /// Writes the pack: header, index, then each file 16-byte aligned.
    package func writePack(into base: UnsafeMutableRawPointer, capacity: Int) {
        precondition(capacity >= packSize)
        var p = 0
        func put(_ bytes: [UInt8]) { bytes.withUnsafeBytes { (base + p).copyMemory(from: $0.baseAddress!, byteCount: bytes.count) }; p += bytes.count }
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; put(withUnsafeBytes(of: &x) { Array($0) }) }
        func u64(_ v: Int) { var x = UInt64(v).littleEndian; put(withUnsafeBytes(of: &x) { Array($0) }) }
        put(Self.magic); u32(1); u32(files.count); u32(0)
        var indexEnd = 16
        for f in files { indexEnd += 24 + f.path.utf8.count + f.mime.utf8.count }
        var dataOff = (indexEnd + 15) & ~15
        for f in files {
            u32(f.path.utf8.count); u32(f.mime.utf8.count); u64(dataOff); u64(f.data.count)
            put(Array(f.path.utf8)); put(Array(f.mime.utf8))
            dataOff += (f.data.count + 15) & ~15
        }
        p = (p + 15) & ~15
        for f in files {
            f.data.withUnsafeBytes { if $0.count > 0 { (base + p).copyMemory(from: $0.baseAddress!, byteCount: $0.count) } }
            p += (f.data.count + 15) & ~15
        }
    }
}

/// The helper's read-only view of a pack. Lookups are by exact path; anything else is "not found".
package struct AssetPackReader: @unchecked Sendable {
    package struct Entry: Sendable { package var offset: Int; package var length: Int; package var mime: String }
    package let base: UnsafeRawPointer
    package let size: Int
    package let entries: [String: Entry]

    package init(base: UnsafeRawPointer, size: Int) throws {
        func bad(_ m: String) -> SceneError { .helperUnavailable("asset pack: \(m)") }
        guard size >= 16, Array(UnsafeRawBufferPointer(start: base, count: 4)) == SceneFolder.magic else { throw bad("bad header") }
        func u32(_ at: Int) -> Int { Int(UInt32(littleEndian: base.loadUnaligned(fromByteOffset: at, as: UInt32.self))) }
        func u64(_ at: Int) -> Int { Int(clamping: UInt64(littleEndian: base.loadUnaligned(fromByteOffset: at, as: UInt64.self))) }
        guard u32(4) == 1 else { throw bad("version") }
        let count = u32(8)
        var p = 16, out: [String: Entry] = [:]
        for _ in 0..<count {
            guard p + 24 <= size else { throw bad("index") }
            let pl = u32(p), ml = u32(p + 4), off = u64(p + 8), len = u64(p + 16)
            p += 24
            guard pl > 0, pl <= 4096, ml <= 128, p + pl + ml <= size, off >= 0, len >= 0, off <= size, len <= size - off else { throw bad("entry") }
            let path = String(decoding: UnsafeRawBufferPointer(start: base + p, count: pl), as: UTF8.self)
            let mime = String(decoding: UnsafeRawBufferPointer(start: base + p + pl, count: ml), as: UTF8.self)
            p += pl + ml
            out[path] = Entry(offset: off, length: len, mime: mime)
        }
        self.base = base; self.size = size; self.entries = out
    }

    /// The file for a `scene://` URL path (already percent-decoded and dot-normalised by WebKit).
    /// Exact match only: a leading "/" is dropped, and any "." or ".." segment, empty segment, backslash or NUL is refused.
    package func lookup(urlPath: String) -> (Entry, UnsafeRawBufferPointer)? {
        guard urlPath.hasPrefix("/") else { return nil }
        let rel = String(urlPath.dropFirst())
        guard !rel.isEmpty, !rel.contains("\0"), !rel.contains("\\") else { return nil }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        guard let e = entries[rel] else { return nil }
        return (e, UnsafeRawBufferPointer(start: base + e.offset, count: e.length))
    }
}
