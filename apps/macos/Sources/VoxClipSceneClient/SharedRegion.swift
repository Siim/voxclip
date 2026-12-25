import Foundation
import Darwin
import Synchronization
import CSceneShim

/// Anonymous POSIX shared memory. The client creates it, removes its name at once, and hands the descriptor to the
/// helper at spawn; nothing else can open it, and the memory is gone when the last mapping and descriptor are.
package final class SharedRegion: Sendable {
    package let size: Int
    private let address: UInt
    private let descriptor: Mutex<Int32>
    private let mapped = Mutex<Bool>(true)
    package let writable: Bool

    package var base: UnsafeMutableRawPointer { UnsafeMutableRawPointer(bitPattern: address)! }
    package var fd: Int32 { descriptor.withLock { $0 } }

    /// Creates a region of at least `size` bytes, rounded up to whole pages.
    package static func create(size: Int) throws -> SharedRegion {
        let page = Int(getpagesize())
        let bytes = max(page, (size + page - 1) / page * page)
        var fd: Int32 = -1
        for _ in 0..<8 {
            var rnd = [UInt8](repeating: 0, count: 8)
            arc4random_buf(&rnd, rnd.count)
            let name = "/vxs." + rnd.map { String(format: "%02x", $0) }.joined()  // under PSHMNAMLEN (31)
            fd = name.withCString { vx_shm_open($0, O_RDWR | O_CREAT | O_EXCL, 0o600) }
            if fd >= 0 {
                // The name goes at once; a name that can't be removed is never used.
                if name.withCString({ shm_unlink($0) }) != 0 {
                    let e = errno; close(fd)
                    throw SceneError.helperUnavailable("shared memory name: \(String(cString: strerror(e)))")
                }
                break
            }
            if errno != EEXIST { break }
        }
        guard fd >= 0 else { throw SceneError.helperUnavailable("shared memory: \(String(cString: strerror(errno)))") }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, ftruncate(fd, off_t(bytes)) == 0 else {
            let e = errno; close(fd); throw SceneError.helperUnavailable("shared memory size: \(String(cString: strerror(e)))")
        }
        do { return try SharedRegion(fd: fd, size: bytes, writable: true) } catch { close(fd); throw error }
    }

    /// Maps an existing descriptor (the helper's side). Its size comes from the descriptor itself.
    package convenience init(fd: Int32, writable: Bool) throws {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 0 else { throw SceneError.helperUnavailable("shared memory descriptor \(fd) unusable") }
        try self.init(fd: fd, size: Int(st.st_size), writable: writable)
    }

    private init(fd: Int32, size: Int, writable: Bool) throws {
        let prot = writable ? (PROT_READ | PROT_WRITE) : PROT_READ
        let p = mmap(nil, size, prot, MAP_SHARED, fd, 0)
        guard let p, p != MAP_FAILED else {
            let e = errno; throw SceneError.helperUnavailable("map shared memory: \(String(cString: strerror(e)))")
        }
        self.descriptor = Mutex(fd); self.size = size; self.address = UInt(bitPattern: p); self.writable = writable
    }

    /// Closes our descriptor; the mapping stays. Call once the helper has its own copy.
    package func closeDescriptor() {
        descriptor.withLock { fd in if fd >= 0 { close(fd); fd = -1 } }
    }

    /// Unmaps and closes. Idempotent. No pointer into the region may be used afterwards.
    package func release() {
        let wasMapped = mapped.withLock { m -> Bool in let w = m; m = false; return w }
        if wasMapped { munmap(UnsafeMutableRawPointer(bitPattern: address), size) }
        closeDescriptor()
    }

    package var isMapped: Bool { mapped.withLock { $0 } }

    deinit { release() }
}
